#!/usr/bin/env bash
set -uo pipefail
# End-to-end quota proof against the RUNNING WAZI CODE APP (not a detached
# CLI): every call attaches to the app's background service, so the app's
# egress gateway carries the engine traffic behind its verified WARP exit.
#
#   1. Hammer WAZI_SMOKE_CALLS one-shot runs (fresh session each).
#   2. Whenever a call hits the anonymous free-tier per-IP window (the STRONG
#      wall patterns in factory_common.sh), let the app heal itself (its
#      watchdog rotates to a fresh verified exit; we wait for that rotation
#      and bounce the app so the engine re-binds) and retry.
#   3. PASS only when every call eventually answered with its marker and no
#      call failed permanently. Evidence (rotation count, exit IPs) is read
#      from the app's own egress state.
#
# Phase-1 behaviour, each from a baseline finding (docs/baseline.md):
#   F2   A NON-quota failure (e.g. ERR_PROXY_TUNNEL ... 502) within
#        WAZI_POST_ROTATION_GRACE_S of a heal or rotation is retried once,
#        after a 5 s sleep, before the call counts as failed. Reported in the
#        summary as post_rotation_retries.
#   F6   WAZI_MAX_CONSECUTIVE_FAILURES failed calls in a row stop the run
#        (circuit breaker). Any success resets the counter.
#   429  A bare 429 never triggers a heal: the call is retried as it is. A
#        second bare 429 in a row on the same call is treated as the wall.
#   JSON events go to ${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}.
#
# This is the exact workload shape the factory produces (a task that spawns
# many sub-agent turns), so a PASS here is the proof the factory can run for
# hours without the quota ever stopping it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=factory_common.sh
source "$SCRIPT_DIR/factory_common.sh"

BASE_DIR="${WAZI_SMOKE_DIR:-/tmp/wazi-smoke}"
mkdir -p "$BASE_DIR"

WAZI_SMOKE_CALLS="$(rift_int "${WAZI_SMOKE_CALLS:-}" 25)"
WAZI_SMOKE_MODEL="${WAZI_SMOKE_MODEL:-opencode/deepseek-v4.1-flash-free#high}"
CALL_TIMEOUT="$(rift_int "${WAZI_SMOKE_CALL_TIMEOUT:-}" 180)"
WAZI_POST_ROTATION_GRACE_S="$(rift_int "${WAZI_POST_ROTATION_GRACE_S:-}" 120)"
WAZI_MAX_CONSECUTIVE_FAILURES="$(rift_int "${WAZI_MAX_CONSECUTIVE_FAILURES:-}" 3)"
POST_ROTATION_RETRY_DELAY_S=5

EGRESS_JSON="${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}"

# 0 = ok, 2 = free-limit (the wall), 3 = other failure, 4 = bare 429.
# $2 = the attempt number: an earlier attempt's files are kept as
# call_<seq>.try<k>.out/.err so the transient that caused a retry stays
# visible in the evidence; call_<seq>.out always holds the LAST attempt.
call_llm() {
  local seq="$1" attempt="${2:-1}"
  local out="$BASE_DIR/call_${seq}.out"
  local err="$BASE_DIR/call_${seq}.err"
  local rc cls
  if [ "$attempt" -gt 1 ]; then
    mv -f "$out" "$BASE_DIR/call_${seq}.try$((attempt - 1)).out" 2>/dev/null || true
    mv -f "$err" "$BASE_DIR/call_${seq}.try$((attempt - 1)).err" 2>/dev/null || true
  fi
  timeout --signal=TERM --kill-after=30s "${CALL_TIMEOUT}s" \
    "$OC_BIN" run --auto --archived --model "$WAZI_SMOKE_MODEL" \
    "Reply with exactly SMOKE-${seq} and nothing else." \
    </dev/null >"$out" 2>"$err"
  rc=$?
  if grep -q "SMOKE-${seq}" "$out" 2>/dev/null && \
     [ "$(classify_output "$out")" != "free_limit" ]; then
    return 0
  fi
  cls="$(classify_output "$out" "$err")"
  case "$cls" in
    free_limit) return 2 ;;
    rate_limit)
      echo "call_${seq} exited ${rc} with a bare 429:" >&2
      tail -3 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
      return 4
      ;;
  esac
  echo "call_${seq} exited ${rc} without its marker:" >&2
  tail -3 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
  return 3
}

heal_via_app() {
  # $1 = the exit IP the failed call used ("" when unknown).
  WAZI_BURNED_EXIT_IP="${1:-}" bash "$SCRIPT_DIR/start_wazi_app.sh" heal 2>&1
}

echo "=== Wazi quota smoke: ${WAZI_SMOKE_CALLS} attached calls on ${WAZI_SMOKE_MODEL} ==="
emit_event smoke_start "calls:=$WAZI_SMOKE_CALLS" "model=$WAZI_SMOKE_MODEL" \
  "post_rotation_grace_s:=$WAZI_POST_ROTATION_GRACE_S" "max_consecutive_failures:=$WAZI_MAX_CONSECUTIVE_FAILURES"
ROTS_START="$(egress_rotations)"
OK=0; HEALED=0; FAILED=0
POST_ROTATION_RETRIES=0; RATE_LIMIT_RETRIES=0
CONSECUTIVE_FAILURES=0; BREAKER_OPEN=0
START_TS="$(date +%s)"
# A heal or rotation an EARLIER process performed (for example the start
# step's bounce) opens the grace window for the first call as well.
LAST_ROTATION_TS="$(rift_last_event_epoch heal_verified heal_failed rotation_detected rotation_already_done)"

seq=1
while [ "$seq" -le "$WAZI_SMOKE_CALLS" ]; do
  attempt=0 healed=0 retried_post_rotation=0 rate_streak=0 outcome="" last_verdict=3
  state_before="" ip_before=""
  while :; do
    attempt=$((attempt + 1))
    state_before="$(egress_read state)"
    ip_before="$(printf '%s' "$state_before" | cut -d'|' -f3)"
    verdict=0; call_llm "$seq" "$attempt" || verdict=$?
    rift_note_rotation "$state_before" call "$seq" "$attempt"
    last_verdict="$verdict"
    if [ "$verdict" -eq 0 ]; then
      outcome=ok
      break
    fi
    read -r verdict rate_streak promoted <<< "$(rift_apply_rate_limit_streak "$verdict" "$rate_streak")"
    if [ "$verdict" -eq 4 ]; then
      RATE_LIMIT_RETRIES=$((RATE_LIMIT_RETRIES + 1))
      emit_event call_rate_limit "seq:=$seq" "attempt:=$attempt" "streak:=$rate_streak" "ip=$ip_before"
      printf 'call %3d/%d: bare 429 — not treated as the free-tier wall yet; retrying the same call without a heal\n' \
        "$seq" "$WAZI_SMOKE_CALLS"
      continue
    fi
    if [ "$verdict" -eq 2 ]; then
      if [ "$promoted" -eq 1 ]; then
        emit_event call_free_limit "seq:=$seq" "attempt:=$attempt" "detected_by=rate_limit_streak" \
          "streak:=$RIFT_RATE_LIMIT_STREAK" "ip=$ip_before"
        printf 'call %3d/%d: second bare 429 in a row — treated as the free-tier wall\n' "$seq" "$WAZI_SMOKE_CALLS"
      else
        emit_event call_free_limit "seq:=$seq" "attempt:=$attempt" "detected_by=wall_message" "burned_ip=$ip_before"
      fi
      if [ "$healed" -eq 1 ]; then
        printf 'call %3d/%d: hit the wall again after its heal\n' "$seq" "$WAZI_SMOKE_CALLS"
        outcome=failed
        break
      fi
      printf 'call %3d/%d: free-tier window hit — app self-heal engaged\n' "$seq" "$WAZI_SMOKE_CALLS"
      if heal_via_app "$ip_before"; then
        healed=1
      else
        # Unchanged from before: a call whose heal did not verify is failed.
        printf 'call %3d/%d: the heal did not verify\n' "$seq" "$WAZI_SMOKE_CALLS"
        outcome=failed
      fi
      # The heal bounced the app either way: the next seconds are the F2 window.
      LAST_ROTATION_TS="$(date +%s)"
      [ "$outcome" = failed ] && break
      continue   # Retry the SAME call after the heal (fresh exit re-bound).
    fi
    # verdict 3: a non-quota failure.
    if [ "$retried_post_rotation" -eq 0 ] && rift_in_grace "$LAST_ROTATION_TS" "$WAZI_POST_ROTATION_GRACE_S"; then
      retried_post_rotation=1
      POST_ROTATION_RETRIES=$((POST_ROTATION_RETRIES + 1))
      emit_event call_retry_post_rotation "seq:=$seq" "attempt:=$attempt" "verdict:=$verdict" \
        "since_rotation_s:=$(( $(date +%s) - LAST_ROTATION_TS ))" "delay_s:=$POST_ROTATION_RETRY_DELAY_S"
      printf 'call %3d/%d: failed right after a rotation (verdict=%d) — retrying the same call once in %ds\n' \
        "$seq" "$WAZI_SMOKE_CALLS" "$verdict" "$POST_ROTATION_RETRY_DELAY_S"
      sleep "$POST_ROTATION_RETRY_DELAY_S"
      continue
    fi
    outcome=failed
    break
  done

  case "$outcome" in
    ok)
      CONSECUTIVE_FAILURES=0
      emit_event call_ok "seq:=$seq" "attempts:=$attempt" \
        "healed:=$([ "$healed" -eq 1 ] && echo true || echo false)" \
        "post_rotation_retry:=$([ "$retried_post_rotation" -eq 1 ] && echo true || echo false)"
      if [ "$healed" -eq 1 ]; then
        HEALED=$((HEALED + 1))
        printf 'call %3d/%d: healed (fresh exit)\n' "$seq" "$WAZI_SMOKE_CALLS"
      else
        OK=$((OK + 1))
        printf 'call %3d/%d: ok\n' "$seq" "$WAZI_SMOKE_CALLS"
      fi
      ;;
    failed)
      FAILED=$((FAILED + 1))
      CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES + 1))
      emit_event call_failed "seq:=$seq" "attempts:=$attempt" "verdict:=$last_verdict" \
        "consecutive:=$CONSECUTIVE_FAILURES"
      printf 'call %3d/%d: FAILED (verdict=%d)\n' "$seq" "$WAZI_SMOKE_CALLS" "$last_verdict"
      if [ "$WAZI_MAX_CONSECUTIVE_FAILURES" -gt 0 ] && [ "$CONSECUTIVE_FAILURES" -ge "$WAZI_MAX_CONSECUTIVE_FAILURES" ]; then
        BREAKER_OPEN=1
        echo "::error:: circuit breaker open: ${CONSECUTIVE_FAILURES} call(s) failed in a row (WAZI_MAX_CONSECUTIVE_FAILURES=${WAZI_MAX_CONSECUTIVE_FAILURES}); stopping the run early."
        emit_event circuit_breaker_open "unit=call" "consecutive:=$CONSECUTIVE_FAILURES" \
          "limit:=$WAZI_MAX_CONSECUTIVE_FAILURES" "units_done:=$seq" "units_planned:=$WAZI_SMOKE_CALLS"
        break
      fi
      ;;
  esac
  seq=$((seq + 1))
done

ROTS_END="$(egress_rotations)"
ELAPSED=$(( $(date +%s) - START_TS ))
{
  echo "=== Wazi quota smoke summary ==="
  echo "calls_ok: ${OK}/${WAZI_SMOKE_CALLS}"
  echo "calls_healed_after_rotation: ${HEALED}"
  echo "calls_failed: ${FAILED}"
  echo "post_rotation_retries: ${POST_ROTATION_RETRIES}"
  echo "rate_limit_retries: ${RATE_LIMIT_RETRIES}"
  echo "consecutive_failures: ${CONSECUTIVE_FAILURES}"
  echo "circuit_breaker: $([ "$BREAKER_OPEN" -eq 1 ] && echo open || echo closed)"
  echo "app_rotations_during_run: ${ROTS_START} -> ${ROTS_END}"
  echo "exit_ips_seen: $(egress_exits)"
  echo "elapsed_s: ${ELAPSED}"
  if [ "$BREAKER_OPEN" -eq 1 ]; then
    echo "VERDICT: FAIL — stopped after ${CONSECUTIVE_FAILURES} consecutive failures (circuit breaker)."
  elif [ "$FAILED" -eq 0 ]; then
    echo "VERDICT: PASS — every call answered; quota never stopped the workload."
  else
    echo "VERDICT: FAIL — ${FAILED} call(s) failed even after app self-healing."
  fi
} | tee "$BASE_DIR/summary.txt"
emit_event smoke_done "ok:=$OK" "healed:=$HEALED" "failed:=$FAILED" \
  "post_rotation_retries:=$POST_ROTATION_RETRIES" "circuit_breaker:=$([ "$BREAKER_OPEN" -eq 1 ] && echo true || echo false)" \
  "elapsed_s:=$ELAPSED"

[ "$FAILED" -eq 0 ]

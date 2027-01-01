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
#   F2   A NON-quota failure (e.g. ERR_PROXY_TUNNEL ... 502) is retried once
#        after WAZI_SMOKE_TRANSIENT_RETRY_S before the call counts as failed:
#        the engine can still be coming up after a bounce or a rotation. A
#        content-filter refusal is final; a retry cannot change it.
#   F6   WAZI_MAX_CONSECUTIVE_FAILURES failed calls in a row stop the run
#        (circuit breaker). Any success resets the counter.
#   429  A 429 is the wall only with free or quota wording near it
#        (rift_patterns.sh). On its own it is an ordinary failure and is
#        retried like any other, never healed.
#   JSON events go to the file rift_events.sh names (docs/events.md).
#
# This is the exact workload shape the factory produces (a task that spawns
# many sub-agent turns), so a PASS here is the proof the factory can run for
# hours without the quota ever stopping it.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=factory_common.sh
source "$SCRIPT_DIR/factory_common.sh"

BASE_DIR="${WAZI_SMOKE_DIR:-/tmp/wazi-smoke}"
RIFT_ARCHIVE_ROOT="${RIFT_ARCHIVE_ROOT:-/tmp/rift-runs}"
# F5: one run at a time per folder, and no stale evidence from an earlier
# run. The lock is a directory, which mkdir creates atomically. The previous
# contents are archived under RIFT_ARCHIVE_ROOT, never deleted.
LOCK_DIR="$BASE_DIR/.lock"
mkdir -p "$BASE_DIR"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  if [ -f "$LOCK_DIR/pid" ] && kill -0 "$(cat "$LOCK_DIR/pid" 2>/dev/null)" 2>/dev/null; then
    echo "::error:: another smoke run holds $BASE_DIR (pid $(cat "$LOCK_DIR/pid")); refusing to write into its evidence." >&2
    exit 3
  fi
  echo "::warning:: removing a stale lock in $BASE_DIR (no live process)." >&2
  rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" || { echo "::error:: cannot lock $BASE_DIR" >&2; exit 3; }
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT
if ls "$BASE_DIR"/summary.txt "$BASE_DIR"/call_*.out >/dev/null 2>&1; then
  ARCHIVE="$RIFT_ARCHIVE_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-previous"
  mkdir -p "$ARCHIVE"
  for f in "$BASE_DIR"/summary.txt "$BASE_DIR"/call_*.out "$BASE_DIR"/call_*.err "$BASE_DIR"/call_*.try*.out "$BASE_DIR"/call_*.try*.err; do
    [ -e "$f" ] && mv "$f" "$ARCHIVE/" 2>/dev/null
  done
  # The events of the earlier run are archived with it unless a caller
  # pointed RIFT_EVENTS_FILE somewhere of its own (a shared timeline).
  case "${RIFT_EVENTS_FILE:-}" in ""|"$BASE_DIR"/events.jsonl) [ -e "$BASE_DIR/events.jsonl" ] && mv "$BASE_DIR/events.jsonl" "$ARCHIVE/" ;; esac
  echo "archived the previous run's evidence to $ARCHIVE"
fi
RIFT_EVENTS_FILE="${RIFT_EVENTS_FILE:-$BASE_DIR/events.jsonl}"
export RIFT_EVENTS_FILE

WAZI_SMOKE_CALLS="$(rift_int "${WAZI_SMOKE_CALLS:-}" 25)"
WAZI_SMOKE_MODEL="${WAZI_SMOKE_MODEL:-opencode/deepseek-v4.1-flash-free#high}"
CALL_TIMEOUT="$(rift_int "${WAZI_SMOKE_CALL_TIMEOUT:-}" 180)"
WAZI_SMOKE_TRANSIENT_RETRY_S="$(rift_int "${WAZI_SMOKE_TRANSIENT_RETRY_S:-}" 5)"
WAZI_SMOKE_HEAL_TIME_BUDGET_S="$(rift_int "${WAZI_SMOKE_HEAL_TIME_BUDGET_S:-}" 900)"   # per call: time it may spend on heals and still be healed again
WAZI_RETRY_HEAL_WAIT_S="$(rift_int "${WAZI_RETRY_HEAL_WAIT_S:-}" 300)"                   # longest a transient retry waits for a heal in progress
WAZI_MAX_CONSECUTIVE_FAILURES="$(rift_int "${WAZI_MAX_CONSECUTIVE_FAILURES:-}" 3)"

EGRESS_JSON="${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}"

# 0 = ok, 2 = free-limit (the wall), 3 = other failure, 5 = content refusal.
# Sets CALL_RC (the exit code) and CALL_S (seconds) for the "call" event.
# $2 = the attempt number: an earlier attempt's files are kept as
# call_<seq>.try<k>.out/.err so the transient that caused a retry stays
# visible in the evidence; call_<seq>.out always holds the LAST attempt.
call_llm() {
  local seq="$1" attempt="${2:-1}"
  local out="$BASE_DIR/call_${seq}.out"
  local err="$BASE_DIR/call_${seq}.err"
  local rc cls t0
  t0="$(date +%s%3N)"
  if [ "$attempt" -gt 1 ]; then
    mv -f "$out" "$BASE_DIR/call_${seq}.try$((attempt - 1)).out" 2>/dev/null || true
    mv -f "$err" "$BASE_DIR/call_${seq}.try$((attempt - 1)).err" 2>/dev/null || true
  fi
  timeout --signal=TERM --kill-after=30s "${CALL_TIMEOUT}s" \
    "$OC_BIN" run --auto --archived --model "$WAZI_SMOKE_MODEL" \
    "Reply with exactly SMOKE-${seq} and nothing else." \
    </dev/null >"$out" 2>"$err"
  rc=$?
  CALL_RC="$rc"; CALL_S="$(rift_ms_diff_s "$t0" "$(date +%s%3N)")"
  if grep -q "SMOKE-${seq}" "$out" 2>/dev/null && \
     [ "$(classify_output "$out")" != "free_limit" ]; then
    return 0
  fi
  cls="$(classify_output "$out" "$err")"
  case "$cls" in
    free_limit) return 2 ;;
    filtered)
      echo "call_${seq} exited ${rc}: the reply was refused by a content filter:" >&2
      tail -3 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
      return 5
      ;;
  esac
  echo "call_${seq} exited ${rc} without its marker:" >&2
  tail -3 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
  return 3
}

heal_via_app() {
  # $1 = the exit IP the failed call used ("" when unknown).
  WAZI_BURNED_EXIT_IP="${1:-}" WAZI_WORKLOAD_MODEL="$WAZI_SMOKE_MODEL" \
    bash "$SCRIPT_DIR/start_wazi_app.sh" heal 2>&1
}

echo "=== Wazi quota smoke: ${WAZI_SMOKE_CALLS} attached calls on ${WAZI_SMOKE_MODEL} ==="
ROTS_START="$(egress_rotations)"
emit_event run.begin "calls:=$WAZI_SMOKE_CALLS" "model=$WAZI_SMOKE_MODEL" \
  "rotations=$ROTS_START" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)" \
  "max_consecutive_failures:=$WAZI_MAX_CONSECUTIVE_FAILURES"
OK=0; HEALED=0; FAILED=0
TRANSIENT_RETRIES=0
CONSECUTIVE_FAILURES=0; BREAKER_OPEN=0
START_TS="$(date +%s)"

seq=1; STARTED=0
while [ "$seq" -le "$WAZI_SMOKE_CALLS" ]; do
  STARTED=$((STARTED + 1))   # calls started: a run stopped by the circuit breaker has attempted this many
  attempt=0 healed=0 retried=0 outcome="" last_verdict=other heal_time=0 last_heal_fresh=0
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
    if [ "$verdict" -eq 2 ]; then
      emit_event call "seq:=$seq" "attempt:=$attempt" "verdict=wall" "rc:=$CALL_RC" "seconds:=$CALL_S" "rotations=$(egress_rotations)"
      emit_event wall.hit "seq:=$seq" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      # A second wall used to fail the call at once. With several runners on
      # one exit the fresh exit is burned again before the retried call gets
      # through: that is the quota, not the call. Keep healing while each heal
      # brought an exit the call had not used and the call's heal budget lasts.
      if [ "$healed" -ge 1 ] && { [ "$last_heal_fresh" -eq 0 ] || [ "$WAZI_SMOKE_HEAL_TIME_BUDGET_S" -le 0 ] || [ "$heal_time" -ge "$WAZI_SMOKE_HEAL_TIME_BUDGET_S" ]; }; then
        printf 'call %3d/%d: hit the wall again after its heal\n' "$seq" "$WAZI_SMOKE_CALLS"
        outcome=failed
        break
      fi
      printf 'call %3d/%d: free-tier window hit — app self-heal engaged\n' "$seq" "$WAZI_SMOKE_CALLS"
      heal_t0="$(date +%s)"
      if heal_via_app "$ip_before"; then
        healed=$((healed + 1))
        heal_time=$((heal_time + $(date +%s) - heal_t0))
        last_heal_fresh=0
        [ "$(egress_exit_ip)" != "$ip_before" ] && last_heal_fresh=1
        if [ "$last_heal_fresh" -eq 1 ] && [ "$healed" -gt 1 ]; then
          emit_event call.fresh_exit "seq:=$seq" "attempt:=$attempt" "exit_ip=$(egress_exit_ip)" \
            "heal_s:=$heal_time" "budget_s:=$WAZI_SMOKE_HEAL_TIME_BUDGET_S"
        fi
      else
        # Unchanged from before: a call whose heal did not verify is failed.
        printf 'call %3d/%d: the heal did not verify\n' "$seq" "$WAZI_SMOKE_CALLS"
        outcome=failed
      fi
      [ "$outcome" = failed ] && break
      continue   # Retry the SAME call after the heal (fresh exit re-bound).
    fi
    # Any other failure is retried once after a settle (call.retry); a
    # content-filter refusal (verdict 5) is final.
    emit_event call "seq:=$seq" "attempt:=$attempt" "verdict=other" "rc:=$CALL_RC" "seconds:=$CALL_S" "rotations=$(egress_rotations)"
    if [ "$verdict" -ne 5 ] && [ "$retried" -eq 0 ]; then
      retried=1
      TRANSIENT_RETRIES=$((TRANSIENT_RETRIES + 1))
      # Another runner's bounce may be in progress (the shared engine refuses
      # tunnels for 20-55 s after one): a retry sent into that window fails
      # again and costs the call. Wait for it first.
      heal_wait="$(rift_wait_heal_idle "$WAZI_RETRY_HEAL_WAIT_S")"
      emit_event call.retry "seq:=$seq" "reason=other" "settle_s:=$WAZI_SMOKE_TRANSIENT_RETRY_S" "heal_wait_s:=$heal_wait"
      printf 'call %3d/%d: no answer for a non-quota reason (verdict=%d); retrying the same call once in %ss\n' \
        "$seq" "$WAZI_SMOKE_CALLS" "$verdict" "$WAZI_SMOKE_TRANSIENT_RETRY_S"
      sleep "$WAZI_SMOKE_TRANSIENT_RETRY_S"
      continue
    fi
    outcome=failed
    break
  done

  case "$outcome" in
    ok)
      CONSECUTIVE_FAILURES=0
      emit_event call "seq:=$seq" "attempt:=$attempt" "verdict=ok" "rc:=$CALL_RC" "seconds:=$CALL_S" "rotations=$(egress_rotations)"
      if [ "$healed" -ge 1 ]; then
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
      emit_event call.failed "seq:=$seq" "verdict=$last_verdict" "consecutive_fails:=$CONSECUTIVE_FAILURES" \
        "attempts:=$attempt"
      printf 'call %3d/%d: FAILED (verdict=%d)\n' "$seq" "$WAZI_SMOKE_CALLS" "$last_verdict"
      if [ "$WAZI_MAX_CONSECUTIVE_FAILURES" -gt 0 ] && [ "$CONSECUTIVE_FAILURES" -ge "$WAZI_MAX_CONSECUTIVE_FAILURES" ]; then
        BREAKER_OPEN=1
        echo "::error:: circuit breaker open: ${CONSECUTIVE_FAILURES} call(s) failed in a row (WAZI_MAX_CONSECUTIVE_FAILURES=${WAZI_MAX_CONSECUTIVE_FAILURES}); stopping the run early."
        emit_event run.stopped "reason=circuit_breaker" "at_call:=$seq" "consecutive_fails:=$CONSECUTIVE_FAILURES"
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
  echo "transient_retries: ${TRANSIENT_RETRIES}"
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
emit_event run.summary "ok:=$OK" "healed:=$HEALED" "failed:=$FAILED" "attempted:=$STARTED" "calls:=$WAZI_SMOKE_CALLS" \
  "rotations_start=$ROTS_START" "rotations_end=$ROTS_END" "elapsed_s:=$ELAPSED" \
  "stopped:=$([ "$BREAKER_OPEN" -eq 1 ] && echo true || echo false)" "transient_retries:=$TRANSIENT_RETRIES"

[ "$FAILED" -eq 0 ]

#!/usr/bin/env bash
set -uo pipefail
# Generic autonomous-agent task runner on top of the Wazi Code app.
#
# Every turn is one attached `opencode run` through the app's background
# service, so the app's egress gateway carries the engine traffic behind its
# probe-verified WARP exit. When a turn hits the anonymous free-tier per-IP
# window ("Free usage limit reached" / provider.free-limit), the app is asked
# to heal (its watchdog rotates to a fresh verified exit; we bounce it so the
# engine re-binds) and the SAME turn is retried. Model-variant fallback is the
# last resort when a heal cannot complete.
#
# Turn continuity: every turn is a fresh engine session, so durable state must
# live on the FILESYSTEM (the agent reads/writes the workspace). The tail of
# the previous turn's assistant output is embedded into the next turn's
# prompt so the agent keeps the thread without re-reading everything.
#
# Inputs (environment):
#   TASK_PROMPT_FILE     path to the task file (or set TASK_PROMPT instead)
#   TASK_PROMPT          inline task text (overrides TASK_PROMPT_FILE)
#   TASK_TURNS           sequential agent calls (default 6; 1 = single-shot)
#   TASK_MODEL           default opencode/deepseek-v4.1-flash-free#high
#   TASK_BUDGET_MINUTES  per-turn wall-clock budget (default 25)
#   TASK_HEAL_RETRIES    extra heal+retry attempts per turn (default 3)
#   TASK_ARTIFACT_DIR    where logs/summaries land (default /tmp/wazi-task)
#   TASK_CONTEXT_TAIL_CHARS  chars of previous turn output carried forward
#                             (default 1500; 0 disables carry)
#
# Phase-1 behaviour (docs/baseline.md findings F2 and F6):
#   WAZI_POST_ROTATION_GRACE_S     (120) a NON-quota turn failure within this
#                                  many seconds of a heal or rotation is retried
#                                  once after a 5 s sleep, free of charge
#   WAZI_MAX_CONSECUTIVE_FAILURES  (3) that many failed turns in a row stop the
#                                  run (circuit breaker); 0 disables it
#   WAZI_BOUNCE_ROTATION_WAIT_S    (240) after a non-quota failure the turn is
#                                  bounced "via heal"; no rotation is coming, so
#                                  the heal's rotation wait is capped here
#   A bare 429 never triggers a heal; two in a row on one turn are the wall.
#   JSON events go to ${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}.

ROOT="$(git rev-parse --show-toplevel)" || exit 2
cd "$ROOT" || exit 2
source .github/scripts/factory_common.sh

TASK_TURNS="${TASK_TURNS:-6}"
TASK_MODEL="${TASK_MODEL:-opencode/deepseek-v4.1-flash-free#high}"
TASK_BUDGET_MINUTES="${TASK_BUDGET_MINUTES:-25}"
TASK_HEAL_RETRIES="${TASK_HEAL_RETRIES:-3}"
TASK_ARTIFACT_DIR="${TASK_ARTIFACT_DIR:-/tmp/wazi-task}"
TASK_CONTEXT_TAIL_CHARS="${TASK_CONTEXT_TAIL_CHARS:-1500}"
EGRESS_JSON="${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}"
WAZI_POST_ROTATION_GRACE_S="$(rift_int "${WAZI_POST_ROTATION_GRACE_S:-}" 120)"
WAZI_MAX_CONSECUTIVE_FAILURES="$(rift_int "${WAZI_MAX_CONSECUTIVE_FAILURES:-}" 3)"
WAZI_BOUNCE_ROTATION_WAIT_S="$(rift_int "${WAZI_BOUNCE_ROTATION_WAIT_S:-}" 240)"
POST_ROTATION_RETRY_DELAY_S=5

log() { echo "[agent-task] $*"; }

# --- task text -----------------------------------------------------------------
if [ -n "${TASK_PROMPT:-}" ]; then
  TASK_TEXT="$TASK_PROMPT"
elif [ -n "${TASK_PROMPT_FILE:-}" ] && [ -f "$TASK_PROMPT_FILE" ]; then
  TASK_TEXT="$(cat "$TASK_PROMPT_FILE")"
else
  log "::error:: provide the task via TASK_PROMPT or TASK_PROMPT_FILE (see tasks/example-task.md)."
  exit 2
fi
if [ -z "$TASK_TEXT" ]; then
  log "::error:: the task text is empty."
  exit 2
fi

mkdir -p "$TASK_ARTIFACT_DIR"
EVENT_LOG="$TASK_ARTIFACT_DIR/opencode-events.jsonl"
ERROR_LOG="$TASK_ARTIFACT_DIR/opencode-stderr.log"
: > "$EVENT_LOG"; : > "$ERROR_LOG"

# --- egress state readers (evidence for the run summary) ------------------------
# egress_rotations / egress_exits come from factory_common.sh.

# Classify THIS attempt's output only. A turn's logs accumulate every attempt,
# so an earlier attempt's wall text would otherwise mask a later transient
# (exactly the F2 case: wall, heal, then ERR_PROXY_TUNNEL on the retry).
# $1 = byte offset in the event log before the attempt, $2 = same for stderr.
# Prints free_limit | rate_limit | other.
turn_classify_attempt() {
  local event_offset="$1" error_offset="$2" scratch="$TASK_ARTIFACT_DIR/.classify.$$"
  {
    tail -c "+$((event_offset + 1))" "$turn_event_log" 2>/dev/null || true
    tail -c "+$((error_offset + 1))" "$turn_error_log" 2>/dev/null || true
  } > "$scratch"
  classify_output "$scratch"
  rm -f "$scratch"
}

# Extract the assistant's text output from a turn's JSONL event log and keep
# only the trailing TASK_CONTEXT_TAIL_CHARS characters for the next turn.
turn_output_tail() {
  python3 - "$turn_event_log" "$TASK_CONTEXT_TAIL_CHARS" <<'PY'
import json
import sys

path, tail_chars = sys.argv[1], int(sys.argv[2])
texts = []
try:
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            value = line.strip()
            if not value:
                continue
            try:
                event = json.loads(value)
            except json.JSONDecodeError:
                continue
            kind = event.get("type") or event.get("event") or ""
            if kind in {"text", "message", "assistant"}:
                text = event.get("text") or event.get("content") or ""
                if text:
                    texts.append(str(text))
except OSError:
    pass
joined = "\n".join(texts).strip()
if tail_chars > 0:
    print(joined[-tail_chars:])
else:
    print("")
PY
}

build_turn_prompt() {
  local turn="$1" total="$2" prev_tail="$3" prompt_file="$4"
  {
    printf '%s\n\n' "$TASK_TEXT"
    echo "----------------------------------------------------------------"
    echo "AUTONOMOUS RUN BOOK — this job is split into ${total} sequential turns and this is turn ${turn}."
    echo "- You are in the repository/workspace root; earlier turns may have left work on disk. Inspect before acting."
    echo "- Complete the next coherent chunk of the task, then stop and report."
    echo "- Maintain a running PROGRESS.md: append what this turn changed and what remains."
    if [ "$total" -gt 1 ]; then
      echo "- Keep your final answer short; it is carried into the next turn."
    fi
    if [ -n "$prev_tail" ]; then
      echo
      echo "END OF PREVIOUS TURN'S OUTPUT (context):"
      echo "$prev_tail"
    fi
  } > "$prompt_file"
}

# --- run the turns --------------------------------------------------------------
log "app state before the run:"
bash .github/scripts/start_wazi_app.sh status 2>&1 | sed 's/^/  | /' || true

ROTS_START="$(egress_rotations)"
OK=0; HEALED=0; FAILED=0; FIRST_HEAL_AT=""
POST_ROTATION_RETRIES=0; RATE_LIMIT_RETRIES=0
CONSECUTIVE_FAILURES=0; BREAKER_OPEN=0
START_TS="$(date +%s)"
PREV_TAIL=""
# A heal or rotation an EARLIER process performed (for example the start
# step's bounce) opens the post-rotation grace window for the first turn too.
LAST_ROTATION_TS="$(rift_last_event_epoch heal_verified heal_failed rotation_detected rotation_already_done)"
emit_event agent_task_start "turns:=$TASK_TURNS" "model=$TASK_MODEL" \
  "post_rotation_grace_s:=$WAZI_POST_ROTATION_GRACE_S" "max_consecutive_failures:=$WAZI_MAX_CONSECUTIVE_FAILURES"

turn=1
while [ "$turn" -le "$TASK_TURNS" ]; do
  turn_event_log="$TASK_ARTIFACT_DIR/turn_${turn}.events.jsonl"
  turn_error_log="$TASK_ARTIFACT_DIR/turn_${turn}.stderr"
  : > "$turn_event_log"; : > "$turn_error_log"
  prompt_file="$TASK_ARTIFACT_DIR/turn_${turn}.prompt.md"
  build_turn_prompt "$turn" "$TASK_TURNS" "$PREV_TAIL" "$prompt_file"

  model_in_use="$TASK_MODEL"
  attempt=1
  max_attempts=$(( TASK_HEAL_RETRIES + 1 ))
  turn_ok=0 retried_post_rotation=0 rate_streak=0 last_verdict=3

  while [ "$attempt" -le "$max_attempts" ]; do
    turn_start="$(date +%s)"
    printf '[agent-task] turn %d/%d attempt %d/%d on %s...\n' \
      "$turn" "$TASK_TURNS" "$attempt" "$max_attempts" "$model_in_use"

    rc=0
    event_offset="$(wc -c < "$turn_event_log")"
    error_offset="$(wc -c < "$turn_error_log")"
    state_before="$(egress_read state)"
    ip_before="$(printf '%s' "$state_before" | cut -d'|' -f3)"
    run_opencode_live "$model_in_use" "$TASK_BUDGET_MINUTES" \
      "$prompt_file" "$turn_event_log" "$turn_error_log" || rc=$?
    turn_elapsed=$(( $(date +%s) - turn_start ))
    rift_note_rotation "$state_before" turn "$turn" "$attempt"

    if [ "$rc" -eq 0 ]; then
      turn_ok=1
      printf '[agent-task] turn %d/%d: ok (%ds, attempt %d)\n' \
        "$turn" "$TASK_TURNS" "$turn_elapsed" "$attempt"
      break
    fi

    # 2 = the wall, 4 = bare 429, 3 = any other failure (same code as the smoke).
    case "$(turn_classify_attempt "$event_offset" "$error_offset")" in
      free_limit) verdict=2 ;;
      rate_limit) verdict=4 ;;
      *) verdict=3 ;;
    esac
    read -r verdict rate_streak promoted <<< "$(rift_apply_rate_limit_streak "$verdict" "$rate_streak")"
    last_verdict="$verdict"

    if [ "$verdict" -eq 4 ]; then
      RATE_LIMIT_RETRIES=$((RATE_LIMIT_RETRIES + 1))
      emit_event call_rate_limit "unit=turn" "seq:=$turn" "attempt:=$attempt" "streak:=$rate_streak" "ip=$ip_before"
      printf '[agent-task] turn %d/%d: bare 429 — not treated as the free-tier wall yet; retrying the turn without a heal\n' \
        "$turn" "$TASK_TURNS"
      continue
    fi

    if [ "$verdict" -eq 2 ]; then
      if [ "$promoted" -eq 1 ]; then
        emit_event call_free_limit "unit=turn" "seq:=$turn" "attempt:=$attempt" \
          "detected_by=rate_limit_streak" "streak:=$RIFT_RATE_LIMIT_STREAK" "ip=$ip_before"
        printf '[agent-task] turn %d/%d: second bare 429 in a row — treated as the free-tier wall\n' \
          "$turn" "$TASK_TURNS"
      else
        emit_event call_free_limit "unit=turn" "seq:=$turn" "attempt:=$attempt" \
          "detected_by=wall_message" "burned_ip=$ip_before"
      fi
      printf '[agent-task] turn %d/%d: free-tier window hit — app self-heal engaged\n' \
        "$turn" "$TASK_TURNS"
      [ -z "$FIRST_HEAL_AT" ] && FIRST_HEAL_AT="turn ${turn}"
      if WAZI_BURNED_EXIT_IP="$ip_before" factory_wazi_app_heal; then
        HEALED=$((HEALED+1))
        # fall through: same turn, same model, fresh exit
      fi
      # The heal bounced the app either way: the next seconds are the F2 window.
      LAST_ROTATION_TS="$(date +%s)"
    else
      printf '[agent-task] turn %d/%d: no answer in %ds (rc=%d)\n' \
        "$turn" "$TASK_TURNS" "$turn_elapsed" "$rc"
      # F2: a transient right after a rotation clears within seconds. Retry the
      # same turn once, free of charge, before bouncing anything.
      if [ "$retried_post_rotation" -eq 0 ] && rift_in_grace "$LAST_ROTATION_TS" "$WAZI_POST_ROTATION_GRACE_S"; then
        retried_post_rotation=1
        POST_ROTATION_RETRIES=$((POST_ROTATION_RETRIES + 1))
        emit_event call_retry_post_rotation "unit=turn" "seq:=$turn" "attempt:=$attempt" \
          "verdict:=$verdict" "since_rotation_s:=$(( $(date +%s) - LAST_ROTATION_TS ))" \
          "delay_s:=$POST_ROTATION_RETRY_DELAY_S"
        printf '[agent-task] turn %d/%d: failed right after a rotation — retrying the same turn once in %ds\n' \
          "$turn" "$TASK_TURNS" "$POST_ROTATION_RETRY_DELAY_S"
        sleep "$POST_ROTATION_RETRY_DELAY_S"
        continue
      fi
      # Wedged service or transient engine failure: bounce via heal first. No
      # rotation is coming for a non-quota failure, so cap that wait.
      WAZI_BURNED_EXIT_IP="$ip_before" factory_wazi_app_heal "$WAZI_BOUNCE_ROTATION_WAIT_S" || true
      LAST_ROTATION_TS="$(date +%s)"
    fi
    # Last resort on the final allowed attempt: drop to a lighter model
    # variant (or the catalog-resolved fallback) so one stuck model family
    # can never cost the whole turn.
    if [ "$attempt" -eq "$max_attempts" ]; then
      lighter="$(next_variant_fallback "$model_in_use")"
      if [ -n "$lighter" ] && [ "$lighter" != "$model_in_use" ]; then
        model_in_use="$lighter"
        printf '[agent-task] falling back to lighter model variant: %s\n' "$model_in_use"
      elif [ "$model_in_use" = "$TASK_MODEL" ]; then
        model_in_use="$(resolve_muse_amber_model)"
        printf '[agent-task] falling back to catalog-resolved model: %s\n' "$model_in_use"
      fi
    fi
    attempt=$((attempt+1))
  done

  if [ "$turn_ok" -eq 1 ]; then
    OK=$((OK+1))
    CONSECUTIVE_FAILURES=0
    emit_event call_ok "unit=turn" "seq:=$turn" "attempts:=$attempt"
    PREV_TAIL="$(turn_output_tail)"
  else
    FAILED=$((FAILED+1))
    CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES+1))
    PREV_TAIL=""
    emit_event call_failed "unit=turn" "seq:=$turn" "attempts:=$attempt" \
      "verdict:=$last_verdict" "consecutive:=$CONSECUTIVE_FAILURES"
    printf '[agent-task] turn %d/%d: FAILED after %d attempts\n' \
      "$turn" "$TASK_TURNS" "$max_attempts"
    tail -5 "$turn_error_log" 2>/dev/null | sed 's/^/  | /' >&2 || true
  fi

  # Consolidate the turn's logs into the run-level artifacts.
  cat "$turn_event_log" >> "$EVENT_LOG" 2>/dev/null || true
  cat "$turn_error_log" >> "$ERROR_LOG" 2>/dev/null || true

  # F6: stop instead of failing turn after turn at 90-180 s each.
  if [ "$WAZI_MAX_CONSECUTIVE_FAILURES" -gt 0 ] && [ "$CONSECUTIVE_FAILURES" -ge "$WAZI_MAX_CONSECUTIVE_FAILURES" ]; then
    BREAKER_OPEN=1
    log "::error:: circuit breaker open: ${CONSECUTIVE_FAILURES} turn(s) failed in a row (WAZI_MAX_CONSECUTIVE_FAILURES=${WAZI_MAX_CONSECUTIVE_FAILURES}); stopping the run early."
    emit_event circuit_breaker_open "unit=turn" "consecutive:=$CONSECUTIVE_FAILURES" \
      "limit:=$WAZI_MAX_CONSECUTIVE_FAILURES" "units_done:=$turn" "units_planned:=$TASK_TURNS"
    break
  fi
  turn=$((turn+1))
done

ROTS_END="$(egress_rotations)"
ELAPSED=$(( $(date +%s) - START_TS ))
{
  echo "=== Wazi agent task summary ==="
  echo "task_turns_ok: ${OK}/${TASK_TURNS}"
  echo "turns_healed_after_rotation: ${HEALED}"
  echo "turns_failed: ${FAILED}"
  echo "post_rotation_retries: ${POST_ROTATION_RETRIES}"
  echo "rate_limit_retries: ${RATE_LIMIT_RETRIES}"
  echo "consecutive_failures: ${CONSECUTIVE_FAILURES}"
  echo "circuit_breaker: $([ "$BREAKER_OPEN" -eq 1 ] && echo open || echo closed)"
  echo "first_heal_at: ${FIRST_HEAL_AT:-none}"
  echo "app_rotations_during_run: ${ROTS_START} -> ${ROTS_END}"
  echo "exit_ips_seen: $(egress_exits)"
  echo "elapsed_s: ${ELAPSED}"
  if [ "$BREAKER_OPEN" -eq 1 ]; then
    echo "VERDICT: FAIL — stopped after ${CONSECUTIVE_FAILURES} consecutive failures (circuit breaker)."
  elif [ "$FAILED" -eq 0 ]; then
    echo "VERDICT: PASS — every turn answered; quota never stopped the workload."
  else
    echo "VERDICT: FAIL — ${FAILED} turn(s) failed even after app self-healing."
  fi
} | tee "$TASK_ARTIFACT_DIR/summary.txt"
emit_event agent_task_done "ok:=$OK" "healed:=$HEALED" "failed:=$FAILED" \
  "post_rotation_retries:=$POST_ROTATION_RETRIES" \
  "circuit_breaker:=$([ "$BREAKER_OPEN" -eq 1 ] && echo true || echo false)" "elapsed_s:=$ELAPSED"

append_step_summary "Wazi Agent Task" \
  "$([ "$FAILED" -eq 0 ] && echo PASS || echo FAIL)" \
  "turns: ${OK}/${TASK_TURNS} ok, ${HEALED} healed" \
  "rotations ${ROTS_START}->${ROTS_END}; elapsed ${ELAPSED}s; exits $(egress_exits)" \
  || true

log "app state after the run:"
bash .github/scripts/start_wazi_app.sh status 2>&1 | sed 's/^/  | /' || true

[ "$FAILED" -eq 0 ]

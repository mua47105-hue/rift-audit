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
#   TASK_HEAL_TIME_BUDGET_S  per turn: the time it may spend on heals and still
#                             get attempts free of TASK_HEAL_RETRIES (default
#                             900; 0 = never). Free: an attempt that hit the
#                             wall when its heal then brought an exit the turn
#                             had not used yet, and a retry of an attempt that
#                             died because another runner bounced the engine.
#                             The wall is the quota's doing, not the turn's.
#   WAZI_RETRY_HEAL_WAIT_S   (300) longest a transient retry waits for a heal
#   WAZI_RESUME_WAIT_S       (390) after a pause for the usage window, longest the
#                             turn waits for the app's own exit search to find quota
#                             in progress before it goes out
#   RIFT_MAX_ACTIVE_TURNS   (3) how many turns may use the engine at the same
#                             time, per machine (RIFT_TURN_SLOTS_DIR); 0 = no
#                             limit. Several half-finished turns spend quota
#                             and complete nothing.
#   TASK_QUOTA_PAUSES_PER_TURN  (2) how often a turn may wait for the free
#                             window to reset. The window is about an hour per
#                             exit; when no exit has quota left, the provider's
#                             retryAfterMs says when one will. The pause is
#                             free (the attempt is retried afterwards) and is
#                             capped by WAZI_QUOTA_PAUSE_MAX_S (5400 s; 0 = off).
#   TASK_ARTIFACT_DIR    where logs/summaries land (default /tmp/wazi-task)
#   TASK_CONTEXT_TAIL_CHARS  chars of previous turn output carried forward
#                             (default 1500; 0 disables carry)
#
# Phase-1 behaviour (docs/baseline.md findings F2 and F6):
#   WAZI_TASK_TRANSIENT_RETRY_S    (5) a NON-quota turn failure is retried once
#                                  after this settle, free of charge: the engine
#                                  can still be coming up after a bounce
#   WAZI_MAX_CONSECUTIVE_FAILURES  (3) that many failed turns in a row stop the
#                                  run (circuit breaker); 0 disables it
#   WAZI_BOUNCE_ROTATION_WAIT_S    (240) when the turn fails again, it is
#                                  bounced "via heal"; no rotation is coming, so
#                                  the heal's rotation wait is capped here
#   A 429 is the wall only with free or quota wording near it
#   (rift_patterns.sh); a content-filter refusal is final. JSON events go to
#   the file rift_events.sh names (docs/events.md).

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 2
source .github/scripts/factory_common.sh

TASK_TURNS="${TASK_TURNS:-6}"
TASK_MODEL="${TASK_MODEL:-opencode/deepseek-v4.1-flash-free#high}"
TASK_BUDGET_MINUTES="${TASK_BUDGET_MINUTES:-25}"
TASK_HEAL_RETRIES="${TASK_HEAL_RETRIES:-3}"
TASK_ARTIFACT_DIR="${TASK_ARTIFACT_DIR:-/tmp/wazi-task}"
TASK_CONTEXT_TAIL_CHARS="${TASK_CONTEXT_TAIL_CHARS:-1500}"
EGRESS_JSON="${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}"
WAZI_TASK_TRANSIENT_RETRY_S="$(rift_int "${WAZI_TASK_TRANSIENT_RETRY_S:-}" 5)"
WAZI_MAX_CONSECUTIVE_FAILURES="$(rift_int "${WAZI_MAX_CONSECUTIVE_FAILURES:-}" 3)"
WAZI_BOUNCE_ROTATION_WAIT_S="$(rift_int "${WAZI_BOUNCE_ROTATION_WAIT_S:-}" 240)"
TASK_HEAL_TIME_BUDGET_S="$(rift_int "${TASK_HEAL_TIME_BUDGET_S:-}" 900)"
WAZI_RETRY_HEAL_WAIT_S="$(rift_int "${WAZI_RETRY_HEAL_WAIT_S:-}" 300)"
TASK_QUOTA_PAUSES_PER_TURN="$(rift_int "${TASK_QUOTA_PAUSES_PER_TURN:-}" 2)"
RIFT_MAX_ACTIVE_TURNS="$(rift_int "${RIFT_MAX_ACTIVE_TURNS:-}" 3)"   # turns using the engine at once, per machine; 0 = no limit
export RIFT_MAX_ACTIVE_TURNS

log() { echo "[agent-task] $*"; }
# The heal's probe asks this workload's model (see start_wazi_app.sh).
export WAZI_WORKLOAD_MODEL="${WAZI_WORKLOAD_MODEL:-$TASK_MODEL}"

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
# turn_attempt_has_output <byte_offset> -> exit 0 when this attempt's slice of the
# turn's event log holds an answer or any work: a text event, or a tool call.
# Every one of 44 real turns that succeeded carried a text event; a run that
# ends with neither text nor a tool call has produced nothing.
turn_attempt_has_output() {
  python3 -I - "$turn_event_log" "$1" <<'PY' 2>/dev/null
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
        handle.seek(int(sys.argv[2]))
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            if event.get("type") == "tool_use":
                sys.exit(0)
            if event.get("type") == "text" and str(event.get("text", "")).strip():
                sys.exit(0)
            part = event.get("part")
            if isinstance(part, dict) and part.get("type") == "text" and str(part.get("text", "")).strip():
                sys.exit(0)
except (OSError, ValueError):
    pass
sys.exit(1)
PY
}

# $1 = byte offset in the event log before the attempt, $2 = same for stderr.
# Prints free_limit | filtered | other (the attempt's own output only).
turn_classify_attempt() {
  local event_offset="$1" error_offset="$2" scratch="$TASK_ARTIFACT_DIR/.classify.$$" errors line last="" saw_wall=0
  # The engine's own error events of the attempt decide, and only they: a
  # tool's output (a path such as src/moderation/, or a quoted pattern table)
  # must not turn a free-limit error into a final "content-filter refusal",
  # and a transport error after such output is not a refusal either. The wall
  # counts wherever it appears among them: the engine can write one more
  # error after it ("Failed to drain Session"). Without any error event the
  # whole attempt is classified as before.
  errors="$(python3 -I - "$turn_event_log" "$event_offset" <<'PY' 2>/dev/null
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
        handle.seek(int(sys.argv[2]))
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and event.get("type") == "error":
                error = event.get("error")
                print(json.dumps(error if isinstance(error, str) else error or ""))
except (OSError, ValueError):
    pass
PY
)"
  if [ -n "$errors" ]; then
    while IFS= read -r line; do
      [ "$(printf '%s' "$line" | rift_classify_text -)" = wall ] && saw_wall=1
      last="$line"
    done <<<"$errors"
    if [ "$saw_wall" -eq 1 ]; then echo free_limit; return 0; fi
    [ "$(printf '%s' "$last" | rift_classify_text -)" = filtered ] && { echo filtered; return 0; }
    echo other
    return 0
  fi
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
OK=0; HEALED=0; FAILED=0; STARTED=0; FIRST_HEAL_AT=""
TRANSIENT_RETRIES=0
CONSECUTIVE_FAILURES=0; BREAKER_OPEN=0
START_TS="$(date +%s)"
PREV_TAIL=""
emit_event run.begin "pid:=$$" "calls:=$TASK_TURNS" "model=$TASK_MODEL" "unit=turn" "rotations=$ROTS_START" \
  "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)" "max_consecutive_failures:=$WAZI_MAX_CONSECUTIVE_FAILURES"

own_heal_ms=0   # when this runner's own last heal ended (not another runner's bounce)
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
  turn_ok=0 retried=0 last_verdict=other heal_time=0 runs=0 collateral_retried=0 pauses=0 fresh_exit=0
  burned_ips="" turn_healed=0      # the exits this turn hit the wall on; whether a heal rescued it
  heal_start_ms=0
  STARTED=$((STARTED + 1))

  while [ "$attempt" -le "$max_attempts" ]; do
    turn_start="$(date +%s)"; attempt_start_ms="$(date +%s%3N)"
    runs=$((runs + 1))
    printf '[agent-task] turn %d/%d attempt %d/%d%s on %s...\n' \
      "$turn" "$TASK_TURNS" "$attempt" "$max_attempts" \
      "$([ "$runs" -gt "$attempt" ] && printf ', run %d (a free retry)' "$runs")" "$model_in_use"

    # One of the machine's turn slots for the time the request is in flight
    # (released before any heal or pause, so others can use the quota then).
    rift_turn_slot_acquire
    if [ "$RIFT_TURN_SLOT" -gt 0 ]; then
      [ "$RIFT_TURN_SLOT_WAITED" -gt 0 ] && log "waited ${RIFT_TURN_SLOT_WAITED}s for a free turn slot (${RIFT_TURN_SLOT} of ${RIFT_MAX_ACTIVE_TURNS})"
      emit_event turn.slot_taken "pid:=$$" "seq:=$turn" "attempt:=$attempt" "slot:=$RIFT_TURN_SLOT" "waited_s:=$RIFT_TURN_SLOT_WAITED"
    fi
    rc=0
    event_offset="$(wc -c < "$turn_event_log")"
    error_offset="$(wc -c < "$turn_error_log")"
    state_before="$(egress_read state)"
    ip_before="$(printf '%s' "$state_before" | cut -d'|' -f3)"
    run_opencode_live "$model_in_use" "$TASK_BUDGET_MINUTES" \
      "$prompt_file" "$turn_event_log" "$turn_error_log" 8>&- || rc=$?   # the slot is the runner's, not the call's
    rift_turn_slot_release
    turn_elapsed=$(( $(date +%s) - turn_start ))
    [ "$turn_elapsed" -ge 0 ] || turn_elapsed=0   # a clock step back is not a negative duration
    rift_note_rotation "$state_before" turn "$turn" "$attempt"

    # Exit 0 is an answer only with an answer in it: every one of 44 real
    # turns that succeeded carried a text event; a run that ends without
    # one has produced nothing and is handled like any other failure.
    if [ "$rc" -eq 0 ] && ! turn_attempt_has_output "$event_offset"; then
      printf '[agent-task] turn %d/%d: the engine exited 0 without any text or tool call; treating it as a failure\n' "$turn" "$TASK_TURNS"
      rc=3
    fi
    if [ "$rc" -eq 0 ]; then
      turn_ok=1
      printf '[agent-task] turn %d/%d: ok (%ds, attempt %d)\n' \
        "$turn" "$TASK_TURNS" "$turn_elapsed" "$attempt"
      break
    fi

    # 2 = the wall, 5 = content refusal, 3 = any other failure (same codes as
    # the smoke). Only this attempt's own output is classified.
    case "$(turn_classify_attempt "$event_offset" "$error_offset")" in
      free_limit) verdict=2 ;;
      filtered) verdict=5 ;;
      *) verdict=3 ;;
    esac
    case "$verdict" in
      2) last_verdict=wall ;;
      5) last_verdict=filtered ;;
      *) last_verdict=other ;;
    esac
    emit_event call "pid:=$$" "unit=turn" "seq:=$turn" "attempt:=$attempt" "verdict=$last_verdict" "rc:=$rc" "seconds=$turn_elapsed" \
      "rotations=$(egress_rotations)"

    if [ "$verdict" -eq 5 ]; then
      printf '[agent-task] turn %d/%d: the reply was refused by a content filter; a retry cannot change that\n' \
        "$turn" "$TASK_TURNS"
      break
    fi

    if [ "$verdict" -eq 2 ]; then
      emit_event wall.hit "pid:=$$" "unit=turn" "seq:=$turn" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      wall_ms="$(date +%s%3N)"
      burned_ips="$burned_ips $ip_before"   # the exit the call used: the app rotates as a REACTION to the wall
      turn_healed=1
      printf '[agent-task] turn %d/%d: free-tier window hit — app self-heal engaged\n' \
        "$turn" "$TASK_TURNS"
      [ -z "$FIRST_HEAL_AT" ] && FIRST_HEAL_AT="turn ${turn}"
      heal_t0="$(date +%s)"
      fresh_exit=0 no_quota=0
      heal_start_ms="$(date +%s%3N)"
      if WAZI_BURNED_EXIT_IP="$ip_before" factory_wazi_app_heal; then
        heal_time=$((heal_time + $(date +%s) - heal_t0))
        own_heal_ms="$(date +%s%3N)"
        # fall through: same turn, same model. "A fresh exit" means one this
        # turn has not hit the wall on: the app cycles through a small pool,
        # and an exit the turn burned earlier is not fresh because it differs
        # from the last one. Then the next attempt starts clean: it does not
        # use up one of TASK_HEAL_RETRIES while the turn's heal budget lasts.
        # (Live, eight workers on one exit: a turn lost all four attempts
        # while every heal verified.)
        now_exit="$(egress_exit_ip)"
        case " $burned_ips " in *" $now_exit "*) ;; *) fresh_exit=1 ;; esac
        if [ "$fresh_exit" -eq 1 ]; then
          if [ "$TASK_HEAL_TIME_BUDGET_S" -gt 0 ] && [ "$heal_time" -lt "$TASK_HEAL_TIME_BUDGET_S" ]; then
            max_attempts=$((max_attempts + 1))
            emit_event turn.fresh_exit "pid:=$$" "seq:=$turn" "attempt:=$attempt" "exit_ip=$now_exit" \
              "heal_s:=$heal_time" "budget_s:=$TASK_HEAL_TIME_BUDGET_S"
          fi
        else
          no_quota=1   # the probe passed on an exit this turn already burned: not quota for a whole turn
        fi
      else
        heal_time=$((heal_time + $(date +%s) - heal_t0))
        [ "$heal_time" -ge 0 ] || heal_time=0   # a clock step back is not a negative duration
        # The heal failed. That means "no exit has quota" only when a heal
        # that ran during this call learned it: its probes said so (verdict
        # wall), or it failed for another reason while the app's own search
        # had found no healthy exit. A failure from before this call (another
        # run's, an earlier window's) or a heal that failed while the app
        # still had a healthy exit says nothing: pausing then would sleep for
        # an hour on an engine that has quota.
        if RIFT_ENGINE_MODEL="$model_in_use" rift_no_quota_since "$heal_start_ms"; then no_quota=1; fi
      fi
      # No exit with quota left and the provider said when the window resets:
      # wait for that instead of bouncing in circles. The pause is free and
      # bounded per turn.
      if [ "$no_quota" -eq 1 ] && [ "$pauses" -lt "$TASK_QUOTA_PAUSES_PER_TURN" ]; then
        pause_s="$(rift_quota_pause_s "$turn_event_log" "$event_offset" "$wall_ms")"
        if [ -n "$pause_s" ]; then
          pauses=$((pauses + 1))
          retry_after_ms="$(rift_retry_after_ms "$turn_event_log" "$event_offset")"
          emit_event run.quota_pause "pid:=$$" "unit=turn" "seq:=$turn" "attempt:=$attempt" \
            "retry_after_ms:=$retry_after_ms" "pause_s:=$pause_s"
          printf '[agent-task] turn %d/%d: no exit has free quota left; the provider says the window resets in %d minutes. Pausing %ds (pause %d of %d), then retrying.\n' \
            "$turn" "$TASK_TURNS" "$(( retry_after_ms / 60000 ))" "$pause_s" "$pauses" "$TASK_QUOTA_PAUSES_PER_TURN"
          sleep "$pause_s"
          # The window is open. The app has to find an exit with quota before
          # a call can use it: it searches about every five minutes, and a
          # call sent before that dies on a dead tunnel. Give it time.
          search_wait="$(rift_wait_app_search "${WAZI_RESUME_WAIT_S:-390}")"
          emit_event run.quota_resume "pid:=$$" "unit=turn" "seq:=$turn" "paused_s:=$pause_s" "search_wait_s:=$search_wait"
          continue
        fi
      fi
    else
      printf '[agent-task] turn %d/%d: no answer in %ds (rc=%d)\n' \
        "$turn" "$TASK_TURNS" "$turn_elapsed" "$rc"
      if [ "$retried" -eq 0 ]; then
        # A transient (the engine can still be coming up after a bounce or a
        # rotation): retry the same turn once, free of charge, before bouncing.
        retried=1
        TRANSIENT_RETRIES=$((TRANSIENT_RETRIES + 1))
        # Another runner's bounce may be in progress (the shared engine
        # refuses tunnels for 20-55 s after one): a retry sent into that window
        # fails again and costs an attempt. Wait for it first.
        heal_wait="$(rift_wait_heal_idle "$WAZI_RETRY_HEAL_WAIT_S")"
        heal_time=$((heal_time + heal_wait))
        [ "$heal_wait" -gt 0 ] && printf '[agent-task] turn %d/%d: another heal is in progress; waiting for it before the retry (%ds)\n' \
          "$turn" "$TASK_TURNS" "$heal_wait"
        emit_event call.retry "pid:=$$" "unit=turn" "seq:=$turn" "reason=other" "settle_s:=$WAZI_TASK_TRANSIENT_RETRY_S" "heal_wait_s:=$heal_wait"
        printf '[agent-task] turn %d/%d: retrying the same turn once in %ds\n' \
          "$turn" "$TASK_TURNS" "$WAZI_TASK_TRANSIENT_RETRY_S"
        sleep "$WAZI_TASK_TRANSIENT_RETRY_S"
        continue
      fi
      # Failed again. When a bounce landed on top of this attempt (another
      # runner's heal verified from just before it started onwards), that
      # bounce caused the failure: bouncing again would only kill the other
      # runners' turns in turn. Wait for heals to finish and retry once more,
      # free — once per turn, and its time counts against the turn's heal
      # budget: a turn that keeps failing after a bounce must still be able
      # to fail (the circuit breaker depends on it).
      if [ "$collateral_retried" -eq 0 ] && rift_bounce_overlapped "$attempt_start_ms" "$own_heal_ms" \
         && [ "$TASK_HEAL_TIME_BUDGET_S" -gt 0 ] && [ "$heal_time" -lt "$TASK_HEAL_TIME_BUDGET_S" ]; then
        collateral_retried=1
        heal_wait="$(rift_wait_heal_idle "$WAZI_RETRY_HEAL_WAIT_S")"
        heal_time=$((heal_time + heal_wait + WAZI_TASK_TRANSIENT_RETRY_S))
        TRANSIENT_RETRIES=$((TRANSIENT_RETRIES + 1))
        emit_event call.retry "pid:=$$" "unit=turn" "seq:=$turn" "reason=other" "settle_s:=$WAZI_TASK_TRANSIENT_RETRY_S" \
          "heal_wait_s:=$heal_wait" "collateral:=true"
        printf '[agent-task] turn %d/%d: the engine was bounced under this attempt by another runner; retrying instead of bouncing again\n' \
          "$turn" "$TASK_TURNS"
        sleep "$WAZI_TASK_TRANSIENT_RETRY_S"
        continue
      fi
      # Otherwise bounce via heal. No rotation is coming for a non-quota
      # failure, so cap that wait. Any bounce serves this caller.
      bounce_t0="$(date +%s)"
      WAZI_HEAL_CAUSE=transient WAZI_BURNED_EXIT_IP="$ip_before" factory_wazi_app_heal "$WAZI_BOUNCE_ROTATION_WAIT_S" || true
      own_heal_ms="$(date +%s%3N)"
      heal_time=$((heal_time + $(date +%s) - bounce_t0))   # this heal counts against the budget too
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
    # ok = answered without a heal; healed = answered after one (the summary
    # event must add up: ok + healed + failed == attempted).
    if [ "$turn_healed" -eq 1 ]; then HEALED=$((HEALED+1)); else OK=$((OK+1)); fi
    CONSECUTIVE_FAILURES=0
    emit_event call "pid:=$$" "unit=turn" "seq:=$turn" "attempt:=$attempt" "verdict=ok" "rc:=0" "seconds=$turn_elapsed" "rotations=$(egress_rotations)"
    PREV_TAIL="$(turn_output_tail)"
  else
    FAILED=$((FAILED+1))
    CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES+1))
    PREV_TAIL=""
    emit_event call.failed "pid:=$$" "unit=turn" "seq:=$turn" "verdict=$last_verdict" "consecutive_fails:=$CONSECUTIVE_FAILURES" \
      "attempts:=$runs"
    printf '[agent-task] turn %d/%d: FAILED after %d attempts (%d engine calls)\n' \
      "$turn" "$TASK_TURNS" "$max_attempts" "$runs"
    tail -5 "$turn_error_log" 2>/dev/null | sed 's/^/  | /' >&2 || true
  fi

  # Consolidate the turn's logs into the run-level artifacts.
  cat "$turn_event_log" >> "$EVENT_LOG" 2>/dev/null || true
  cat "$turn_error_log" >> "$ERROR_LOG" 2>/dev/null || true

  # F6: stop instead of failing turn after turn at 90-180 s each.
  if [ "$WAZI_MAX_CONSECUTIVE_FAILURES" -gt 0 ] && [ "$CONSECUTIVE_FAILURES" -ge "$WAZI_MAX_CONSECUTIVE_FAILURES" ]; then
    BREAKER_OPEN=1
    log "::error:: circuit breaker open: ${CONSECUTIVE_FAILURES} turn(s) failed in a row (WAZI_MAX_CONSECUTIVE_FAILURES=${WAZI_MAX_CONSECUTIVE_FAILURES}); stopping the run early."
    emit_event run.stopped "pid:=$$" "unit=turn" "reason=circuit_breaker" "at_call:=$turn" "consecutive_fails:=$CONSECUTIVE_FAILURES"
    break
  fi
  turn=$((turn+1))
done

ROTS_END="$(egress_rotations)"
ELAPSED=$(( $(date +%s) - START_TS ))
{
  echo "=== Wazi agent task summary ==="
  echo "task_turns_ok: $((OK + HEALED))/${TASK_TURNS}"
  echo "turns_healed_after_rotation: ${HEALED}"
  echo "turns_failed: ${FAILED}"
  echo "transient_retries: ${TRANSIENT_RETRIES}"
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
emit_event run.summary "pid:=$$" "unit=turn" "ok:=$OK" "healed:=$HEALED" "failed:=$FAILED" "attempted:=$STARTED" "calls:=$TASK_TURNS" \
  "rotations_start=$ROTS_START" "rotations_end=$ROTS_END" "elapsed_s:=$ELAPSED" \
  "stopped:=$([ "$BREAKER_OPEN" -eq 1 ] && echo true || echo false)" "transient_retries:=$TRANSIENT_RETRIES"

append_step_summary "Wazi Agent Task" \
  "$([ "$FAILED" -eq 0 ] && echo PASS || echo FAIL)" \
  "turns: $((OK + HEALED))/${TASK_TURNS} ok, ${HEALED} healed" \
  "rotations ${ROTS_START}->${ROTS_END}; elapsed ${ELAPSED}s; exits $(egress_exits)" \
  || true

log "app state after the run:"
bash .github/scripts/start_wazi_app.sh status 2>&1 | sed 's/^/  | /' || true

[ "$FAILED" -eq 0 ]

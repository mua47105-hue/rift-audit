#!/usr/bin/env bash
set -uo pipefail
# Run the Wazi Code desktop app itself — headless on a CI runner.
#
# The app is not just a UI: it owns the factory's engine runtime.
#   * It stages the patched opencode-cli and runs `serve --service` — the
#     background service every `opencode run` attaches to (service discovery
#     via ~/.local/state/opencode/service.json).
#   * It runs the Wazi egress gateway on loopback (default port 13430) with
#     routing:true + autoRotate:true by default, so the engine's traffic
#     rides behind a probe-verified WARP exit (bundled usque MASQUE).
#   * Its usage-auto-reset watchdog scans the engine log every 2s and
#     rotates to a fresh verified exit whenever "Free usage limit reached"
#     appears (the anonymous free tier limits per-IP; a fresh exit restores
#     the window). A bounce (app restart) re-binds the engine's connections
#     through the new exit.
#
# Modes:
#   start   (default) ensure Xvfb + app + service + egress, then a live
#           FC_OK probe. If the probe hits the free-tier limit: wait for the
#           app's own rotation, bounce, re-probe (up to WAZI_START_PASSES).
#   bounce  stop the app + engine, relaunch, wait until healthy again. Healthy
#           now means the engine port answers AND the egress gateway accepts a
#           tunnel (see F3 below).
#   heal    multi-pass (up to WAZI_HEAL_PASSES): wait for a NEW egress rotation,
#           bounce, probe. Exit 0 only when a probe passes; 1 after the last pass.
#   status  print app/service/egress/gateway state.
#
# Every mode appends JSON events to ${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}
# (see emit_event in factory_common.sh).
#
# Env: WAZI_HOME (default ~/wazi), WAZI_DISPLAY (:99), WAZI_START_PASSES (3),
#      WAZI_HEAL_PASSES (3), WAZI_HEAL_RETRY_DELAY_S (5), WAZI_ROTATION_WAIT_S (600),
#      WAZI_ROTATION_POLL_S (1), WAZI_PROBE_MODEL, WAZI_SERVICE_WAIT_S (240),
#      WAZI_SERVICE_POLL_S (5), WAZI_BURNED_EXIT_IP (the exit IP that hit the wall).
#      Path overrides for tests: EGRESS_JSON, OC_BIN, WAZI_APP_BIN, WAZI_STAGE_DIR,
#      WAZI_APP_LOG, RIFT_APP_PIDFILE / RIFT_APP_PROCESS_RE (how the app process
#      is found), RIFT_GATEWAY_PROBE=0 (skip the gateway probe),
#      RIFT_GATEWAY_PROBE_URL, RIFT_GATEWAY_ENGINE_URL (hosts the engine itself
#      needs, checked through the same proxy; default: opencode.ai for an
#      opencode/ model, nothing otherwise), RIFT_HEAL_LOCK (the lock file),
#      RIFT_EVENTS_FILE (docs/events.md names the default).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=factory_common.sh
source "$SCRIPT_DIR/factory_common.sh"

WAZI_HOME="${WAZI_HOME:-$HOME/wazi}"
WAZI_DISPLAY="${WAZI_DISPLAY:-:99}"
WAZI_START_PASSES="$(rift_int "${WAZI_START_PASSES:-}" 3)"
WAZI_HEAL_PASSES="$(rift_int "${WAZI_HEAL_PASSES:-}" 3)"
WAZI_HEAL_RETRY_DELAY_S="$(rift_int "${WAZI_HEAL_RETRY_DELAY_S:-}" 5)"
# F4: the old 240 s default was shorter than the app's time to a fresh exit under
# heavy burn, so a heal gave up and bounced into a dead gateway. 600 s, polled
# every second.
WAZI_ROTATION_WAIT_S="$(rift_int "${WAZI_ROTATION_WAIT_S:-}" 600)"
WAZI_ROTATION_POLL_S="$(rift_int "${WAZI_ROTATION_POLL_S:-}" 1)"
WAZI_SERVICE_WAIT_S="$(rift_int "${WAZI_SERVICE_WAIT_S:-}" 240)"
# Another process's heal may be bouncing the shared engine. Wait this long for
# it instead of starting a second bounce that would undo the first. The
# default is a whole heal at its slowest: every pass at its full rotation
# wait, service stop (60), service wait, egress-routing wait (60) and probe
# timeout (120), about 1090 s a pass. A heal that long is legitimate (live:
# 1102 s), and a waiter that gave up at 900 s retried into the middle of the
# bounces it was waiting out.
WAZI_HEAL_LOCK_WAIT_S="$(rift_int "${WAZI_HEAL_LOCK_WAIT_S:-}" $(( WAZI_HEAL_PASSES * (WAZI_ROTATION_WAIT_S + WAZI_SERVICE_WAIT_S + 260) + 120 )))"
WAZI_SERVICE_POLL_S="$(rift_int "${WAZI_SERVICE_POLL_S:-}" 5)"
# The probe asks the workload's own model when the caller names it
# (WAZI_WORKLOAD_MODEL): a probe that passes on another variant proves nothing
# about the one that hit the wall.
WAZI_PROBE_MODEL="${WAZI_PROBE_MODEL:-${WAZI_WORKLOAD_MODEL:-opencode/deepseek-v4.1-flash-free}}"
# The gateway's tunnel probe must also ask a host the engine itself needs.
# The generic probe (a CDN trace) answered 200 while every request to the
# model's host was refused with 502 for eight minutes after a bounce (live,
# run 4): the engine then hung for 90-120 s per call and printed nothing.
# For OpenCode's own provider that host is opencode.ai. With another provider,
# name its host(s) in RIFT_GATEWAY_ENGINE_URL (space separated) to have them
# checked as well; an empty value skips the check.
# The exit IP that hit the wall, captured by the caller BEFORE the call that
# hit it. When the active exit already differs when the wait begins, the
# rotation is already done and the wait is skipped.
WAZI_BURNED_EXIT_IP="${WAZI_BURNED_EXIT_IP:-}"

APP_DIR="$WAZI_HOME/app/wazicode-linux-x64"
APP_BIN="${WAZI_APP_BIN:-$APP_DIR/ai.wazicode}"
APP_CLI="$APP_DIR/resources/opencode-cli"
STAGE_DIR="${WAZI_STAGE_DIR:-$HOME/.config/ai.wazicode.desktop/cli/3.0.0-x64}"
EGRESS_JSON="${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}"
APP_LOG="${WAZI_APP_LOG:-/tmp/wazi-app.log}"

# How the app process is found. Two ways, so a test can drive this script
# against a fake app without ever matching (or killing) a real one:
#   RIFT_APP_PIDFILE     when set, the app is running iff the file names a live
#                        pid, and stop_app kills exactly that pid (and nothing else).
#   RIFT_APP_PROCESS_RE  otherwise, the pgrep/pkill -f pattern for the app.
RIFT_APP_PIDFILE="${RIFT_APP_PIDFILE:-}"
RIFT_APP_PROCESS_RE="${RIFT_APP_PROCESS_RE:-${WAZI_APP_PATTERN:-ai\.wazicode}}"

log() { echo "[wazi-app] $*"; }

# --- app process detection ----------------------------------------------------

rift_app_pid() {
  [ -n "$RIFT_APP_PIDFILE" ] || return 1
  [ -f "$RIFT_APP_PIDFILE" ] || return 1
  local pid
  pid="$(head -n 1 "$RIFT_APP_PIDFILE" 2>/dev/null)"
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$pid"
}

app_running() {
  local pid
  if [ -n "$RIFT_APP_PIDFILE" ]; then
    pid="$(rift_app_pid)" || return 1
    kill -0 "$pid" 2>/dev/null
  else
    pgrep -f -- "$RIFT_APP_PROCESS_RE" >/dev/null 2>&1
  fi
}
xvfb_running() { pgrep -f "Xvfb ${WAZI_DISPLAY}" >/dev/null 2>&1; }

service_url() {
  timeout 15 "$OC_BIN" service status 2>/dev/null | head -1
}

service_alive() {
  local url
  url="$(service_url)"
  [ -n "$url" ] || return 1
  curl -s --max-time 5 -o /dev/null "$url" && return 0 || return 1
}

# --- egress gateway (F3) --------------------------------------------------------
# After a bounce with every candidate burned, the loopback gateway resets
# connections while the engine's own port still answers. So "healthy" must
# also mean: the gateway opens a tunnel. rift_gateway_check sets
#   RIFT_GATEWAY_STATUS  ok | unhealthy | skipped | routing_off
#   RIFT_GATEWAY_CODE    the HTTP code of the last probe ("" when none was made)
RIFT_GATEWAY_STATUS=""; RIFT_GATEWAY_CODE=""

rift_gateway_check() {
  RIFT_GATEWAY_STATUS="ok"; RIFT_GATEWAY_CODE=""; RIFT_GATEWAY_FAILED_URL=""
  if [ "${RIFT_GATEWAY_PROBE:-1}" = "0" ]; then
    RIFT_GATEWAY_STATUS="skipped"
    return 0
  fi
  egress_routing_on || { RIFT_GATEWAY_STATUS="routing_off"; return 0; }
  local port url code urls=()
  port="$(egress_gateway_port)"
  port="${port:-13430}"
  RIFT_GATEWAY_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    -x "http://127.0.0.1:${port}" \
    "${RIFT_GATEWAY_PROBE_URL:-https://www.cloudflare.com/cdn-cgi/trace}" 2>/dev/null)"
  [ "$RIFT_GATEWAY_CODE" = "200" ] || RIFT_GATEWAY_STATUS="unhealthy"
  # ...and the engine's own host through the same proxy. Any answer at all
  # (any code at all) means the tunnel opened; 000 means it was refused.
  if [ "$RIFT_GATEWAY_STATUS" = ok ]; then
    read -ra urls <<<"$(rift_engine_host_urls)"
    for url in "${urls[@]}"; do
      code=000; rc=0
      code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -x "http://127.0.0.1:${port}" "$url" 2>/dev/null)" || rc=$?
      # Any answer from the origin (200, 403, 429...) means the tunnel opened.
      if [ "$rc" -eq 0 ] && [ "$code" != "000" ] && [ -n "$code" ]; then continue; fi
      RIFT_GATEWAY_STATUS="unhealthy"; RIFT_GATEWAY_CODE="$code"; RIFT_GATEWAY_FAILED_URL="$url"
    done
  fi
}

rift_gateway_note() {
  case "$RIFT_GATEWAY_STATUS" in
    ok) echo " egress gateway verified (http_code 200)" ;;
    skipped) echo " egress gateway probe skipped (RIFT_GATEWAY_PROBE=0)" ;;
    routing_off) echo " egress routing is off; gateway probe not needed" ;;
    unhealthy) echo " egress gateway refused the tunnel probe (http_code ${RIFT_GATEWAY_CODE:-000})${RIFT_GATEWAY_FAILED_URL:+ for ${RIFT_GATEWAY_FAILED_URL}}" ;;
    *) echo "" ;;
  esac
}

# --- one heal at a time ---------------------------------------------------------
# rift_heal_lock -> exit 0 with the cross-process heal lock held on fd 9 for the
#   rest of this script (released when it exits, however it exits). The engine
#   is shared by every runner on the machine, so two heals at once means two
#   bounces, and the second one undoes the first. A second healer waits up to
#   WAZI_HEAL_LOCK_WAIT_S for the first and then only probes (see do_heal).
rift_heal_lock() {
  local waited=0
  exec 9>"${RIFT_HEAL_LOCK:-/tmp/rift-heal.lock}" || return 1
  while ! flock -n 9 2>/dev/null; do
    if [ "$waited" -ge "$WAZI_HEAL_LOCK_WAIT_S" ]; then
      log "::warning:: another heal has been running for ${waited}s; not starting a second one."
      emit_event heal.lock_timeout "waited_s:=$waited"
      return 1
    fi
    [ "$waited" -eq 0 ] && log "another heal is in progress; waiting for it instead of bouncing again."
    sleep 1
    waited=$((waited + 1))
  done
  [ "$waited" -gt 0 ] && log "the other heal finished after ${waited}s."
  emit_event heal.lock_taken "waited_s:=$waited" "pid:=$$"
  return 0
}

# --- waits -------------------------------------------------------------------

wait_for_service() {
  local waited=0 next_note=0 alive_seen=0 reason="the app process never appeared"
  local poll="${WAZI_SERVICE_POLL_S:-5}"
  [ "$poll" -gt 0 ] 2>/dev/null || poll=5
  while [ "$waited" -lt "$WAZI_SERVICE_WAIT_S" ]; do
    if ! app_running; then
      sleep "$poll"
      waited=$((waited + poll))
      continue
    fi
    if service_alive; then
      [ "$alive_seen" -eq 1 ] || { alive_seen=1; emit_event service.alive "url=$(service_url)" "waited_s:=$waited"; }
      rift_gateway_check
      case "$RIFT_GATEWAY_STATUS" in
        ok|skipped|routing_off)
          log "background service is healthy after ${waited}s;$(rift_gateway_note)"
          # The service is "ready" only once its gateway has been dealt with,
          # so the gateway event is written first.
          case "$RIFT_GATEWAY_STATUS" in
            ok) emit_event gateway.ready "port:=$(egress_gateway_port)" "waited_s:=$waited" "http_code:=$RIFT_GATEWAY_CODE" ;;
            *) emit_event gateway.skipped "reason=$RIFT_GATEWAY_STATUS" ;;
          esac
          if egress_routing_on; then
            emit_event egress.routing "waited_s:=$waited" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
          fi
          emit_event service.ready "waited_s:=$waited"
          return 0
          ;;
      esac
      # The engine port answers but the gateway does not open tunnels
      # (000 = connection reset, 502 = refused). Keep retrying inside the
      # same budget; the app's own watchdog usually finds a fresh exit.
      reason="the egress gateway refused tunnels (http_code ${RIFT_GATEWAY_CODE:-000}) while the engine port answered"
      emit_event gateway.unhealthy "http_code:=$RIFT_GATEWAY_CODE" "waited_s:=$waited"
      if [ "$waited" -ge "$next_note" ]; then
        log "::warning::$(rift_gateway_note | sed 's/^ //'): waiting for it to recover (${waited}s/${WAZI_SERVICE_WAIT_S}s)."
        next_note=$((waited + 30))
      fi
    else
      reason="the background service never answered"
    fi
    sleep "$poll"
    waited=$((waited + poll))
  done
  log "::error:: background service did not become healthy within ${WAZI_SERVICE_WAIT_S}s: ${reason}."
  emit_event service.unhealthy "waited_s:=$waited" "reason=$reason"
  if [ "$RIFT_GATEWAY_STATUS" = unhealthy ]; then
    emit_event gateway.timeout "port:=$(egress_gateway_port)" "waited_s:=$waited" "last_code=${RIFT_GATEWAY_CODE:-000}"
  fi
  return 1
}

wait_for_egress_routing() {
  local waited=0
  while [ "$waited" -lt 60 ]; do
    egress_routing_on && return 0
    sleep 5
    waited=$((waited+5))
  done
  log "::warning:: egress routing did not report enabled within 60s; the app may still rotate on demand."
  return 0
}

# wait_for_new_rotation <baseline_count> [baseline_last] [burned_ip]
#   Succeeds when rotations[] has grown past the baseline count OR received a
#   newer last entry (the list is a rolling window, so its length alone can
#   miss a rotation that coincides with an expiry). When a burned_ip is given
#   and the active exit already differs from it, the rotation completed before
#   the wait began: say so and return at once (F4b).
wait_for_new_rotation() {
  local baseline="$1" baseline_last="${2:-}" burned_ip="${3:-}"
  local waited=0 next_progress=0 current current_last active fields
  local poll="${WAZI_ROTATION_POLL_S:-1}"
  [ "$poll" -gt 0 ] 2>/dev/null || poll=1
  active="$(egress_exit_ip)"
  emit_event rotation.wait.begin "baseline_count:=$baseline" "wait_s:=$WAZI_ROTATION_WAIT_S" \
    ${baseline_last:+"baseline_last:=$baseline_last"} ${burned_ip:+"burned_ip=$burned_ip"} \
    ${active:+"exit_ip=$active"}
  if [ -n "$burned_ip" ] && [ -n "$active" ] && [ "$active" != "$burned_ip" ]; then
    log "rotation already completed before the wait began (exit ${burned_ip} -> ${active})."
    emit_event rotation.already_done "baseline_count:=$baseline" "burned_ip=$burned_ip" "exit_ip=$active"
    return 0
  fi
  while [ "$waited" -lt "$WAZI_ROTATION_WAIT_S" ]; do
    fields="$(egress_read state)"
    current="${fields%%|*}"
    current_last="$(printf '%s' "$fields" | cut -d'|' -f2)"
    if [ "$current" -gt "$baseline" ] 2>/dev/null \
       || { [ -n "$current_last" ] && [ -n "$baseline_last" ] && [ "$current_last" != "$baseline_last" ]; }; then
      log "rotation completed after ${waited}s (count ${baseline} -> ${current}; active $(egress_active_desc "$fields"))."
      emit_event rotation.observed "from=$baseline" "to=$current" "waited_s=$waited" \
        "exit_ip=$(printf '%s' "$fields" | cut -d'|' -f3)" "transport=$(printf '%s' "$fields" | cut -d'|' -f4)"
      return 0
    fi
    if rift_app_search_unhealthy; then
      log "the app's own exit search ended without a healthy exit: no rotation is coming from it. Bouncing instead (a restart runs the search again)."
      emit_event rotation.stalled "waited_s=$waited" "reason=app_search_unhealthy" "exit_ip=$(egress_exit_ip)"
      return 1
    fi
    if [ "$waited" -ge "$next_progress" ]; then
      log "still waiting for a new egress rotation: ${waited}s/${WAZI_ROTATION_WAIT_S}s, rotations=${current}, active $(egress_active_desc "$fields")."
      next_progress=$(((waited / 30 + 1) * 30))
    fi
    sleep "$poll"
    waited=$((waited + poll))
  done
  log "::warning:: no new egress rotation observed within ${WAZI_ROTATION_WAIT_S}s; $(egress_summary)"
  emit_event rotation.timeout "waited_s:=$waited" "rotations:=$(egress_rotations)" \
    "exit_ip=$(egress_exit_ip)" "transport=$(egress_transport)"
  return 1
}

egress_active_desc() {
  # "<transport> <ip>" from an egress_read state line; falls back to a fresh read.
  local fields="${1:-}" ip transport
  [ -n "$fields" ] || fields="$(egress_read state)"
  ip="$(printf '%s' "$fields" | cut -d'|' -f3)"
  transport="$(printf '%s' "$fields" | cut -d'|' -f4)"
  echo "${transport:-direct} ${ip:--}"
}

# --- launch / bounce ----------------------------------------------------------

ensure_xvfb() {
  xvfb_running && return 0
  if ! command -v Xvfb >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
      timeout 600 sudo apt-get install -y -qq xvfb >/dev/null 2>&1 || true
    fi
  fi
  command -v Xvfb >/dev/null 2>&1 || {
    log "::error:: Xvfb is required to run the app headlessly and could not be installed."
    return 1
  }
  setsid -f Xvfb "$WAZI_DISPLAY" -screen 0 1280x900x24 >/dev/null 2>&1 9>&-
  sleep 2
  xvfb_running
}

launch_app() {
  ensure_xvfb || return 1
  if [ ! -x "$APP_BIN" ]; then
    log "::error:: Wazi app binary not found or not executable: ${APP_BIN}"
    return 1
  fi
  # The app stages the bundled CLI itself; stage the PATCHED binary first so
  # the staged copy can never fall back to the unpatched one (runbook gotcha).
  mkdir -p "$STAGE_DIR"
  install -m 0755 "$APP_CLI" "$STAGE_DIR/opencode-cli" 2>/dev/null || true
  # A pidfile left by an earlier app must never make a dead app look running.
  [ -z "$RIFT_APP_PIDFILE" ] || rm -f "$RIFT_APP_PIDFILE"
  # 9>&- : the app must not inherit the heal lock's descriptor (fd 9), or it
  # would hold the lock for as long as it runs and every later heal would wait.
  DISPLAY="$WAZI_DISPLAY" ELECTRON_DISABLE_SECURITY_WARNINGS=1 \
    setsid -f "$APP_BIN" --no-sandbox --disable-gpu-sandbox >"$APP_LOG" 2>&1 9>&-
  log "app launched on display ${WAZI_DISPLAY} (log: ${APP_LOG})."
  emit_event app.launch "display=$WAZI_DISPLAY"
}

stop_app_process() {
  local pid
  if [ -n "$RIFT_APP_PIDFILE" ]; then
    if pid="$(rift_app_pid)"; then
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "$RIFT_APP_PIDFILE"
  else
    pkill -f -- "$RIFT_APP_PROCESS_RE" >/dev/null 2>&1 || true
  fi
}

stop_engine_process() {
  # The pidfile mode names one process as the whole "app": there is no separate
  # staged engine to stop (and a pattern kill could hit a real one).
  [ -n "$RIFT_APP_PIDFILE" ] && return 0
  pkill -f -- "${STAGE_DIR}/opencode-cli serve" >/dev/null 2>&1 || true
}

stop_app() {
  timeout 60 "$OC_BIN" service stop >/dev/null 2>&1 || true   # bounded: a hang here would hold the heal lock
  stop_app_process
  stop_engine_process
  sleep 2
  stop_engine_process
  emit_event app.stop
}

bounce() {
  log "bouncing the Wazi app (engine re-binds through the active exit)..."
  local t0; t0="$(date +%s%3N)"
  emit_event bounce.begin "ts:=$t0"
  stop_app
  local now
  launch_app || { now="$(date +%s%3N)"; emit_event bounce.failed "ts:=$now" "seconds=$(rift_ms_diff_s "$t0" "$now")" "reason=launch"; return 1; }
  wait_for_service || { now="$(date +%s%3N)"; emit_event bounce.failed "ts:=$now" "seconds=$(rift_ms_diff_s "$t0" "$now")" "reason=service"; return 1; }
  wait_for_egress_routing
  now="$(date +%s%3N)"
  emit_event bounce.done "ts:=$now" "seconds=$(rift_ms_diff_s "$t0" "$now")"
}

# --- live probe ---------------------------------------------------------------

# probe_engine <phase> <pass>  ->  0 = ok, 2 = free-limit (the wall),
#   3 = other failure, 5 = content-filter refusal (final: a retry cannot help).
#   Writes one "probe" event (docs/events.md) carrying the verdict, the exit
#   code and the seconds the probe took.
probe_engine() {
  local phase="${1:-start}" pass="${2:-1}"
  local out="/tmp/wazi-probe-$$.out" err="/tmp/wazi-probe-$$.err" rc cls verdict other
  local t0; t0="$(date +%s%3N)"
  timeout 120 "$OC_BIN" run --auto --archived --model "$WAZI_PROBE_MODEL" \
    "Reply with exactly FC_OK and nothing else." 9>&- \
    </dev/null >"$out" 2>"$err"
  rc=$?
  other=0
  if grep -q "FC_OK" "$out" 2>/dev/null; then
    verdict=ok
  else
    cls="$(classify_output "$out" "$err")"
    case "$cls" in
      free_limit) verdict=wall; other=2 ;;
      filtered) verdict=other; other=5 ;;
      *) verdict=other; other=3 ;;
    esac
    log "probe did not answer FC_OK (phase ${phase}, pass ${pass}, exit ${rc}, ${cls}); last lines:"
    tail -5 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
  fi
  local size=()
  [ "$verdict" = ok ] || size=("out_bytes:=$(wc -c <"$out" 2>/dev/null || echo 0)")   # 0 is the F1 signature
  emit_event probe "phase=$phase" "pass:=$pass" "verdict=$verdict" "rc:=$rc" \
    "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" ${size[@]+"${size[@]}"}
  rm -f "$out" "$err"
  return "$other"
}

# --- modes --------------------------------------------------------------------

do_start() {
  local t0; t0="$(date +%s%3N)"
  emit_event start.begin "passes:=$WAZI_START_PASSES"
  if app_running && service_alive; then
    log "app already running; verifying egress and engine."
    rift_gateway_check
    case "$RIFT_GATEWAY_STATUS" in
      ok|skipped|routing_off)
        emit_event gateway.ready "port:=$(egress_gateway_port)" "waited_s:=0" "http_code:=$RIFT_GATEWAY_CODE"
        emit_event service.ready "source=already_running" "waited_s:=0" ;;
      *)
        # The engine answers but its gateway does not: that is not a usable
        # engine, so wait for the gateway as a fresh launch would.
        wait_for_service || return 1 ;;
    esac
  else
    stop_app
    launch_app || return 1
    wait_for_service || return 1
  fi
  wait_for_egress_routing
  local pass=1 verdict=0 pre_count pre_last pre_ip
  while [ "$pass" -le "$WAZI_START_PASSES" ]; do
    # Capture the exit BEFORE the probe: if the app's watchdog rotates while
    # the probe runs, the wait that follows can recognise it as already done.
    pre_count="$(egress_rotations)"; pre_last="$(egress_last_rotation)"; pre_ip="$(egress_exit_ip)"
    verdict=0; probe_engine start "$pass" || verdict=$?
    if [ "$verdict" -eq 0 ]; then
      log "engine probe passed (pass ${pass}); $(egress_summary)"
      emit_event start.ready "pass=$pass" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" \
        "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      return 0
    fi
    if [ "$verdict" -eq 2 ]; then
      log "free-tier window exhausted (pass ${pass}); waiting for the app's egress rotation, then bouncing."
      wait_for_new_rotation "${pre_count:-0}" "$pre_last" "$pre_ip" || true
    else
      log "engine probe failed (pass ${pass}, verdict ${verdict}); bouncing the app before retrying."
    fi
    bounce || return 1
    pass=$((pass+1))
  done
  log "::error:: engine did not answer FC_OK after ${WAZI_START_PASSES} passes; $(egress_summary)"
  emit_event start.failed "passes:=$WAZI_START_PASSES" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" \
    "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
  return 1
}

# F1: a heal used to bounce once and probe once, and gave up when that one
# probe failed for a non-quota reason (an empty reply right after a bounce was
# the common signature). It now works like do_start: bounce -> probe, up to
# WAZI_HEAL_PASSES passes, and returns 1 only after the last one.
do_heal() {
  local requested_ms; requested_ms="$(date +%s%3N)"
  rift_heal_lock || return 1
  # While this healer waited, another one may have FAILED a heal of the same
  # engine: the same exits, the same result. Not repeating it saves the
  # shared engine three bounces per runner that was waiting (eight runners
  # waited in a live soak; each would have bounced three times).
  local failed_after; failed_after="$(rift_last_event_ms heal.failed)"
  # ...but only when that failure says something about the exits: a heal that
  # failed with the wall verdict, and this caller's problem is the wall too.
  # A heal that failed for another reason, or a caller who wants a bounce
  # after a non-quota failure, must still run its own.
  # ...and only while the exit is still the one that heal's last probe burned
  # (a heal rotates as it goes, so this caller's burned exit is old news): a
  # rotation since that failure means an exit nobody has probed yet, worth a
  # pass of our own.
  local failed_verdict; failed_verdict="$(rift_last_event_value heal.failed verdict)"
  local active_at_entry; active_at_entry="$(egress_exit_ip)"
  if [ -n "$failed_after" ] && [ "$failed_after" -ge "$requested_ms" ] \
     && [ "${WAZI_HEAL_CAUSE:-wall}" = "wall" ] && [ "$failed_verdict" = "wall" ] \
     && { [ -z "${WAZI_BURNED_EXIT_IP:-}" ] || [ "$active_at_entry" = "$(rift_last_event_value heal.failed exit_ip)" ]; }; then
    log "another heal failed after this one was asked for; not repeating it."
    emit_event heal.not_repeated "waited_ms:=$(( $(date +%s%3N) - requested_ms ))" "verdict=$failed_verdict" "pid:=$$"
    return 1
  fi
  app_running || { log "app is not running; starting it."; do_start; return $?; }
  local pass=1 verdict=0 probes=0 last_verdict=other baseline baseline_last pass_ip now
  local probe_count probe_last probe_ip
  local t0; t0="$(date +%s%3N)"
  emit_event heal.begin "ts:=$t0" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)" "pid:=$$"
  # While this healer waited for the lock, another process may have finished a
  # heal of the same shared engine. Then the bounce is done: probe, and bounce
  # only if the probe says the engine is still not usable.
  # ...unless that heal ended on the exit THIS call burned. Its one-call probe
  # passes where a whole turn does not (seen live: a turn lost every attempt
  # while each heal "verified by probe alone" on the same exit). A caller that
  # asks for a bounce after a non-quota failure (WAZI_HEAL_CAUSE=transient) is
  # served by any bounce, so for it the exit does not matter.
  local healed_after active_now same_burned_exit=0
  healed_after="$(rift_last_heal_verified_ms)"; active_now="$(egress_exit_ip)"
  if [ "${WAZI_HEAL_CAUSE:-wall}" = "wall" ] && [ -n "${WAZI_BURNED_EXIT_IP:-}" ] && [ "$active_now" = "$WAZI_BURNED_EXIT_IP" ]; then
    same_burned_exit=1
  fi
  if [ -n "$healed_after" ] && [ "$healed_after" -ge "$requested_ms" ] && [ "$same_burned_exit" -eq 0 ]; then
    log "a heal started by another process finished after this one was asked for; probing instead of bouncing again."
    emit_event heal.coalesced "waited_ms:=$(( $(date +%s%3N) - requested_ms ))" "pid:=$$"
    verdict=0; probe_engine heal 1 || verdict=$?
    probes=$((probes + 1))   # this probe counts too (the verifier compares probes with the probe events)
    if [ "$verdict" -eq 0 ]; then
      log "heal verified by probe alone (the other process did the bounce); $(egress_summary)"
      now="$(date +%s%3N)"
      emit_event heal.verified "ts:=$now" "probes:=1" "coalesced:=true" "pid:=$$" "seconds=$(rift_ms_diff_s "$t0" "$now")" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      return 0
    fi
    emit_event heal.coalesced_probe_failed "verdict=$([ "$verdict" -eq 2 ] && echo wall || echo other)" "pid:=$$"
    pass=2   # that probe was the first pass; the loop starts after it
  elif [ -n "$healed_after" ] && [ "$healed_after" -ge "$requested_ms" ]; then
    log "the heal done by another process ended on the exit this call burned (${WAZI_BURNED_EXIT_IP}): its probe says nothing about a whole turn. Waiting for a new rotation."
    emit_event heal.coalesced_declined "exit_ip=$active_now" "burned_ip=$WAZI_BURNED_EXIT_IP" "pid:=$$"
  fi
  while [ "$pass" -le "$WAZI_HEAL_PASSES" ]; do
    # Baseline for THIS pass, taken before anything else happens in it.
    baseline="$(egress_rotations)"; baseline_last="$(egress_last_rotation)"; pass_ip="$(egress_exit_ip)"
    emit_event heal.pass "pass:=$pass" "passes:=$WAZI_HEAL_PASSES" "rotations:=$baseline" "exit_ip=$pass_ip" "pid:=$$"
    if [ "$pass" -eq 1 ]; then
      log "heal pass ${pass}/${WAZI_HEAL_PASSES}: waiting for a new egress rotation (baseline count ${baseline})."
      if ! wait_for_new_rotation "${baseline:-0}" "$baseline_last" "$WAZI_BURNED_EXIT_IP"; then
        # No rotation observed: force one by bouncing, which re-establishes the
        # engine behind the current (possibly fresh) exit.
        log "no rotation observed; bouncing anyway to re-bind the engine."
      fi
    fi
    if ! bounce; then
      log "::warning:: heal pass ${pass}/${WAZI_HEAL_PASSES}: the bounce did not bring the service back."
      emit_event heal.bounce_failed "pass:=$pass"
      pass=$((pass+1))
      continue
    fi
    log "heal pass ${pass}/${WAZI_HEAL_PASSES}: probing the engine."
    # The rotation state as the probe goes out: the exit the probe will use
    # and the rotations it includes. A rotation from this moment on is one this
    # pass has not tried; one from before has been tried by the probe that is
    # about to run (or by the pass's own wait).
    probe_count="$(egress_rotations)"; probe_last="$(egress_last_rotation)"; probe_ip="$(egress_exit_ip)"
    verdict=0; probe_engine heal "$pass" || verdict=$?
    probes=$((probes + 1))
    case "$verdict" in
      0) last_verdict=ok ;;
      2) last_verdict=wall ;;
      *) last_verdict=other ;;
    esac
    case "$verdict" in
      0)
        log "heal verified (pass ${pass}/${WAZI_HEAL_PASSES}); $(egress_summary)"
        now="$(date +%s%3N)"
        emit_event heal.verified "ts:=$now" "probes:=$probes" "seconds=$(rift_ms_diff_s "$t0" "$now")" \
          "rotations:=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)" "pid:=$$"
        return 0
        ;;
      2)
        log "free-tier window exhausted on heal pass ${pass}/${WAZI_HEAL_PASSES}."
        if [ "$pass" -lt "$WAZI_HEAL_PASSES" ]; then
          log "waiting for the app's next egress rotation, then bouncing again."
          # The burned exit is the one the failed probe used and the baseline
          # is the rotation state as that probe went out — not the pass's own
          # baseline, which is older: a rotation that landed during this pass
          # was already tried by the probe that just failed (seen live: the
          # second pass bounced straight back onto the burned exit). A rotation
          # that came with the 429 itself is later than the baseline, so it
          # still counts as new.
          wait_for_new_rotation "${probe_count:-${baseline:-0}}" "${probe_last:-$baseline_last}" "${probe_ip:-$pass_ip}" || true
        fi
        ;;
      *)
        log "::warning:: heal pass ${pass}/${WAZI_HEAL_PASSES}: probe did not pass (verdict ${verdict})."
        emit_event heal.probe_failed "pass:=$pass" "verdict:=$verdict"
        # A bounce is followed by a short settle before the next one: the
        # transient right after a re-bind clears within a few seconds (F2).
        if [ "$pass" -lt "$WAZI_HEAL_PASSES" ] && [ "$WAZI_HEAL_RETRY_DELAY_S" -gt 0 ]; then
          sleep "$WAZI_HEAL_RETRY_DELAY_S"
        fi
        ;;
    esac
    pass=$((pass+1))
  done
  log "::error:: heal did not verify after ${WAZI_HEAL_PASSES} pass(es); $(egress_summary)"
  now="$(date +%s%3N)"
  emit_event heal.failed "ts:=$now" "probes:=$probes" "verdict=$last_verdict" "passes:=$WAZI_HEAL_PASSES" \
    "seconds=$(rift_ms_diff_s "$t0" "$now")" "rotations:=$(egress_rotations)" \
    "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)" "pid:=$$"
  return 1
}

do_status() {
  rift_gateway_check
  echo "app_process: $(app_running && echo running || echo stopped)"
  echo "xvfb_${WAZI_DISPLAY}: $(xvfb_running && echo running || echo stopped)"
  echo "service_url: $(service_url || echo unavailable)"
  echo "service_alive: $(service_alive && echo yes || echo no)"
  echo "egress: $(egress_summary)"
  echo "egress_gateway: $(rift_gateway_note | sed 's/^ //')"
  exit 0
}

MODE="${1:-start}"
case "$MODE" in
  start)  do_start ;;
  bounce) bounce ;;
  heal)   do_heal ;;
  status) do_status ;;
  *) echo "usage: start_wazi_app.sh [start|bounce|heal|status]" >&2; exit 2 ;;
esac

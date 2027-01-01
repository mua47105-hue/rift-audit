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
#   bounce  stop the app + engine, relaunch, wait until healthy again.
#   heal    wait for a NEW egress rotation (vs the current count), bounce,
#           then verify with a live probe. Exit 0 only when the probe passes.
#   status  print app/service/egress state.
#
# Env: WAZI_HOME (default ~/wazi), WAZI_DISPLAY (:99), WAZI_START_PASSES (3),
#      WAZI_ROTATION_WAIT_S (240), WAZI_PROBE_MODEL, WAZI_SERVICE_WAIT_S (240).

WAZI_HOME="${WAZI_HOME:-$HOME/wazi}"
WAZI_DISPLAY="${WAZI_DISPLAY:-:99}"
WAZI_START_PASSES="${WAZI_START_PASSES:-3}"
WAZI_ROTATION_WAIT_S="${WAZI_ROTATION_WAIT_S:-240}"
WAZI_SERVICE_WAIT_S="${WAZI_SERVICE_WAIT_S:-240}"
WAZI_PROBE_MODEL="${WAZI_PROBE_MODEL:-opencode/deepseek-v4.1-flash-free}"
# RIFT (phase 1): heal retries. After a bounce the engine can refuse the first
# probe while it is still coming up; do_start always retried, do_heal did not.
WAZI_HEAL_PROBE_TRIES="${WAZI_HEAL_PROBE_TRIES:-3}"
WAZI_HEAL_PROBE_SETTLE_S="${WAZI_HEAL_PROBE_SETTLE_S:-5}"
# RIFT (phase 1): after a bounce, wait for the loopback gateway to carry traffic
# before probing; the engine port answers before the gateway has an upstream.
WAZI_GATEWAY_WAIT_S="${WAZI_GATEWAY_WAIT_S:-60}"

APP_DIR="$WAZI_HOME/app/wazicode-linux-x64"
APP_BIN="$APP_DIR/ai.wazicode"
APP_CLI="$APP_DIR/resources/opencode-cli"
STAGE_DIR="$HOME/.config/ai.wazicode.desktop/cli/3.0.0-x64"
EGRESS_JSON="$HOME/.config/ai.wazicode.desktop/egress/egress.json"
APP_LOG="${WAZI_APP_LOG:-/tmp/wazi-app.log}"

if [ -x "$HOME/.local/bin/opencode" ]; then
  # The install script hard-gates this binary to the Wazi engine version —
  # prefer it over anything else an image may put on PATH.
  OC_BIN="$HOME/.local/bin/opencode"
elif command -v opencode >/dev/null 2>&1; then
  OC_BIN="$(command -v opencode)"
else
  OC_BIN="$HOME/.local/bin/opencode"
fi

log() { echo "[wazi-app] $*"; }

# RIFT (phase 1): structured events, silent beside the text output.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=rift_events.sh
[ -f "$SCRIPT_DIR/rift_events.sh" ] && . "$SCRIPT_DIR/rift_events.sh"

# --- state readers -----------------------------------------------------------

# RIFT (phase 1): the app's process pattern, overridable so a test on a fake
# app can never match, stop or count the real one. The default is the
# template's literal pattern.
WAZI_APP_PATTERN="${WAZI_APP_PATTERN:-ai\.wazicode}"

app_running() { pgrep -f "$WAZI_APP_PATTERN" >/dev/null 2>&1; }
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

egress_rotations() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        state = json.load(handle)
    print(len(state.get("rotations") or []))
except Exception:
    print(-1)
' "$EGRESS_JSON" 2>/dev/null || echo -1
}

egress_routing_on() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        state = json.load(handle)
    print("yes" if state.get("routing") else "no")
except Exception:
    print("no")
' "$EGRESS_JSON" 2>/dev/null | grep -qx yes
}

egress_summary() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        state = json.load(handle)
    active = state.get("active") or {}
    print(
        "routing=%s autoRotate=%s rotations=%d active_transport=%s exit_ip=%s"
        % (
            state.get("routing"),
            state.get("autoRotate"),
            len(state.get("rotations") or []),
            active.get("transport") or "direct",
            active.get("ip") or "-",
        )
    )
except Exception as exc:
    print("egress state unreadable: %s" % exc)
' "$EGRESS_JSON" 2>/dev/null
}

# --- waits -------------------------------------------------------------------

wait_for_service() {
  local waited=0
  while [ "$waited" -lt "$WAZI_SERVICE_WAIT_S" ]; do
    app_running || { sleep 5; waited=$((waited+5)); continue; }
    if service_alive; then rift_emit service.alive "url=$(service_url)" "waited_s=$waited"; return 0; fi
    sleep 5
    waited=$((waited+5))
  done
  log "::error:: background service did not become healthy within ${WAZI_SERVICE_WAIT_S}s"
  return 1
}

wait_for_egress_routing() {
  local waited=0
  while [ "$waited" -lt 60 ]; do
    if egress_routing_on; then rift_emit egress.routing "waited_s=$waited" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"; return 0; fi
    sleep 5
    waited=$((waited+5))
  done
  log "::warning:: egress routing did not report enabled within 60s; the app may still rotate on demand."
  return 0
}

wait_for_new_rotation() {
  local baseline="$1" waited=0 current
  while [ "$waited" -lt "$WAZI_ROTATION_WAIT_S" ]; do
    current="$(egress_rotations)"
    if [ "$current" -gt "$baseline" ] 2>/dev/null; then
      log "rotation completed (count ${baseline} -> ${current})."
      rift_emit rotation.observed "from=$baseline" "to=$current" "waited_s=$waited" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      return 0
    fi
    sleep 5
    waited=$((waited+5))
  done
  log "::warning:: no new egress rotation observed within ${WAZI_ROTATION_WAIT_S}s."
  rift_emit rotation.timeout "waited_s=$waited" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
  return 1
}

# RIFT (phase 1): the active exit as event fields (never the gateway URL).
egress_transport() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        print((json.load(handle).get("active") or {}).get("transport") or "direct")
except Exception:
    print("-")
' "$EGRESS_JSON" 2>/dev/null || echo "-"
}
egress_exit_ip() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        print((json.load(handle).get("active") or {}).get("ip") or "-")
except Exception:
    print("-")
' "$EGRESS_JSON" 2>/dev/null || echo "-"
}

gateway_port() {
  python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as handle:
        print(int(json.load(handle).get("gatewayPort") or 13430))
except Exception:
    print(13430)
' "$EGRESS_JSON" 2>/dev/null || echo 13430
}

# RIFT (phase 1): wait until the loopback gateway carries traffic. The engine
# port answers before the gateway has an upstream (phase-0 finding F3), so this
# is the readiness a probe actually needs. Emits gateway.ready or gateway.timeout.
wait_for_gateway() {
  local waited=0 port code=""
  port="$(gateway_port)"
  while [ "$waited" -lt "$WAZI_GATEWAY_WAIT_S" ]; do
    code="$(curl -s -o /dev/null --max-time 8 -w '%{http_code}' -x "http://127.0.0.1:${port}" https://cloudflare.com/cdn-cgi/trace 2>/dev/null)"
    if [ "$code" = "200" ]; then
      rift_emit gateway.ready "port=$port" "waited_s=$waited"
      return 0
    fi
    sleep 2
    waited=$((waited+2))
  done
  rift_emit gateway.timeout "port=$port" "waited_s=$waited" "last_code=${code:-none}"
  return 1
}

# --- launch / bounce ----------------------------------------------------------

ensure_xvfb() {
  xvfb_running && return 0
  if ! command -v Xvfb >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
      sudo apt-get install -y -qq xvfb >/dev/null 2>&1 || true
    fi
  fi
  command -v Xvfb >/dev/null 2>&1 || {
    log "::error:: Xvfb is required to run the app headlessly and could not be installed."
    return 1
  }
  setsid -f Xvfb "$WAZI_DISPLAY" -screen 0 1280x900x24 >/dev/null 2>&1
  sleep 2
  xvfb_running
}

launch_app() {
  ensure_xvfb || return 1
  # The app stages the bundled CLI itself; stage the PATCHED binary first so
  # the staged copy can never fall back to the unpatched one (runbook gotcha).
  mkdir -p "$STAGE_DIR"
  install -m 0755 "$APP_CLI" "$STAGE_DIR/opencode-cli" 2>/dev/null || true
  DISPLAY="$WAZI_DISPLAY" ELECTRON_DISABLE_SECURITY_WARNINGS=1 \
    setsid -f "$APP_BIN" --no-sandbox --disable-gpu-sandbox >"$APP_LOG" 2>&1
  log "app launched on display ${WAZI_DISPLAY} (log: ${APP_LOG})."
  rift_emit app.launch "display=$WAZI_DISPLAY"
}

stop_app() {
  "$OC_BIN" service stop >/dev/null 2>&1 || true
  pkill -f "$WAZI_APP_PATTERN" >/dev/null 2>&1 || true
  pkill -f "${STAGE_DIR}/opencode-cli serve" >/dev/null 2>&1 || true
  sleep 2
  pkill -f "${STAGE_DIR}/opencode-cli serve" >/dev/null 2>&1 || true
}

bounce() {
  log "bouncing the Wazi app (engine re-binds through the active exit)..."
  local t0; t0="$(date +%s%3N)"
  rift_emit bounce.begin
  stop_app
  launch_app || return 1
  wait_for_service || return 1
  wait_for_egress_routing
  rift_emit bounce.done "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")"
}

# --- live probe ---------------------------------------------------------------

# 0 = ok, 2 = free-limit, 3 = other failure. $1 = phase label for events (start|heal).
probe_engine() {
  local phase="${1:-start}" out="/tmp/wazi-probe-$$.out" err="/tmp/wazi-probe-$$.err" rc t0 verdict out_bytes
  t0="$(date +%s%3N)"
  timeout 120 "$OC_BIN" run --auto --archived --model "$WAZI_PROBE_MODEL" \
    "Reply with exactly FC_OK and nothing else." \
    </dev/null >"$out" 2>"$err"
  rc=$?
  if grep -q "FC_OK" "$out" 2>/dev/null; then
    rm -f "$out" "$err"; rift_emit probe "phase=$phase" "verdict=ok" "rc=$rc" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")"; return 0
  fi
  if { cat "$out" "$err" 2>/dev/null; } | grep -qiE 'free usage limit|provider\.free-limit'; then
    rm -f "$out" "$err"; rift_emit probe "phase=$phase" "verdict=wall" "rc=$rc" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")"; return 2
  fi
  verdict=other
  log "probe failed (exit ${rc}); last lines:"
  tail -5 "$out" "$err" 2>/dev/null | sed 's/^/  | /' >&2
  out_bytes="$(wc -c <"$out" 2>/dev/null || echo 0)"
  rm -f "$out" "$err"
  rift_emit probe "phase=$phase" "verdict=$verdict" "rc=$rc" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" "out_bytes=$out_bytes"
  return 3
}

# --- modes --------------------------------------------------------------------

do_start() {
  local t0; t0="$(date +%s%3N)"
  rift_emit start.begin "passes=$WAZI_START_PASSES"
  if app_running && service_alive; then
    log "app already running; verifying egress and engine."
  else
    stop_app
    launch_app || return 1
    wait_for_service || return 1
  fi
  wait_for_egress_routing
  wait_for_gateway || true
  local pass=1 verdict
  while [ "$pass" -le "$WAZI_START_PASSES" ]; do
    verdict=0; probe_engine start || verdict=$?
    if [ "$verdict" -eq 0 ]; then
      log "engine probe passed (pass ${pass}); $(egress_summary)"
      rift_emit start.ready "pass=$pass" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      return 0
    fi
    if [ "$verdict" -eq 2 ]; then
      log "free-tier window exhausted (pass ${pass}); waiting for the app's egress rotation, then bouncing."
      local baseline
      baseline="$(egress_rotations)"
      wait_for_new_rotation "${baseline:-0}" || true
    else
      log "engine probe failed (pass ${pass}); bouncing the app before retrying."
    fi
    bounce || return 1
    wait_for_gateway || true
    pass=$((pass+1))
  done
  log "::error:: engine did not answer FC_OK after ${WAZI_START_PASSES} passes; $(egress_summary)"
  rift_emit start.failed "passes=$WAZI_START_PASSES" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
  return 1
}

do_heal() {
  app_running || { log "app is not running; starting it."; do_start; return $?; }
  local t0; t0="$(date +%s%3N)"
  rift_emit heal.begin "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
  local baseline
  baseline="$(egress_rotations)"
  if ! wait_for_new_rotation "${baseline:-0}"; then
    # No rotation observed: force one by bouncing, which re-establishes the
    # engine behind the current (possibly fresh) exit.
    log "no rotation observed; bouncing anyway to re-bind the engine."
  fi
  bounce || return 1
  wait_for_gateway || true
  # RIFT (phase 1): probe up to WAZI_HEAL_PROBE_TRIES times. A wall verdict is
  # final for this exit (the caller decides what to do); any other failure is
  # retried after a short settle, because the engine can still be coming up
  # after the bounce (phase-0 finding F1).
  local verdict=0 try=1
  while :; do
    verdict=0; probe_engine heal "$try" || verdict=$?
    if [ "$verdict" -eq 0 ]; then
      log "heal verified; $(egress_summary)"
      rift_emit heal.verified "probes=$try" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
      return 0
    fi
    if [ "$verdict" -ne 3 ] || [ "$try" -ge "$WAZI_HEAL_PROBE_TRIES" ]; then
      break
    fi
    log "probe not answered after the bounce (try ${try}/${WAZI_HEAL_PROBE_TRIES}, verdict=${verdict}); retrying in ${WAZI_HEAL_PROBE_SETTLE_S}s."
    sleep "$WAZI_HEAL_PROBE_SETTLE_S"
    try=$((try+1))
  done
  log "::warning:: heal completed but the probe did not pass (verdict=${verdict}); $(egress_summary)"
  rift_emit heal.failed "probes=$try" "verdict=$verdict" "seconds=$(rift_ms_diff_s "$t0" "$(date +%s%3N)")" "rotations=$(egress_rotations)" "transport=$(egress_transport)" "exit_ip=$(egress_exit_ip)"
  return 1
}

do_status() {
  echo "app_process: $(app_running && echo running || echo stopped)"
  echo "xvfb_${WAZI_DISPLAY}: $(xvfb_running && echo running || echo stopped)"
  echo "service_url: $(service_url || echo unavailable)"
  echo "service_alive: $(service_alive && echo yes || echo no)"
  echo "egress: $(egress_summary)"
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

#!/usr/bin/env bash
# rift e2e: relay + bridge (attached to the running Wazi engine) + sim phone.
#
# Usage: rift/e2e/relay_e2e.sh [--duplicate] [--offline-retry] [--max-wait 180]
#        RIFT_RELAY_BOUNCE=1 rift/e2e/relay_e2e.sh ...   # restart the relay mid-conversation
# Exit 0 only if the phone got the real model's reply and exactly one run happened.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
REPO="$ROOT"
E2E="${RIFT_E2E_DIR:-/tmp/rift-e2e}"
PORT="${RIFT_RELAY_PORT:-8787}"
SERVICE_JSON="${RIFT_SERVICE_JSON:-$HOME/.local/state/opencode/service.json}"
WORK="$E2E/work"
mkdir -p "$WORK"

if [ ! -f "$SERVICE_JSON" ]; then
  echo "rift e2e: no engine service.json at $SERVICE_JSON (start the Wazi app first)" >&2
  exit 3
fi

# Per-run random device tokens, 0600, never printed.
TOKENS="$E2E/tokens.json"
PC_TOK="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
PHONE_TOK="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"
umask 077
python3 - "$PC_TOK" "$PHONE_TOK" > "$TOKENS" <<'PY'
import json, sys
print(json.dumps({"pc-1": {"token": sys.argv[1], "owner": "owner-1", "role": "desktop"},
                  "phone-1": {"token": sys.argv[2], "owner": "owner-1", "role": "mobile"}}))
PY
rm -f "$E2E/bridge-state.json"

cleanup() {
  [ -n "${BRIDGE_PID:-}" ] && kill "$BRIDGE_PID" 2>/dev/null || true
  [ -n "${RELAY_PID:-}" ] && kill "$RELAY_PID" 2>/dev/null || true
  wait 2>/dev/null || true
}
trap cleanup EXIT

start_relay() {
  (cd "$REPO" && RIFT_TOKENS_FILE="$TOKENS" exec python3 -m rift.relay --host 127.0.0.1 --port "$PORT") >> "$E2E/relay.log" 2>&1 &
  RELAY_PID=$!
  for _ in $(seq 1 50); do
    grep -q relay_listening "$E2E/relay.log" 2>/dev/null && return 0
    sleep 0.1
  done
  echo "relay did not start"; cat "$E2E/relay.log"; exit 3
}
: > "$E2E/relay.log"
start_relay

(cd "$REPO" && RIFT_BRIDGE_TOKEN="$PC_TOK" RIFT_HEAL_CMD="${RIFT_HEAL_CMD:-cd $ROOT && bash .github/scripts/start_wazi_app.sh heal}" exec python3 -m rift.bridge \
   --relay "ws://127.0.0.1:$PORT" --device-id pc-1 --name rift-bridge \
   --service-json "$SERVICE_JSON" --roots "$WORK" \
   --state-file "$E2E/bridge-state.json" --egress-json "$HOME/.config/ai.wazicode.desktop/egress/egress.json") > "$E2E/bridge.log" 2>&1 &
BRIDGE_PID=$!
for _ in $(seq 1 50); do
  grep -q relay_connected "$E2E/bridge.log" 2>/dev/null && break
  sleep 0.1
done
grep -q relay_connected "$E2E/bridge.log" || { echo "bridge did not connect"; cat "$E2E/bridge.log"; exit 3; }

set +e
if [ "${RIFT_RELAY_BOUNCE:-0}" = "1" ]; then
  # Kill and restart the relay while the phone is mid-conversation.
  (cd "$REPO" && RIFT_PHONE_TOKEN="$PHONE_TOK" python3 -m rift.sim_phone --relay "ws://127.0.0.1:$PORT" \
     --device-id phone-1 --bounce-wait 3 --json "$E2E/last-run.json" "$@") &
  SIM_PID=$!
  sleep 1.2
  kill "$RELAY_PID" 2>/dev/null; wait "$RELAY_PID" 2>/dev/null
  echo "--- relay bounced"
  sleep 0.3
  start_relay
  wait "$SIM_PID"; RC=$?
else
  (cd "$REPO" && RIFT_PHONE_TOKEN="$PHONE_TOK" python3 -m rift.sim_phone --relay "ws://127.0.0.1:$PORT" \
     --device-id phone-1 --json "$E2E/last-run.json" "$@")
  RC=$?
fi
set -e
echo "--- relay log (device events only)"; grep -E 'device_(connected|disconnected)|relay_listening' "$E2E/relay.log" | tail -8
echo "--- bridge log"; grep -vE 'token|password' "$E2E/bridge.log" | tail -6
exit $RC

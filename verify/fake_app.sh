#!/usr/bin/env bash
# A scripted stand-in for the Wazi Electron app process, for tests only.
#
# Installed as $WAZI_HOME/app/wazicode-linux-x64/ai.wazicode in a throwaway
# layout. Its only job is to exist under a command line that start_wazi_app.sh
# recognises (`pgrep -f "ai\.wazicode"`) and to go away when stopped. When
# $FAKE_ROTATE_AFTER_MS is set, it appends a rotation to the fake egress.json
# after that delay, so a test can exercise "rotation observed".
set -u
# When a trigger file ($FAKE_ROTATE_TRIGGER) appears, append one rotation to the
# fake egress.json and remove the trigger. A file, not an environment variable, so
# a test can fire a rotation while the app is already running.
if [ -n "${FAKE_ROTATE_TRIGGER:-}" ] && [ -f "${FAKE_EGRESS_JSON:-/nonexistent}" ]; then
  # The watcher runs under a command line that carries the fake name, so the
  # same pattern that stops the fake app stops the watcher too. A plain
  # subshell kept the script's own command line, survived every cleanup, and
  # each leftover appended a rotation the next time the trigger appeared.
  exec -a "ai.wazicode-fake --watcher" bash -c '
    trigger="$1"; egress="$2"
    while [ ! -e "$trigger" ]; do sleep 0.5; done
    python3 - "$egress" <<PYIN
import json, sys, time
path = sys.argv[1]
state = json.load(open(path))
state.setdefault("rotations", []).append(int(time.time() * 1000))
state.setdefault("history", []).append({"at": int(time.time() * 1000), "transport": "fake", "ip": "203.0.113.1", "ok": True})
state["active"] = {"transport": "fake", "ip": "203.0.113.1"}
json.dump(state, open(path, "w"))
PYIN
    rm -f "$trigger"
  ' watcher "$FAKE_ROTATE_TRIGGER" "$FAKE_EGRESS_JSON" &
fi
exec -a "ai.wazicode-fake --no-sandbox" sleep 600

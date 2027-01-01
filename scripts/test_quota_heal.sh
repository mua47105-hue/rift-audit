#!/usr/bin/env bash
# test_quota_heal.sh — drives the REAL quota-engine scripts against a FAKE
# runtime. Phase-1 harness for the fixes in docs/baseline.md (F1, F2, F3, F4,
# F6, the shared pattern table and the event stream).
#
# Needs: bash, python3, coreutils, procps (pgrep/pkill), util-linux (setsid,
# timeout). NOT needed: the 347 MB Wazi app, Xvfb, a real opencode, or any
# network — every path the scripts touch is overridden into one temp dir.
#
# How it stays isolated (a real Wazi app may be running on this machine):
#   * HOME, WAZI_HOME, the staged-CLI dir, the app log, egress.json, the smoke
#     and task artifact dirs and the events file all live in the temp dir.
#   * The app process is found ONLY through RIFT_APP_PROCESS_RE (a pattern
#     unique to this run, matched by the fake app's argv[0]) or
#     RIFT_APP_PIDFILE. The default pattern "ai\.wazicode" is never used: the
#     driver refuses to run a script unless one of the two overrides is set.
#   * Xvfb, opencode and curl are fakes on PATH (private display number).
#   * Cleanup kills by recorded pid or by this run's unique pattern, never by
#     the real app's name.
#
# Exit 0 = every case passed; 1 = at least one failure; 2 = the harness itself
# could not be built. Prints one PASS/FAIL line per case.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 2
ORIG_PATH="$PATH"
T="$(mktemp -d "${TMPDIR:-/tmp}/rift-quota-test.XXXXXX")" || exit 2
# Unique per run: the fake app's argv[0] is "ai.wazicode <TOKEN>", so the
# pattern below can only ever match this run's own fake processes.
TOKEN="rift-$(basename "$T" | tr -c 'A-Za-z0-9.' '_')"
APP_RE="ai\\.wazicode ${TOKEN}"
APP_ARGV0="ai.wazicode ${TOKEN}"
# A password that must never appear in any event the runtime scripts write.
SECRET="rift-fake-pw-DO-NOT-LOG-7f3a"

PASS=0; FAIL=0; CHECKS=0
CASE_N=0; CASE_TITLE="" CASE_FAILED=0; EVENTS=""

# --- reporting ------------------------------------------------------------------
case_begin() {
  CASE_N=$((CASE_N + 1)); CASE_TITLE="$1"; CASE_FAILED=0
  EVENTS="$T/events-$(printf '%02d' "$CASE_N").jsonl"
  rt_set RIFT_EVENTS_FILE "$EVENTS"   # every case gets its own event stream
  echo; echo "== case: ${CASE_TITLE}"
}
case_end() {
  if [ "$CASE_FAILED" -eq 0 ]; then PASS=$((PASS + 1)); echo "PASS  ${CASE_TITLE}"
  else FAIL=$((FAIL + 1)); echo "FAIL  ${CASE_TITLE}"; fi
}
ok()   { CHECKS=$((CHECKS + 1)); echo "    ok   $*"; }
bad()  { CHECKS=$((CHECKS + 1)); CASE_FAILED=1; echo "    FAIL $*"; }
check() {   # check <label> <command...>  : passes when the command exits 0; its output is shown on failure
  local label="$1" out rc; shift
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then ok "$label"; else bad "$label (exit ${rc})${out:+: $out}"; fi
}
check_eq() {   # check_eq <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected [$2], got [$3]"; fi
}
check_grep() {   # check_grep <label> <file> <ERE>
  if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1: no match for /$3/ in $2"; fi
}
check_not_grep() {   # check_not_grep <label> <file> <ERE>
  if grep -qE -- "$3" "$2" 2>/dev/null; then bad "$1: unexpected match for /$3/ in $2"; else ok "$1"; fi
}
check_lt() {   # check_lt <label> <value> <bound>
  if [ "$2" -lt "$3" ] 2>/dev/null; then ok "$1 ($2 < $3)"; else bad "$1: $2 is not below $3"; fi
}
cleanup() {
  # Only this run's own fake processes: by recorded pid, or by the unique pattern.
  [ -f "$T/xvfb.pid" ] && kill "$(cat "$T/xvfb.pid")" 2>/dev/null
  pkill -f -- "$APP_RE" 2>/dev/null
  [ -f "$T/app.pid" ] && kill "$(head -n 1 "$T/app.pid")" 2>/dev/null
  if [ "$FAIL" -gt 0 ] && [ "${RIFT_TEST_KEEP:-1}" = "1" ]; then
    echo "harness: kept the fake runtime for inspection: $T" >&2
  else
    rm -rf "$T"
  fi
}
trap cleanup EXIT

# --- the fake runtime ---------------------------------------------------------------
mkdir -p "$T/bin" "$T/home" "$T/wazi" "$T/stage" || exit 2

cat > "$T/bin/rift_fake_lib.sh" <<'EOF'
# Shared by the fake opencode / curl. Never looks for the app by its real name.
rift_fake_app_running() {
  local pid
  if [ -n "${RIFT_APP_PIDFILE:-}" ]; then
    [ -f "$RIFT_APP_PIDFILE" ] || return 1
    pid="$(head -n 1 "$RIFT_APP_PIDFILE" 2>/dev/null)"
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    kill -0 "$pid" 2>/dev/null
  elif [ -n "${RIFT_APP_PROCESS_RE:-}" ]; then
    pgrep -f -- "$RIFT_APP_PROCESS_RE" >/dev/null 2>&1
  else
    return 1
  fi
}
rift_fake_ctl_get() {   # <key> <default> : newest value of a key in the control file
  local line
  line="$(grep -E "^$1=" "$FAKE_DIR/ctl" 2>/dev/null | tail -n 1)"
  if [ -n "$line" ]; then printf '%s\n' "${line#*=}"; else printf '%s\n' "$2"; fi
}
rift_fake_rotate() {   # the app's watchdog: a new exit becomes active (optionally a little later)
  if [ "${FAKE_ROTATE_DELAY:-0}" = "0" ]; then
    python3 -I "$FAKE_DIR/bin/egressctl" "$EGRESS_JSON" rotate >/dev/null 2>&1 || true
  else
    ( sleep "$FAKE_ROTATE_DELAY"; python3 -I "$FAKE_DIR/bin/egressctl" "$EGRESS_JSON" rotate ) >/dev/null 2>&1 &
  fi
}
rift_fake_pop() {   # <queue> : first line of the queue file, then remove it; "ok" when empty
  local q="$FAKE_DIR/$1.queue" line
  line="$(head -n 1 "$q" 2>/dev/null)"
  [ -n "$line" ] && sed -i '1d' "$q"
  printf '%s\n' "${line:-ok}"
}
EOF

cat > "$T/bin/egressctl" <<'EOF'
"""Editor for the harness's fake egress.json (the shape of the app's real state file)."""
import json
import sys
import time

path, cmd = sys.argv[1], sys.argv[2]


def load():
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def save(state):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(state, handle)


if cmd == "init":
    save({
        "routing": True, "autoRotate": True, "gatewayPort": 13430,
        "active": {"transport": "WARP built-in (MASQUE)",
                   # the real file carries a password-bearing loopback proxy URL
                   "proxyUrl": "http://wazi:%s@127.0.0.1:13430" % sys.argv[3],
                   "ip": "203.0.113.7", "since": 1798730838928},
        "buckets": {},
        "rotations": [1798728354287, 1798728397282],
        "history": [
            {"at": 1798728354287, "transport": "WARP built-in (MASQUE)", "ip": "198.51.100.1", "ok": True},
            {"at": 1798728397282, "transport": "WARP built-in (MASQUE)", "ip": "203.0.113.7", "ok": True},
        ],
    })
    sys.exit(0)

state = load()
if cmd == "rotate":
    ip = sys.argv[3] if len(sys.argv) > 3 else "198.51.100.%d" % (len(state["rotations"]) + 10)
    now = int(time.time() * 1000)
    state["rotations"].append(now)
    state["active"]["ip"] = ip
    state["active"]["transport"] = "WARP built-in (WireGuard)"
    state["active"]["since"] = now
    state["history"].append({"at": now, "transport": "WARP built-in (WireGuard)", "ip": ip, "ok": True})
elif cmd == "set":
    state[sys.argv[3]] = json.loads(sys.argv[4])
elif cmd == "get":
    key = sys.argv[3]
    if key == "count":
        print(len(state["rotations"]))
    elif key == "ip":
        print(state["active"]["ip"])
    else:
        print(json.dumps(state.get(key)))
    sys.exit(0)
else:
    sys.exit(2)
save(state)
EOF

cat > "$T/bin/ai.wazicode" <<'EOF'
#!/bin/bash
# Fake Wazi desktop app: a long-lived process the runtime can find and stop.
: "${FAKE_DIR:?}"
echo "$$" >> "$FAKE_DIR/app-launches.log"
[ -z "${RIFT_APP_PIDFILE:-}" ] || echo "$$" > "$RIFT_APP_PIDFILE"
exec -a "${FAKE_APP_ARGV0:-ai.wazicode}" sleep 100000
EOF

cat > "$T/bin/Xvfb" <<'EOF'
#!/bin/bash
# Fake Xvfb: argv[0] is what start_wazi_app.sh's pgrep looks for.
: "${FAKE_DIR:?}"
echo "$$" > "$FAKE_DIR/xvfb.pid"
exec -a "Xvfb ${1:-:99}" sleep 100000
EOF

cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
# Fake curl. The runtime uses two shapes:
#   service liveness : curl -s --max-time 5 -o /dev/null <url>         -> exit 0 (7 when ctl has service_down=1)
#   gateway probe    : curl ... -w '%{http_code}' -x http://... <url>  -> prints ctl gateway_code (default 200)
: "${FAKE_DIR:?}"
source "$FAKE_DIR/bin/rift_fake_lib.sh"
printf '%s %s\n' "$(date +%s%3N)" "$*" >> "$FAKE_DIR/curl.log"
gateway=0
for arg in "$@"; do [ "$arg" = "-x" ] && gateway=1; done
if [ "$gateway" -eq 1 ]; then
  printf '%s' "$(rift_fake_ctl_get gateway_code 200)"
  exit 0
fi
[ "$(rift_fake_ctl_get service_down 0)" = "1" ] && exit 7
exit 0
EOF

cat > "$T/bin/opencode" <<'EOF'
#!/bin/bash
# Fake `opencode` engine. No engine, no network. `run` is routed by its prompt
# to a queue file in $FAKE_DIR and pops one behaviour per invocation:
#   ok        answer with the marker (FC_OK / SMOKE-<n> / a text event)
#   wall      the free-tier wall (strong patterns), exit 1
#   tunnel    ERR_PROXY_TUNNEL ... 502 Bad Gateway (the F2 transient), exit 1
#   429       a bare 429 (weak rate-limit signal), exit 1
#   fail      exit 1 with no output at all (the F1 signature)
#   <any>+rotate   same, and the app's watchdog rotates to a new exit
# An empty queue answers ok. Every invocation is logged to $FAKE_DIR/opencode.log.
: "${FAKE_DIR:?}"
source "$FAKE_DIR/bin/rift_fake_lib.sh"
sub="${1:-}"
case "$sub" in
  service)
    case "${2:-}" in
      status) rift_fake_app_running && { echo "http://opencode.invalid/"; exit 0; }; exit 1 ;;
      stop) exit 0 ;;
      *) exit 2 ;;
    esac ;;
  models) exit 0 ;;
  --version|version) echo "opencode v3.0.0 (fake)"; exit 0 ;;
  run)
    for prompt; do :; done   # the prompt is the last argument
    case "$prompt" in
      *FC_OK*) queue=probe ;;
      *SMOKE-*) queue=call ;;
      *) queue=turn ;;
    esac
    raw="$(rift_fake_pop "$queue")"
    behaviour="${raw%%+*}"
    printf '%s run queue=%s behaviour=%s\n' "$(date +%s%3N)" "$queue" "$raw" >> "$FAKE_DIR/opencode.log"
    case "$raw" in *+rotate*) rift_fake_rotate ;; esac
    case "$behaviour" in
      ok)
        case "$queue" in
          probe) echo "FC_OK" ;;
          call) echo "SMOKE-${prompt#*SMOKE-}" | sed -E 's/^(SMOKE-[0-9]+).*/\1/' ;;
          turn) echo "{\"type\":\"text\",\"text\":\"turn done\"}" ;;
        esac
        exit 0 ;;
      wall)
        echo "{\"type\":\"error\",\"error\":\"provider.free-limit: FreeUsageLimitError\"}"
        echo "Free usage limit reached" >&2
        exit 1 ;;
      tunnel) echo "ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway" >&2; exit 1 ;;
      429) echo "{\"type\":\"error\",\"error\":\"429 Too Many Requests\"}"; exit 1 ;;
      fail) exit 1 ;;
      *) echo "fake opencode: unknown behaviour '$behaviour'" >&2; exit 2 ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$T/bin/opencode" "$T/bin/curl" "$T/bin/Xvfb" "$T/bin/ai.wazicode"

cat > "$T/check_events.py" <<'EOF'
"""Assertions on an events file. Usage: check_events.py <file> <verb> ..."""
import json
import re
import sys

TS_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")


def load(path):
    events = []
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            line = line.rstrip("\n")
            if not line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                sys.exit("line %d is not JSON: %r" % (number, line[:120]))
            if not isinstance(event, dict) or "type" not in event or not isinstance(event.get("ts"), str) \
                    or not TS_RE.match(event["ts"]):
                sys.exit("line %d lacks a valid ts/type: %r" % (number, line[:120]))
            events.append(event)
    return events


def main():
    path, verb = sys.argv[1], sys.argv[2]
    events = load(path)
    types = [e["type"] for e in events]
    if verb == "subseq":  # the given types occur, in this order (not necessarily adjacent)
        rest = iter(types)
        sys.exit(0 if all(t in rest for t in sys.argv[3:]) else 1)
    if verb == "count":   # count <type> <n>
        sys.exit(0 if types.count(sys.argv[3]) == int(sys.argv[4]) else 1)
    if verb == "notype":
        sys.exit(0 if sys.argv[3] not in types else 1)
    if verb == "firstpos":   # prints the index of the first event of <type> (-1 when absent)
        print(types.index(sys.argv[3]) if sys.argv[3] in types else -1)
        return
    if verb == "field":   # field <type> <key> : prints the value from the FIRST event of <type>
        for e in events:
            if e["type"] == sys.argv[3]:
                print(e.get(sys.argv[4]))
                return
        print("")
        return
    if verb == "has":     # has <type> <key=value>... : some event of <type> carries all the fields
        want = dict(p.split("=", 1) for p in sys.argv[4:])
        for e in events:
            if e["type"] == sys.argv[3] and all(str(e.get(k)) == v for k, v in want.items()):
                sys.exit(0)
        sys.exit(1)
    if verb == "clean":   # clean <secret> : valid shape, and no credential or redaction ever reached the file
        text = open(path, encoding="utf-8").read()
        forbidden = ["password", "passwd", r"http://127\.0\.0\.1:", r"https?://", sys.argv[3], r"\[redacted\]"]
        hits = [p for p in forbidden if re.search(p, text, re.I)]
        sys.exit("forbidden content: %s" % hits if hits else 0)
    if verb == "types":
        print(" ".join(types))
        return
    sys.exit("unknown verb")


main()
EOF

python3 -I "$T/bin/egressctl" "$T/egress.json" init "$SECRET" || { echo "cannot build harness"; exit 2; }
: > "$T/ctl"

# --- the driver ----------------------------------------------------------------------
RT_ENV=()
rt_set() {   # rt_set <KEY> <VALUE>  (replaces an existing KEY)
  local i entry
  for i in "${!RT_ENV[@]}"; do
    entry="${RT_ENV[i]}"
    if [ "${entry%%=*}" = "$1" ]; then RT_ENV[i]="$1=$2"; return 0; fi
  done
  RT_ENV+=("$1=$2")
}
rt_fresh() {   # the baseline environment for a case: every path inside $T, fast polls
  RT_ENV=(
    "HOME=$T/home"
    "PATH=$T/bin:$ORIG_PATH"
    "FAKE_DIR=$T"
    "EGRESS_JSON=$T/egress.json"
    "OC_BIN=$T/bin/opencode"
    "WAZI_HOME=$T/wazi"
    "WAZI_APP_BIN=$T/bin/ai.wazicode"
    "WAZI_STAGE_DIR=$T/stage"
    "WAZI_APP_LOG=$T/wazi-app.log"
    "WAZI_DISPLAY=:97"
    "RIFT_EVENTS_FILE=$EVENTS"
    "RIFT_GATEWAY_PROBE=0"
    "WAZI_SERVICE_POLL_S=1"
    "WAZI_ROTATION_WAIT_S=8"
    "WAZI_SERVICE_WAIT_S=20"
    "WAZI_HEAL_RETRY_DELAY_S=1"
    "FAKE_APP_ARGV0=$APP_ARGV0"
  )
}
mode_pattern() { rt_set RIFT_APP_PROCESS_RE "$APP_RE"; }   # the pgrep/pkill path, with a unique pattern
mode_pidfile() { rt_set RIFT_APP_PIDFILE "$T/app.pid"; }   # the pidfile path: no pgrep/pkill at all

# run_rt <script-name> [args...]  -> runs .github/scripts/<name> against the fake runtime
run_rt() {
  local guarded=0 entry
  for entry in ${RT_ENV[@]+"${RT_ENV[@]}"}; do
    case "$entry" in RIFT_APP_PIDFILE=*|RIFT_APP_PROCESS_RE=*) guarded=1 ;; esac
  done
  if [ "$guarded" -ne 1 ]; then
    echo "REFUSED: $1 would look for the app by its default pattern" >&2
    return 99
  fi
  env ${RT_ENV[@]+"${RT_ENV[@]}"} bash ".github/scripts/$1" ${2:+"${@:2}"}
}
fake_app_stop() {   # between cases: stop only this run's fake app
  pkill -f -- "$APP_RE" 2>/dev/null
  if [ -f "$T/app.pid" ]; then kill "$(head -n 1 "$T/app.pid")" 2>/dev/null; rm -f "$T/app.pid"; fi
  sleep 0.3
}
queue() { local name="$1"; shift; printf '%s\n' "$@" | sed '/^$/d' > "$T/$name.queue"; }   # queue <name> <behaviour...>
ctl() { printf '%s=%s\n' "$1" "$2" >> "$T/ctl"; }               # ctl <key> <value> (newest wins)
egress() { python3 -I "$T/bin/egressctl" "$T/egress.json" "$@"; }
ev() { python3 -I "$T/check_events.py" "$EVENTS" "$@"; }
now_ms() { date +%s%3N; }
calls_seen() { grep 'queue=call' "$T/opencode.log" 2>/dev/null | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//'; }
turns_seen() { grep 'queue=turn' "$T/opencode.log" 2>/dev/null | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//'; }

# ======================================================================================
echo "quota-heal harness: fake runtime in $T (app pattern: $APP_RE)"

# ---- case: start launches the app and the first probe passes --------------------------------
case_begin "start: launches the fake app, service ready, first probe passes"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$T/app-launches.log"
queue probe ok
run_rt start_wazi_app.sh start > "$T/start.log" 2>&1; rc=$?
check_eq "start exits 0" 0 "$rc"
check_grep "log: probe passed on pass 1" "$T/start.log" 'engine probe passed \(pass 1\)'
check_grep "log: gateway probe skipped (RIFT_GATEWAY_PROBE=0)" "$T/start.log" 'egress gateway probe skipped'
check "events: app_stopped, app_launched, gateway_skipped, service_ready, probe_passed in order" \
  ev subseq app_stopped app_launched gateway_skipped service_ready probe_passed
check "events: exactly one app_launched" ev count app_launched 1
check "events: probe_passed carries the mode and the active exit ip" ev has probe_passed "ip=203.0.113.7" "mode=start"
run_rt start_wazi_app.sh status > "$T/status.log" 2>&1
check_eq "status exits 0" 0 "$?"
check_grep "status: app_process running" "$T/status.log" '^app_process: running$'
check_grep "status: service_alive yes" "$T/status.log" '^service_alive: yes$'
check_grep "status: egress summary" "$T/status.log" '^egress: routing=True autoRotate=True rotations=2 active_transport=WARP built-in \(MASQUE\) exit_ip=203\.0\.113\.7$'
check_grep "status: gateway line" "$T/status.log" '^egress_gateway: egress gateway probe skipped'
check_not_grep "status output never prints the password or a loopback URL" "$T/status.log" "$SECRET|127\.0\.0\.1"
case_end

# ---- case F1: heal succeeds on pass 2 ----------------------------------------------------------
case_begin "F1: heal succeeds on pass 2 after the first post-bounce probe fails"
: > "$T/opencode.log"
# The app rotates ~2 s into the heal's wait (as the real watchdog does).
( sleep 2; egress rotate ) >/dev/null 2>&1 &
queue probe fail ok
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7      # the exit the call burned; still active when the wait begins
run_rt start_wazi_app.sh heal > "$T/heal1.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check_grep "log: pass 1 announced" "$T/heal1.log" 'heal pass 1/3'
check_grep "log: pass 1 probe failed with the F1 signature (exit 1, nothing after 'last lines:')" "$T/heal1.log" 'probe failed \(exit 1\); last lines:'
check_grep "log: pass 2 announced" "$T/heal1.log" 'heal pass 2/3'
check_grep "log: heal verified on pass 2" "$T/heal1.log" 'heal verified \(pass 2/3\)'
check "events: heal_pass, rotation_wait_start, rotation_detected, bounce, probe_failed, heal_pass, bounce, probe_passed, heal_verified" \
  ev subseq heal_pass rotation_wait_start rotation_detected app_stopped app_launched service_ready probe_failed \
  heal_pass app_stopped app_launched service_ready probe_passed heal_verified
check "events: exactly two heal_pass" ev count heal_pass 2
check "events: exactly one probe_failed" ev count probe_failed 1
check "events: no heal_failed" ev notype heal_failed
check "events: heal_verified says passes_used=2 of 3" ev has heal_verified "passes_used=2" "passes=3"
waited="$(ev field rotation_detected waited_s)"
check_lt "F4a: the rotation was detected by 1 s polling, not the old 5 s poll (waited_s)" "$waited" 4
check_grep "log: rotation completed line names count and active exit" "$T/heal1.log" \
  'rotation completed after [0-9]+s \(count 2 -> 3; active WARP built-in \(WireGuard\) 198\.51\.100\.[0-9]+\)\.'
check_eq "the probe ran exactly twice (fail, then ok)" "fail ok" "$(grep 'queue=probe' "$T/opencode.log" | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//')"
case_end

# ---- case F1 (negative): returns 1 only after every pass --------------------------------------
case_begin "F1: heal returns 1 only after every pass (probe fails on every pass)"
egress rotate >/dev/null            # already rotated, so pass 1 does not wait
queue probe fail fail
rt_set WAZI_HEAL_PASSES 2
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7
run_rt start_wazi_app.sh heal > "$T/heal2.log" 2>&1; rc=$?
check_eq "heal exits 1" 1 "$rc"
check_grep "log: gave up only after 2 passes" "$T/heal2.log" 'heal did not verify after 2 pass\(es\)'
check "events: two heal_pass then heal_failed" ev subseq heal_pass heal_pass heal_failed
check "events: exactly two probe_failed (one per pass)" ev count probe_failed 2
check "events: no heal_verified" ev notype heal_verified
case_end

# ---- case: the post-bounce probe hits the wall again -----------------------------------------------
case_begin "heal: post-bounce probe hits the wall again -> waits for a new rotation, passes on the next pass"
egress rotate >/dev/null            # pass 1's initial wait is already satisfied
queue probe wall+rotate ok          # the probe on pass 1 hits the wall; the app rotates at once
rt_set WAZI_HEAL_PASSES 3
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7
run_rt start_wazi_app.sh heal > "$T/heal2b.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check_grep "log: the wall on heal pass 1" "$T/heal2b.log" 'free-tier window exhausted on heal pass 1/3'
check_grep "log: waiting for the next rotation" "$T/heal2b.log" "waiting for the app's next egress rotation, then bouncing again"
check_grep "log: verified on pass 2" "$T/heal2b.log" 'heal verified \(pass 2/3\)'
check "events: heal_pass, probe_free_limit, a second rotation wait that is already satisfied, heal_pass, probe_passed, heal_verified" \
  ev subseq heal_pass probe_free_limit rotation_wait_start rotation_already_done heal_pass probe_passed heal_verified
check "events: two rotation waits, both satisfied without polling (rotated before each began)" ev count rotation_already_done 2
check "events: exactly two heal_pass" ev count heal_pass 2
case_end

# ---- case F4b: already-rotated skip ---------------------------------------------------------------
case_begin "F4b: exit already changed -> rotation wait skipped at once"
egress rotate >/dev/null            # the app rotated before the heal was called
queue probe ok
rt_set WAZI_HEAL_PASSES 3
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7   # the IP the call burned; the active one now differs
rt_set WAZI_ROTATION_WAIT_S 30           # a wait that did NOT skip would take this long
t0="$(now_ms)"
run_rt start_wazi_app.sh heal > "$T/heal3.log" 2>&1; rc=$?
elapsed_ms=$(( $(now_ms) - t0 ))
check_eq "heal exits 0" 0 "$rc"
check_grep "log: exact skip message" "$T/heal3.log" 'rotation already completed before the wait began \(exit 203\.0\.113\.7 -> 198\.51\.100\.[0-9]+\)\.'
check "events: rotation_wait_start then rotation_already_done, then the bounce" \
  ev subseq rotation_wait_start rotation_already_done app_stopped app_launched service_ready probe_passed heal_verified
check "events: no rotation_detected (nothing was waited for)" ev notype rotation_detected
check "events: rotation_already_done names the burned exit" ev has rotation_already_done "burned_ip=203.0.113.7"
check_lt "whole heal returned in under 3000 ms (a real wait would have been 30 s)" "$elapsed_ms" 3000
check_not_grep "log: neither the progress nor the timeout line of a real wait" "$T/heal3.log" 'no new egress rotation observed|still waiting'
case_end

# ---- case F4c: wait timeout is logged and emitted, bounce anyway ----------------------------------
case_begin "F4c: no rotation -> wait times out with a rotation_timeout event, then bounces anyway"
queue probe ok
rt_set WAZI_ROTATION_WAIT_S 4
rt_set WAZI_BURNED_EXIT_IP ""      # unknown burned exit: rely on the rotation count alone
run_rt start_wazi_app.sh heal > "$T/heal4.log" 2>&1; rc=$?
check_eq "heal still exits 0 when the post-bounce probe passes (unchanged behaviour)" 0 "$rc"
check_grep "log: timeout warning names the budget" "$T/heal4.log" 'no new egress rotation observed within 4s'
check_grep "log: bouncing anyway" "$T/heal4.log" 'no rotation observed; bouncing anyway'
check "events: rotation_wait_start, rotation_timeout, bounce, probe_passed, heal_verified" \
  ev subseq rotation_wait_start rotation_timeout app_stopped app_launched service_ready probe_passed heal_verified
check "events: rotation_timeout waited_s=4" ev has rotation_timeout "waited_s=4"
check "events: no rotation_detected" ev notype rotation_detected
case_end

# ---- case: start recovers a wall hit on pass 2 (the baseline's 150-call start) --------------------
case_begin "start: a wall hit on pass 1 is recovered on pass 2 (baseline: the 150-call run's start)"
fake_app_stop
rt_fresh; mode_pattern
: > "$T/app-launches.log"
queue probe wall+rotate ok
run_rt start_wazi_app.sh start > "$T/start2.log" 2>&1; rc=$?
check_eq "start exits 0" 0 "$rc"
check_grep "log: the wall on pass 1" "$T/start2.log" 'free-tier window exhausted \(pass 1\)'
check_grep "log: the rotation had already happened when the wait began" "$T/start2.log" 'rotation already completed before the wait began'
check_grep "log: passed on pass 2" "$T/start2.log" 'engine probe passed \(pass 2\)'
check "events: probe_free_limit, rotation_wait_start, rotation_already_done, bounce, probe_passed" \
  ev subseq probe_free_limit rotation_wait_start rotation_already_done app_stopped app_launched service_ready probe_passed
check "events: no start_failed" ev notype start_failed
check_eq "the app was launched twice (start, then one bounce)" 2 "$(wc -l < "$T/app-launches.log")"
case_end

# ---- case F3: the gateway refuses tunnels, then recovers ------------------------------------------
case_begin "F3: engine port answers but the gateway refuses tunnels (000) -> keep waiting until 200"
rt_fresh; mode_pattern
: > "$T/curl.log"
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 000
( sleep 3; ctl gateway_code 200 ) &
run_rt start_wazi_app.sh bounce > "$T/f3a.log" 2>&1; rc=$?
check_eq "bounce exits 0 once the gateway answers 200" 0 "$rc"
check_grep "log: names the refused tunnel probe with its code" "$T/f3a.log" 'egress gateway refused the tunnel probe \(http_code 000\)'
check_grep "log: service declared healthy with the gateway verified" "$T/f3a.log" 'background service is healthy after [0-9]+s; egress gateway verified \(http_code 200\)'
check "events: gateway_unhealthy before gateway_ready, then service_ready" \
  ev subseq app_launched gateway_unhealthy gateway_ready service_ready
check "events: gateway_unhealthy carries http_code 000" ev has gateway_unhealthy "http_code=000"
check "events: gateway_ready carries http_code 200" ev has gateway_ready "http_code=200"
check "events: no service_unhealthy" ev notype service_unhealthy
check_grep "curl log: the probe used the loopback proxy form and the default gateway port" "$T/curl.log" \
  '-x http://127\.0\.0\.1:13430 https://www\.cloudflare\.com/cdn-cgi/trace'
case_end

# ---- case F3: the gateway never recovers -> the wait fails inside its budget ------------------------
case_begin "F3: gateway stuck at 502 -> wait_for_service fails inside WAZI_SERVICE_WAIT_S"
rt_fresh; mode_pattern
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 502
rt_set WAZI_SERVICE_WAIT_S 4
t0="$(now_ms)"
run_rt start_wazi_app.sh bounce > "$T/f3b.log" 2>&1; rc=$?
elapsed_ms=$(( $(now_ms) - t0 ))
check_eq "bounce exits 1" 1 "$rc"
check_grep "log: 502 reported" "$T/f3b.log" 'http_code 502'
check_grep "log: the error says why (gateway refused tunnels while the engine answered)" "$T/f3b.log" \
  'did not become healthy within 4s: the egress gateway refused tunnels \(http_code 502\) while the engine port answered'
check "events: gateway_unhealthy then service_unhealthy" ev subseq gateway_unhealthy service_unhealthy
check "events: no gateway_ready" ev notype gateway_ready
check "events: no service_ready" ev notype service_ready
check_lt "returned within the 4 s budget plus one poll and the 2 s stop settle (ms)" "$elapsed_ms" 9000
case_end

# ---- case F3: routing off -> nothing to verify -------------------------------------------------------
case_begin "F3: egress routing off -> the gateway probe is not needed"
rt_fresh; mode_pattern
: > "$T/curl.log"
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 000              # would fail if it were probed
egress set routing false
run_rt start_wazi_app.sh bounce > "$T/f3c.log" 2>&1; rc=$?
check_eq "bounce exits 0" 0 "$rc"
check_grep "log: routing off, probe not needed" "$T/f3c.log" 'egress routing is off; gateway probe not needed'
check "events: gateway_skipped with reason routing_off" ev has gateway_skipped "reason=routing_off"
check "events: no gateway_unhealthy" ev notype gateway_unhealthy
check "events: no gateway_ready (nothing was verified)" ev notype gateway_ready
check_not_grep "curl log: no gateway probe was issued" "$T/curl.log" '-x http'
egress set routing true
case_end

# ---- case F2: a post-rotation transient is retried once and counted (smoke) ------------------------
case_begin "F2: ERR_PROXY_TUNNEL right after a heal is retried once and reported as post_rotation_retries"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f2"
rt_set WAZI_SMOKE_CALLS 3
rt_set FAKE_ROTATE_DELAY 2         # the watchdog rotates 2 s after the wall hit, i.e. during the heal's wait
queue call wall+rotate tunnel ok ok ok
queue probe ok
run_rt wazi_quota_smoke.sh > "$T/smoke-f2.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: calls_ok 2/3" "$T/smoke-f2/summary.txt" '^calls_ok: 2/3$'
check_grep "summary: one call healed" "$T/smoke-f2/summary.txt" '^calls_healed_after_rotation: 1$'
check_grep "summary: nothing failed" "$T/smoke-f2/summary.txt" '^calls_failed: 0$'
check_grep "summary: post_rotation_retries: 1" "$T/smoke-f2/summary.txt" '^post_rotation_retries: 1$'
check_grep "summary: VERDICT PASS" "$T/smoke-f2/summary.txt" '^VERDICT: PASS'
check_grep "run log: the transient was retried" "$T/smoke-f2.log" 'call   1/3: failed right after a rotation \(verdict=3\) — retrying the same call once in 5s'
check_grep "run log: call 1 healed" "$T/smoke-f2.log" 'call   1/3: healed \(fresh exit\)'
check_grep "evidence: the failed attempt is kept (call_1.try2.err holds the 502)" "$T/smoke-f2/call_1.try2.err" 'ERR_PROXY_TUNNEL.*502'
check_grep "evidence: call_1.try1.out holds the provider's wall code" "$T/smoke-f2/call_1.try1.out" 'provider\.free-limit'
check_grep "evidence: call_1.try1.err holds the wall message" "$T/smoke-f2/call_1.try1.err" 'Free usage limit reached'
check_grep "evidence: call_1.out holds the marker of the LAST attempt" "$T/smoke-f2/call_1.out" '^SMOKE-1$'
check "events: wall, heal, rotation detected, bounce, probe, heal_verified, post-rotation retry, call_ok" \
  ev subseq smoke_start call_free_limit heal_pass rotation_wait_start rotation_detected app_stopped app_launched \
  service_ready probe_passed heal_verified call_retry_post_rotation call_ok smoke_done
check "events: call_retry_post_rotation has verdict 3 and delay 5" ev has call_retry_post_rotation "verdict=3" "delay_s=5"
check "events: exactly one heal_pass (the transient did not trigger a second heal)" ev count heal_pass 1
check "events: call_ok says healed=true and post_rotation_retry=true" ev has call_ok "healed=True" "post_rotation_retry=True" "seq=1"
check "events: exactly three call_ok" ev count call_ok 3
check "events: no call_failed" ev notype call_failed
check "the independent evidence verifier also PASSes this run" python3 -I scripts/smoke_evidence.py "$T/smoke-f2"
check_eq "call 1 ran three times (wall, transient, ok); calls 2 and 3 once each" "wall+rotate tunnel ok ok ok" "$(calls_seen)"
case_end

# ---- case F2: a heal recorded by an earlier process opens the grace window --------------------------
case_begin "F2: a heal recorded by an EARLIER process (the start step) opens the grace window for call 1"
rt_fresh; mode_pattern
: > "$T/opencode.log"
env RIFT_EVENTS_FILE="$EVENTS" bash -c 'source .github/scripts/factory_common.sh; emit_event heal_verified "passes_used:=1"' </dev/null
rt_set WAZI_SMOKE_DIR "$T/smoke-f2b"
rt_set WAZI_SMOKE_CALLS 1
queue call tunnel ok
run_rt wazi_quota_smoke.sh > "$T/smoke-f2b.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: the call answered" "$T/smoke-f2b/summary.txt" '^calls_ok: 1/1$'
check_grep "summary: post_rotation_retries: 1" "$T/smoke-f2b/summary.txt" '^post_rotation_retries: 1$'
check "events: the retry, then success; no heal was run by this smoke" ev subseq call_retry_post_rotation call_ok smoke_done
check "events: no heal_pass (the grace came from the earlier event)" ev notype heal_pass
case_end

# ---- case: outside the grace window a non-quota failure is NOT retried -----------------------------
case_begin "F2: outside the grace window a non-quota failure is final (no retry), as before"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f2c"
rt_set WAZI_SMOKE_CALLS 1
queue call tunnel ok
run_rt wazi_quota_smoke.sh > "$T/smoke-f2c.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: the call failed" "$T/smoke-f2c/summary.txt" '^calls_failed: 1$'
check_grep "summary: no post-rotation retry" "$T/smoke-f2c/summary.txt" '^post_rotation_retries: 0$'
check "events: call_failed, no retry" ev subseq call_failed smoke_done
check "events: no call_retry_post_rotation" ev notype call_retry_post_rotation
check_eq "the call ran exactly once" "tunnel" "$(calls_seen)"
case_end

# ---- case F6: circuit breaker opens after 3 consecutive failures (smoke) ---------------------------
case_begin "F6: three calls fail in a row -> run stops early with the circuit-breaker verdict"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6"
rt_set WAZI_SMOKE_CALLS 6
queue call tunnel tunnel tunnel tunnel tunnel tunnel
run_rt wazi_quota_smoke.sh > "$T/smoke-f6.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: circuit_breaker open" "$T/smoke-f6/summary.txt" '^circuit_breaker: open$'
check_grep "summary: three failures" "$T/smoke-f6/summary.txt" '^calls_failed: 3$'
check_grep "summary: exact circuit-breaker verdict line" "$T/smoke-f6/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check_grep "run log: reason printed before the summary" "$T/smoke-f6.log" 'circuit breaker open: 3 call\(s\) failed in a row \(WAZI_MAX_CONSECUTIVE_FAILURES=3\); stopping the run early'
check_eq "only 3 of 6 calls were attempted" "tunnel tunnel tunnel" "$(calls_seen)"
check_eq "only 3 call output files exist (calls 4-6 were never run)" 3 "$(ls "$T/smoke-f6"/call_*.out 2>/dev/null | wc -l)"
check "events: three call_failed then circuit_breaker_open, then smoke_done" \
  ev subseq call_failed call_failed call_failed circuit_breaker_open smoke_done
check "events: circuit_breaker_open consecutive=3 limit=3 units_done=3 of 6" \
  ev has circuit_breaker_open "consecutive=3" "limit=3" "units_done=3" "units_planned=6"
check "events: no call_ok" ev notype call_ok
check "events: no heal was attempted (non-quota failures, no recent rotation)" ev notype heal_pass
case_end

# ---- case F6: the counter resets on a success -----------------------------------------------------
case_begin "F6: a success resets the counter (fail, fail, ok, fail, fail, fail -> stops at the 6th)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6b"
rt_set WAZI_SMOKE_CALLS 6
queue call tunnel tunnel ok tunnel tunnel tunnel
run_rt wazi_quota_smoke.sh > "$T/smoke-f6b.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: 1 ok" "$T/smoke-f6b/summary.txt" '^calls_ok: 1/6$'
check_grep "summary: 5 failed" "$T/smoke-f6b/summary.txt" '^calls_failed: 5$'
check_grep "summary: the breaker opened on the 6th call" "$T/smoke-f6b/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check "events: the breaker opened only after the third consecutive failure" \
  ev subseq call_failed call_failed call_ok call_failed call_failed call_failed circuit_breaker_open
check "events: exactly one circuit_breaker_open" ev count circuit_breaker_open 1
case_end

# ---- case F6: below the limit the run completes normally -----------------------------------------
case_begin "F6: fewer consecutive failures than the limit -> run completes, breaker closed"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6c"
rt_set WAZI_SMOKE_CALLS 2
queue call tunnel tunnel
run_rt wazi_quota_smoke.sh > "$T/smoke-f6c.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: breaker stays closed" "$T/smoke-f6c/summary.txt" '^circuit_breaker: closed$'
check_grep "summary: the ordinary FAIL verdict (not the breaker's)" "$T/smoke-f6c/summary.txt" '^VERDICT: FAIL — 2 call\(s\) failed even after app self-healing\.$'
check "events: no circuit_breaker_open" ev notype circuit_breaker_open
case_end

# ---- case 429: a bare 429 never heals; two in a row are the wall ---------------------------------
case_begin "429: a bare 429 does not trigger a heal; two consecutive bare 429s are treated as the wall"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-429"
rt_set WAZI_SMOKE_CALLS 2
queue call 429 ok 429 429+rotate ok
queue probe ok
run_rt wazi_quota_smoke.sh > "$T/smoke-429.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: call 1 answered without any heal" "$T/smoke-429/summary.txt" '^calls_ok: 1/2$'
check_grep "summary: call 2 counted as healed" "$T/smoke-429/summary.txt" '^calls_healed_after_rotation: 1$'
check_grep "summary: two bare-429 retries (one per call)" "$T/smoke-429/summary.txt" '^rate_limit_retries: 2$'
check_grep "summary: no post-rotation retry was needed" "$T/smoke-429/summary.txt" '^post_rotation_retries: 0$'
check_grep "run log: the lone 429 is retried without a heal" "$T/smoke-429.log" 'call   1/2: bare 429 — not treated as the free-tier wall yet; retrying the same call without a heal'
check_grep "run log: the second 429 in a row is the wall" "$T/smoke-429.log" 'call   2/2: second bare 429 in a row — treated as the free-tier wall'
check_eq "call 1 ran exactly twice (429, ok) before call 2's four runs" "429 ok 429 429+rotate ok" "$(calls_seen)"
first_ok="$(ev firstpos call_ok)"; first_heal="$(ev firstpos heal_pass)"
check "events: call 1 is call_rate_limit then call_ok, with no heal before the first call_ok" \
  python3 -I -c 'import sys; a,b=int(sys.argv[1]),int(sys.argv[2]); sys.exit(0 if b > a >= 0 else 1)' "$first_ok" "$first_heal"
check "events: exactly one heal_pass (for call 2 only)" ev count heal_pass 1
check "events: the wall hit was detected by the 429 streak, with the streak recorded" \
  ev has call_free_limit "detected_by=rate_limit_streak" "seq=2" "streak=2"
check "events: no wall message was ever seen" python3 -I -c '
import json,sys
sys.exit(1 if any(e["type"]=="call_free_limit" and e.get("detected_by")=="wall_message" for e in map(json.loads,open(sys.argv[1]))) else 0)' "$EVENTS"
check "events: the lone 429 was recorded with streak=1" ev has call_rate_limit "streak=1" "seq=1"
case_end

# ---- case: agent task runner — a heal and a post-rotation retry end in PASS --------------------
case_begin "agent task: a wall hit is healed and a transient right after it is retried (run_agent_task.sh, PASS)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 2
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-a"
rt_set WAZI_POST_ROTATION_GRACE_S 2     # turn 2 fails right after turn 1's heal
queue turn wall+rotate ok tunnel ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-a.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "summary: both turns ok" "$T/task-a/summary.txt" '^task_turns_ok: 2/2$'
check_grep "summary: one turn healed" "$T/task-a/summary.txt" '^turns_healed_after_rotation: 1$'
check_grep "summary: nothing failed" "$T/task-a/summary.txt" '^turns_failed: 0$'
check_grep "summary: post_rotation_retries: 1" "$T/task-a/summary.txt" '^post_rotation_retries: 1$'
check_grep "summary: breaker closed" "$T/task-a/summary.txt" '^circuit_breaker: closed$'
check_grep "summary: VERDICT PASS" "$T/task-a/summary.txt" '^VERDICT: PASS'
check_grep "summary: first heal at turn 1" "$T/task-a/summary.txt" '^first_heal_at: turn 1$'
check_grep "run log: turn 1 hit the wall" "$T/task-a.log" 'turn 1/2: free-tier window hit'
check_grep "run log: turn 2's transient was retried in place" "$T/task-a.log" 'turn 2/2: failed right after a rotation — retrying the same turn once in 5s'
check_eq "turns ran as planned (turn 1: wall, ok; turn 2: transient, ok)" "wall+rotate ok tunnel ok" "$(turns_seen)"
check "events: wall, heal, turn 1 ok, F2 retry, turn 2 ok" \
  ev subseq call_free_limit heal_verified call_ok call_retry_post_rotation call_ok agent_task_done
check "events: the F2 retry is attributed to turn 2" ev has call_retry_post_rotation "unit=turn" "seq=2" "verdict=3"
check "events: the wall hit was seen in the turn's own attempt output" ev has call_free_limit "unit=turn" "seq=1" "detected_by=wall_message"
check "events: no circuit breaker" ev notype circuit_breaker_open
check_grep "the run-level artifacts hold the turns' output" "$T/task-a/opencode-events.jsonl" 'turn done'
case_end

# ---- case: agent task runner — the circuit breaker ------------------------------------------------
case_begin "agent task: three failed turns in a row stop the run (run_agent_task.sh, circuit breaker)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
# Turn 1 fails outside any grace window (bounce, failed). Its bounce opens the
# grace window, so each later failing turn first gets the one post-rotation
# retry (5 s), then the bounce: turns 2 and 3 consume two `fail` each.
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 4
rt_set TASK_HEAL_RETRIES 0            # one attempt per turn
rt_set TASK_ARTIFACT_DIR "$T/task-b"
rt_set WAZI_BOUNCE_ROTATION_WAIT_S 0  # the non-quota bounce must not wait for a rotation
queue turn fail fail fail fail fail fail
queue probe ok
run_rt run_agent_task.sh > "$T/task-b.log" 2>&1; rc=$?
check_eq "runner exits 1" 1 "$rc"
check_grep "summary: no turn answered" "$T/task-b/summary.txt" '^task_turns_ok: 0/4$'
check_grep "summary: three turns failed" "$T/task-b/summary.txt" '^turns_failed: 3$'
check_grep "summary: the two post-rotation retries" "$T/task-b/summary.txt" '^post_rotation_retries: 2$'
check_grep "summary: breaker open" "$T/task-b/summary.txt" '^circuit_breaker: open$'
check_grep "summary: circuit-breaker verdict line" "$T/task-b/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check_grep "run log: the reason, before the summary" "$T/task-b.log" 'circuit breaker open: 3 turn\(s\) failed in a row \(WAZI_MAX_CONSECUTIVE_FAILURES=3\); stopping the run early'
check_eq "only turns 1-3 ran (turn 1 once, turns 2 and 3 twice); turn 4 was never started" "fail fail fail fail fail" "$(turns_seen)"
check "events: three call_failed then circuit_breaker_open, then agent_task_done" \
  ev subseq call_failed call_failed call_failed circuit_breaker_open agent_task_done
check "events: circuit_breaker_open names the unit, the count and the limit" \
  ev has circuit_breaker_open "unit=turn" "consecutive=3" "limit=3" "units_done=3" "units_planned=4"
check "events: a non-quota bounce-heal waited 0 s for a rotation (the capped wait)" ev has rotation_wait_start "wait_s=0"
check "events: exactly one circuit_breaker_open" ev count circuit_breaker_open 1
case_end

# ---- case: the pidfile mode of app detection ------------------------------------------------------
case_begin "RIFT_APP_PIDFILE: the app is found and stopped through its pidfile alone"
fake_app_stop
rt_fresh; mode_pidfile
: > "$T/app-launches.log"
queue probe ok
run_rt start_wazi_app.sh start > "$T/pf-start.log" 2>&1; rc=$?
check_eq "start exits 0" 0 "$rc"
check "the fake app wrote the pidfile and the pid is alive" bash -c 'kill -0 "$(head -n 1 "$1")"' _ "$T/app.pid"
run_rt start_wazi_app.sh status > "$T/pf-status.log" 2>&1
check_grep "status: app_process running (from the pidfile)" "$T/pf-status.log" '^app_process: running$'
check "events: the service was declared ready" ev count service_ready 1
queue probe fail ok
egress rotate >/dev/null
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7
run_rt start_wazi_app.sh heal > "$T/pf-heal.log" 2>&1; rc=$?
check_eq "heal (2 passes) exits 0" 0 "$rc"
check_grep "log: verified on pass 2" "$T/pf-heal.log" 'heal verified \(pass 2/3\)'
check "the pidfile now names a live process (the one from the last bounce)" bash -c 'kill -0 "$(head -n 1 "$1")"' _ "$T/app.pid"
check_eq "app launched 3 times in total (start + one bounce per pass)" 3 "$(wc -l < "$T/app-launches.log")"
check "events: three app_launched, three app_stopped (start's stop + two bounces)" ev count app_stopped 3
fake_app_stop
if [ -f "$T/app.pid" ]; then bad "a stale pidfile was left behind"; else ok "no stale pidfile remains"; fi
case_end

# ---- case: the event stream is well-formed and carries no secret ---------------------------------
case_begin "events: well-formed JSON lines, ISO-8601 UTC ms timestamps, every required type seen, no secret"
for f in "$T"/events-*.jsonl; do
  check "clean: $(basename "$f")" python3 -I "$T/check_events.py" "$f" clean "$SECRET"
done
check "every required event type was emitted by the real scripts in this run" python3 -I -c '
import glob, json, sys
seen = set()
for path in glob.glob(sys.argv[1] + "/events-*.jsonl"):
    seen.update(json.loads(line)["type"] for line in open(path) if line.strip())
need = {"app_launched", "app_stopped", "service_ready", "gateway_ready", "gateway_unhealthy",
        "probe_passed", "probe_free_limit", "probe_failed", "rotation_wait_start", "rotation_detected",
        "rotation_already_done", "rotation_timeout", "heal_pass", "heal_verified", "heal_failed",
        "call_ok", "call_free_limit", "call_failed", "call_retry_post_rotation", "circuit_breaker_open"}
missing = sorted(need - seen)
sys.exit("never emitted: %s" % missing if missing else 0)' "$T"
check "the emitter itself redacts credential-looking fields (last line of defence)" bash -c '
  set -uo pipefail; source .github/scripts/factory_common.sh >/dev/null 2>&1
  RIFT_EVENTS_FILE="$1" emit_event unit "proxyUrl=http://wazi:pw-secret@127.0.0.1:13430" "service_url=http://127.0.0.1:49374/" "pass:=2" "ip=203.0.113.7" </dev/null
  grep -q "\"proxyUrl\":\"\[redacted\]\"" "$1" && grep -q "\"service_url\":\"\[redacted\]\"" "$1" \
    && grep -q "\"pass\":2" "$1" && grep -q "\"ip\":\"203.0.113.7\"" "$1" \
    && ! grep -qi "pw-secret" "$1" && ! grep -q "127.0.0.1" "$1"' _ "$T/redact.jsonl"
check_grep "the redacted unit event still carries a valid ms timestamp" "$T/redact.jsonl" '"ts":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z","type":"unit"'
case_end

# --- summary -------------------------------------------------------------------------------------
echo
echo "quota-heal harness: $PASS case(s) passed, $FAIL failed, $CHECKS checks"
[ "$FAIL" -eq 0 ]

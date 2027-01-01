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

REPO_ROOT="${RIFT_HARNESS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"   # RIFT_HARNESS_ROOT: set by the single-case rerun below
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
  # What the fake engine served in this case, kept per case: later cases
  # reuse the same log file, and this is the first thing to look at when one fails.
  [ -f "$T/opencode.log" ] && cp -f "$T/opencode.log" "$T/opencode-$(printf '%02d' "$CASE_N").log"
  # The repository's strict verifier on everything this case wrote. A script
  # that writes an event its own verifier rejects fails here, at once.
  # (A case whose stream is intentionally incomplete sets RIFT_EVENTS_PARTIAL=1.)
  if [ -z "${RIFT_EVENTS_PARTIAL:-}" ] && [ -s "$EVENTS" ] && [ "$CASE_FAILED" -eq 0 ]; then
    verdict_out="$(python3 -I scripts/events_evidence.py "$EVENTS" 2>&1)"
    if [ $? -eq 0 ]; then CHECKS=$((CHECKS + 1)); else
      CHECKS=$((CHECKS + 1)); CASE_FAILED=1
      echo "    FAIL the strict verifier rejects this case's events:"
      printf '%s\n' "$verdict_out" | grep -v "^heal:" | sed 's/^/      /'
    fi
  fi
  RIFT_EVENTS_PARTIAL=""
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
  # Also the fake apps of ABORTED earlier harness runs. Every harness token
  # starts with "rift-", which the real app's command line never has — but a
  # LIVE harness run has such a token too, and several runs may overlap: only
  # the apps whose run directory is gone are swept (killing one of another
  # live run made that run's next heal find "no app" and fail).
  local pid name suffix
  for pid in $(pgrep -f -- "ai\\.wazicode rift-" 2>/dev/null); do
    name="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -n 1)"   # argv[0] only
    case "$name" in *rift_quota_test.*) ;; *) continue ;; esac
    suffix="$(printf '%s' "${name##*rift_quota_test.}" | tr -dc 'A-Za-z0-9' | cut -c1-6)"
    [ -n "$suffix" ] || continue
    [ -d "${TMPDIR:-/tmp}/rift-quota-test.$suffix" ] && continue
    [ -d "/tmp/rift-quota-test.$suffix" ] && continue
    kill "$pid" 2>/dev/null
  done
  [ -f "$T/app.pid" ] && kill "$(head -n 1 "$T/app.pid")" 2>/dev/null
  rm -f "${RIFT_ONLY_SH:-}"   # the script of a single-case rerun
  if [ "$FAIL" -gt 0 ] && [ "${RIFT_TEST_KEEP:-1}" = "1" ]; then
    echo "harness: kept the fake runtime for inspection: $T" >&2
  else
    rm -rf "$T"
  fi
}
trap cleanup EXIT

# --- one case only ----------------------------------------------------------------------
#   RIFT_CASE_ONLY="<words of one case title>" bash scripts/test_quota_heal.sh
# Runs exactly that case: same preamble, same fake runtime, same cleanup and
# same summary as the full run, so the exit code means the same thing. The
# words must match one case title. A full run takes minutes; this takes seconds.
#   RIFT_CASE_WARMUP=1   first start the fake app the way the first case does
#                        (for the heal cases that in a full run find it running)
if [ -n "${RIFT_CASE_ONLY:-}" ] && [ -z "${RIFT_HARNESS_ROOT:-}" ]; then   # (never inside a rerun)
  ONLY_SH="$(mktemp "${TMPDIR:-/tmp}/rift-quota-only.XXXXXX")" || exit 2
  python3 -I - "$0" "$RIFT_CASE_ONLY" > "$ONLY_SH" <<'PY' || { rm -f "$ONLY_SH"; exit 2; }
import sys
src = open(sys.argv[1], encoding="utf-8").read().split("\n")
needle = sys.argv[2].lower()
starts = [i for i, line in enumerate(src) if line.startswith("case_begin ")]
ends = [i for i, line in enumerate(src) if line == "case_end"]
def block_start(i):   # a case begins at its first comment line
    while i > 0 and (src[i - 1].strip() == "" or src[i - 1].startswith("#")):
        i -= 1
    return i
chosen = [i for i in starts if needle in src[i].lower()]
if len(chosen) != 1:
    sys.stderr.write("RIFT_CASE_ONLY=%r matches %d cases; it must match exactly one. The cases are:\n" % (needle, len(chosen)))
    for i in starts:
        sys.stderr.write("  " + src[i][len("case_begin \""):-1] + "\n")
    sys.exit(1)
s = block_start(chosen[0])
e = min(i for i in ends if i > s)
out = src[:block_start(starts[0])] + ["# --- (one case, chosen by RIFT_CASE_ONLY)"] + src[s:e + 1] + src[ends[-1] + 1:]
sys.stdout.write("\n".join(out))
PY
  if [ "${RIFT_CASE_WARMUP:-0}" = "1" ]; then
    # Prepend the harness's first case (it starts the fake app through the
    # real start path). It is taken from the original script, not the extract.
    python3 -I - "$0" "$ONLY_SH" <<'PY'
import sys
src = open(sys.argv[1], encoding="utf-8").read().split("\n")
starts = [i for i, line in enumerate(src) if line.startswith("case_begin ")]
ends = [i for i, line in enumerate(src) if line == "case_end"]
s = starts[0]
while s > 0 and (src[s - 1].strip() == "" or src[s - 1].startswith("#")):
    s -= 1
e = min(i for i in ends if i > s)
out = open(sys.argv[2], encoding="utf-8").read().split("\n")
marker = "# --- (one case, chosen by RIFT_CASE_ONLY)"
m = out.index(marker)
open(sys.argv[2], "w", encoding="utf-8").write("\n".join(out[:m] + ["# --- (warm-up: the harness's first case, which starts the fake app)"] + src[s:e + 1] + out[m:]))
PY
  fi
  rmdir "$T" 2>/dev/null
  RIFT_HARNESS_ROOT="$REPO_ROOT" RIFT_ONLY_SH="$ONLY_SH" exec bash "$ONLY_SH"
fi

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
rift_fake_heal_verified() {   # "+heal" on a behaviour: another runner's heal verifies while this request fails
  # A complete heal by another process, as the strict verifier would want to read it.
  [ -n "${RIFT_EVENTS_FILE:-}" ] || return 0
  local now; now="$(date +%s%3N)"
  {
    printf '{"ts":%s,"event":"heal.begin","rotations":11,"transport":"WARP built-in (MASQUE)","exit_ip":"198.51.100.89","pid":434343}\n' "$((now - 3000))"
    printf '{"ts":%s,"event":"bounce.begin"}\n' "$((now - 2900))"
    printf '{"ts":%s,"event":"probe","phase":"heal","pass":1,"verdict":"ok","rc":0,"seconds":1.0,"out_bytes":5}\n' "$((now - 1000))"
    printf '{"ts":%s,"event":"heal.verified","probes":1,"seconds":3.0,"rotations":11,"transport":"WARP built-in (MASQUE)","exit_ip":"198.51.100.90","pid":434343}\n' "$now"
  } >> "$RIFT_EVENTS_FILE"
}
rift_fake_heal_failed_wall() {   # "+healfailed" on a behaviour: another runner's heal FAILED on the wall just now
  # A complete heal by another process that ended on the wall, as the strict
  # verifier wants to read it.
  [ -n "${RIFT_EVENTS_FILE:-}" ] || return 0
  local now; now="$(date +%s%3N)"
  {
    printf '{"ts":%s,"event":"heal.begin","rotations":11,"transport":"WARP built-in (MASQUE)","exit_ip":"198.51.100.89","pid":434343}\n' "$((now - 4000))"
    printf '{"ts":%s,"event":"heal.pass","pass":1,"passes":3,"rotations":11,"exit_ip":"198.51.100.89","pid":434343}\n' "$((now - 3900))"
    printf '{"ts":%s,"event":"bounce.begin"}\n' "$((now - 3800))"
    printf '{"ts":%s,"event":"probe","phase":"heal","pass":1,"verdict":"wall","rc":1,"seconds":1.0,"out_bytes":90}\n' "$((now - 2000))"
    printf '{"ts":%s,"event":"heal.failed","probes":1,"verdict":"wall","passes":3,"seconds":3.0,"rotations":11,"transport":"WARP built-in (MASQUE)","exit_ip":"198.51.100.90","pid":434343}\n' "$now"
  } >> "$RIFT_EVENTS_FILE"
}
rift_fake_rotate() {   # the app's watchdog: a new exit becomes active (optionally a little later)
  local ips ip
  ips="$(rift_fake_ctl_get rotate_ips "")"      # a fixed pool to cycle through, when a case sets one
  if [ -n "$ips" ]; then
    ip="$(printf '%s\n' $ips | sed -n "$(( ( $(rift_fake_ctl_get rotate_n 0) % $(printf '%s\n' $ips | wc -l) ) + 1 ))p")"
    printf 'rotate_n=%s\n' "$(( $(rift_fake_ctl_get rotate_n 0) + 1 ))" >> "$FAKE_DIR/ctl"
  fi
  if [ "${FAKE_ROTATE_DELAY:-0}" = "0" ]; then
    python3 -I "$FAKE_DIR/bin/egressctl" "$EGRESS_JSON" rotate $ip >/dev/null 2>&1 || true
  else
    ( sleep "$FAKE_ROTATE_DELAY"; python3 -I "$FAKE_DIR/bin/egressctl" "$EGRESS_JSON" rotate $ip ) >/dev/null 2>&1 &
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
  code="$(rift_fake_ctl_get gateway_code 200)"
  # A probe of the engine's own host (anything but the default trace URL)
  # answers ctl engine_code, which stands at the gateway's code until a case
  # sets it (live, run 4: the trace answered 200 while opencode.ai was refused).
  case " $* " in *" https://www.cloudflare.com/cdn-cgi/trace ") ;; *) code="$(rift_fake_ctl_get engine_code "$code")" ;; esac
  printf '%s' "$code"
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
#   429       a bare 429 (a momentary rate limit), exit 1
#   quota429  a 429 with quota wording and no wall phrase (rift_patterns.sh
#             RIFT_RE_QUOTA_429), exit 1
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
      *SMOKE-*) queue="call${FAKE_QUEUE_SUFFIX:-}" ;;   # a case may give one runner its own queue
      *) queue=turn ;;
    esac
    raw="$(rift_fake_pop "$queue")"
    case "$queue" in call-*) queue=call ;; esac   # a per-runner queue answers like the shared one
    behaviour="${raw%%+*}"
    printf '%s run queue=%s behaviour=%s\n' "$(date +%s%3N)" "$queue" "$raw" >> "$FAKE_DIR/opencode.log"
    case "$raw" in *+rotate*) rift_fake_rotate ;; esac
    case "$raw" in *+heal*) rift_fake_heal_verified ;; esac
    case "$raw" in *+healfailed*) rift_fake_heal_failed_wall ;; esac
    case "$behaviour" in
      slow)
        sleep "${FAKE_SLOW_S:-3}"
        case "$queue" in
          turn) echo "{\"type\":\"text\",\"text\":\"turn done\"}" ;;
          *) echo "FC_OK" ;;
        esac
        exit 0 ;;
      ok)
        case "$queue" in
          probe) echo "FC_OK" ;;
          call) echo "SMOKE-${prompt#*SMOKE-}" | sed -E 's/^(SMOKE-[0-9]+).*/\1/' ;;
          turn) echo "{\"type\":\"text\",\"text\":\"turn done\"}" ;;
        esac
        exit 0 ;;
      wall)
        echo "{\"type\":\"error\",\"error\":\"provider.free-limit: FreeUsageLimitError\"}"
        # ctl retry_after_ms=<ms>: the provider also says when the window resets
        # (the real engine's error event carries error.retryAfterMs).
        after="$(rift_fake_ctl_get retry_after_ms "")"
        [ -n "$after" ] && echo "{\"type\":\"error\",\"error\":{\"type\":\"provider.free-limit\",\"status\":429,\"retryAfterMs\":$after}}"
        echo "Free usage limit reached" >&2
        exit 1 ;;
      tunnel) echo "ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway" >&2; exit 1 ;;
      429) echo "{\"type\":\"error\",\"error\":\"429 Too Many Requests\"}"; exit 1 ;;
      quota429) echo "{\"type\":\"error\",\"error\":\"429 Too Many Requests: quota exceeded for this request\"}"; exit 1 ;;
      fail) exit 1 ;;
      silent) exit 0 ;;   # exit 0 and not one word of answer
      toolmoderation)   # a tool's output names a content-filter word; then the wall
        echo '{"type":"tool_use","name":"read","input":{"path":"src/moderation/policy.md"}}'
        echo '{"type":"text","text":"moderation policy: see the table below"}'
        echo '{"type":"error","error":"provider.free-limit: FreeUsageLimitError"}'
        exit 1 ;;
      walltrail)        # the wall, then one more error event ("Failed to drain Session")
        echo '{"type":"error","error":"provider.free-limit: FreeUsageLimitError"}'
        echo '{"type":"error","error":{"type":"unknown","message":"Failed to drain Session"}}'
        echo "Free usage limit reached" >&2
        exit 1 ;;
      tooltunnel)       # a tool's output names a content-filter word; then a transport error
        echo '{"type":"tool_use","name":"read","input":{"path":"src/moderation/policy.md"}}'
        echo '{"type":"error","error":{"type":"unknown","message":"Transport: ECONNRESET: The socket connection was closed unexpectedly."}}'
        exit 1 ;;
      tools)            # work done through tools, exit 0, no final text
        echo '{"type":"tool_use","name":"edit","input":{"path":"main.py"}}'
        exit 0 ;;
      *) echo "fake opencode: unknown behaviour '$behaviour'" >&2; exit 2 ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$T/bin/opencode" "$T/bin/curl" "$T/bin/Xvfb" "$T/bin/ai.wazicode"

cat > "$T/check_events.py" <<'EOF'
"""Assertions on an events file (docs/events.md). Usage: check_events.py <file> <verb> ..."""
import json
import re
import sys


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
            if not isinstance(event, dict) or "event" not in event or not isinstance(event.get("ts"), int):
                sys.exit("line %d lacks an integer ts and an event name: %r" % (number, line[:120]))
            events.append(event)
    return events


def want(argv):
    return dict(p.split("=", 1) for p in argv)


def main():
    path, verb = sys.argv[1], sys.argv[2]
    events = load(path)
    names = [e["event"] for e in events]
    if verb == "subseq":  # the given events occur, in this order (not necessarily adjacent)
        rest = iter(names)
        sys.exit(0 if all(t in rest for t in sys.argv[3:]) else 1)
    if verb == "count":   # count <event> <n> (says what it saw when that is not n)
        got = names.count(sys.argv[3])
        if got == int(sys.argv[4]):
            sys.exit(0)
        print("count of %s: got %d, expected %s" % (sys.argv[3], got, sys.argv[4]))
        sys.exit(1)
    if verb == "countwhere":   # countwhere <event> <key=value>... <n> : events of <event> carrying all the fields
        fields = want(sys.argv[4:-1])
        n = sum(1 for e in events if e["event"] == sys.argv[3] and all(str(e.get(k)).lower() == v.lower() for k, v in fields.items()))
        sys.exit(0 if n == int(sys.argv[-1]) else 1)
    if verb == "notype":
        sys.exit(0 if sys.argv[3] not in names else 1)
    if verb == "firstposv":   # prints the index of the first <event> carrying the fields (-1 when absent)
        fields = want(sys.argv[4:])
        for i, e in enumerate(events):
            if e["event"] == sys.argv[3] and all(str(e.get(k)) == v for k, v in fields.items()):
                print(i)
                return
        print(-1)
        return
    if verb == "field":   # field <event> <key> : the value from the FIRST event of <event>
        for e in events:
            if e["event"] == sys.argv[3]:
                print(e.get(sys.argv[4]))
                return
        print("")
        return
    if verb == "has":     # has <event> <key=value>... : some event of <event> carries all the fields
        fields = want(sys.argv[4:])
        sys.exit(0 if any(e["event"] == sys.argv[3] and all(str(e.get(k)).lower() == v.lower() for k, v in fields.items()) for e in events) else 1)
    if verb == "min":    # min <event> <key> <n> : some event of <event> carries <key> >= n
        want_n = int(sys.argv[5])
        sys.exit(0 if any(e["event"] == sys.argv[3] and isinstance(e.get(sys.argv[4]), (int, float)) and e[sys.argv[4]] >= want_n for e in events) else 1)
    if verb == "dump":   # every event, one per line (for a failing case's output)
        for i, e in enumerate(events):
            print("%3d %-26s %s" % (i, e["event"], json.dumps({k: v for k, v in e.items() if k not in ("ts", "event")}, ensure_ascii=False)))
        return
    if verb == "clean":   # clean <secret> : valid shape, and no credential of any kind reached the file
        text = open(path, encoding="utf-8").read()
        forbidden = ["password", "passwd", sys.argv[3], r"\[redacted\]", r"://[^/\s@\"]+:[^/\s@\"]+@"]
        hits = [p for p in forbidden if re.search(p, text, re.I)]
        sys.exit("forbidden content: %s" % hits if hits else 0)
    if verb == "types":
        print(" ".join(names))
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
    "WAZI_QUOTA_PAUSE_MAX_S=0"      # waiting for a window reset is off unless a case asks for it
    "RIFT_MAX_ACTIVE_TURNS=0"       # no limit on concurrent turns unless a case sets one
    "RIFT_TURN_SLOTS_DIR=$T/slots"  # never the machine-wide slot directory
    "FAKE_APP_ARGV0=$APP_ARGV0"
  )
  rt_set RIFT_HEAL_LOCK "$T/rift-heal.lock"      # never the machine-wide default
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
check "events: app.stop, app.launch, gateway.skipped, service.ready, probe in order" \
  ev subseq app.stop app.launch gateway.skipped service.ready probe
check "events: exactly one app.launch" ev count app.launch 1
check "events: the probe is recorded with its phase, pass and verdict" ev has probe "phase=start" "verdict=ok" "pass=1"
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
check_grep "log: pass 1 probe failed with the F1 signature (exit 1, nothing after 'last lines:')" "$T/heal1.log" 'probe did not answer FC_OK \(phase heal, pass 1, exit 1, other\); last lines:'
check_grep "log: pass 2 announced" "$T/heal1.log" 'heal pass 2/3'
check_grep "log: heal verified on pass 2" "$T/heal1.log" 'heal verified \(pass 2/3\)'
check "events: heal.pass, rotation.wait.begin, rotation.observed, bounce, probe, heal.pass, bounce, probe, heal.verified" \
  ev subseq heal.pass rotation.wait.begin rotation.observed app.stop app.launch service.ready probe \
  heal.pass app.stop app.launch service.ready probe heal.verified
check "events: exactly two heal.pass" ev count heal.pass 2
check "events: exactly one probe" ev countwhere probe verdict=other 1
check "events: no heal.failed" ev notype heal.failed
check "events: heal.verified says two probes were needed" ev has heal.verified "probes=2"
waited="$(ev field rotation.observed waited_s)"
check_lt "F4a: the rotation was detected by 1 s polling, not the old 5 s poll (waited_s)" "$waited" 4
check_grep "log: rotation completed line names count and active exit" "$T/heal1.log" \
  'rotation completed after [0-9]+s \(count 2 -> 3; active WARP built-in \(WireGuard\) 198\.51\.100\.[0-9]+\)\.'
check_eq "the probe ran exactly twice (fail, then ok)" "fail ok" "$(grep 'queue=probe' "$T/opencode.log" | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//')"
check "the events verifier (scripts/events_evidence.py) accepts this heal's events" python3 -I scripts/events_evidence.py "$EVENTS"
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
check "events: two heal.pass then heal.failed" ev subseq heal.pass heal.pass heal.failed
check "events: exactly two probe (one per pass)" ev countwhere probe verdict=other 2
check "events: no heal.verified" ev notype heal.verified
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
check "events: heal.pass, probe, a second rotation wait that is already satisfied, heal.pass, probe, heal.verified" \
  ev subseq heal.pass probe rotation.wait.begin rotation.already_done heal.pass probe heal.verified
check "events: two rotation waits, both satisfied without polling (rotated before each began)" ev count rotation.already_done 2
check "events: exactly two heal.pass" ev count heal.pass 2
case_end

# ---- case: the rotation happens DURING pass 1, and that exit is burned too -------------------
case_begin "heal: the rotation lands during pass 1 and its exit is burned too -> pass 2 waits for a NEW rotation"
rt_fresh; mode_pattern
# A running engine to heal. (Started through the real start path, with its own
# event file so that this case's stream holds only the heal.)
queue probe ok
rt_set RIFT_EVENTS_FILE "$T/events-warmup.jsonl"
run_rt start_wazi_app.sh start > "$T/warmup.log" 2>&1
rt_set RIFT_EVENTS_FILE "$EVENTS"; : > "$EVENTS"; : > "$T/opencode.log"
ctl gateway_code 200
# The exit is burned when the heal is asked for, so pass 1 waits. The app then
# rotates ONCE DURING that wait; the bounce lands on the new exit; the probe on
# it hits the wall too. The next rotation only comes 2 s after that probe.
# Pass 2 must wait for it: the exit the failed probe used is the burned one.
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
(
  while ! grep -q 'queue=probe behaviour=wall' "$T/opencode.log" 2>/dev/null; do sleep 0.2; done
  sleep 2; egress rotate 198.51.100.62 >/dev/null
) &
ROTATER=$!
( sleep 1; egress rotate 198.51.100.61 >/dev/null ) &
queue probe wall ok
rt_set WAZI_HEAL_PASSES 3
run_rt start_wazi_app.sh heal > "$T/heal-stale.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check_grep "log: the wall on heal pass 1" "$T/heal-stale.log" 'free-tier window exhausted on heal pass 1/3'
check_grep "log: verified on pass 2" "$T/heal-stale.log" 'heal verified \(pass 2/3\)'
check "events: the pass-1 wait observed its rotation, then bounced and probed the wall" \
  ev subseq heal.pass rotation.wait.begin rotation.observed bounce.begin probe
check "events: that first probe reported the wall" ev countwhere probe verdict=wall 1
check "events: after the wall probe: a rotation WAIT, an observed rotation, the bounce, the passing probe" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
wall_at = max(i for i, e in enumerate(ev) if e["event"] == "probe" and e.get("verdict") == "wall")
after = [e["event"] for e in ev[wall_at + 1:]]
need = ["rotation.wait.begin", "rotation.observed", "bounce.begin", "probe", "heal.verified"]
pos = [after.index(n) if n in after else -1 for n in need]
sys.exit(0 if all(p >= 0 for p in pos) and pos == sorted(pos) else 1)' "$EVENTS"
check "events: no rotation.already_done after the wall probe (that rotation was the one just tried)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
wall_at = max(i for i, e in enumerate(ev) if e["event"] == "probe" and e.get("verdict") == "wall")
sys.exit(1 if any(e["event"] == "rotation.already_done" for e in ev[wall_at + 1:]) else 0)' "$EVENTS"
check "events: the wait after the wall names the exit the failed probe used (198.51.100.61), not the pass's first exit" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
wall_at = max(i for i, e in enumerate(ev) if e["event"] == "probe" and e.get("verdict") == "wall")
waits = [e for e in ev[wall_at + 1:] if e["event"] == "rotation.wait.begin"]
sys.exit(0 if waits and waits[0].get("burned_ip") == "198.51.100.61" else 1)' "$EVENTS"
check "events: the observed rotation after the wall is the later one (exit 198.51.100.62)" \
  ev has rotation.observed "exit_ip=198.51.100.62"
check "events: two bounces and two probes in total (one per pass)" \
  python3 -I -c '
import json, sys
from collections import Counter
c = Counter(json.loads(l)["event"] for l in open(sys.argv[1]) if l.strip())
sys.exit(0 if (c["bounce.begin"], c["probe"]) == (2, 2) else 1)' "$EVENTS"
check_eq "probes in order" "wall ok" "$(grep 'queue=probe' "$T/opencode.log" | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//')"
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
check "events: rotation.wait.begin then rotation.already_done, then the bounce" \
  ev subseq rotation.wait.begin rotation.already_done app.stop app.launch service.ready probe heal.verified
check "events: no rotation.observed (nothing was waited for)" ev notype rotation.observed
check "events: rotation.already_done names the burned exit" ev has rotation.already_done "burned_ip=203.0.113.7"
check_lt "whole heal returned in well under the 30 s wait it skipped" "$elapsed_ms" 15000   # the bounce and the probe alone take 3-4 s on a loaded runner
check_not_grep "log: neither the progress nor the timeout line of a real wait" "$T/heal3.log" 'no new egress rotation observed|still waiting'
case_end

# ---- case F4c: wait timeout is logged and emitted, bounce anyway ----------------------------------
case_begin "F4c: no rotation -> wait times out with a rotation.timeout event, then bounces anyway"
queue probe ok
rt_set WAZI_ROTATION_WAIT_S 4
rt_set WAZI_BURNED_EXIT_IP ""      # unknown burned exit: rely on the rotation count alone
run_rt start_wazi_app.sh heal > "$T/heal4.log" 2>&1; rc=$?
check_eq "heal still exits 0 when the post-bounce probe passes (unchanged behaviour)" 0 "$rc"
check_grep "log: timeout warning names the budget" "$T/heal4.log" 'no new egress rotation observed within 4s'
check_grep "log: bouncing anyway" "$T/heal4.log" 'no rotation observed; bouncing anyway'
check "events: rotation.wait.begin, rotation.timeout, bounce, probe, heal.verified" \
  ev subseq rotation.wait.begin rotation.timeout app.stop app.launch service.ready probe heal.verified
check "events: rotation.timeout waited_s=4" ev has rotation.timeout "waited_s=4"
check "events: no rotation.observed" ev notype rotation.observed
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
check "events: probe, rotation.wait.begin, rotation.already_done, bounce, probe" \
  ev subseq probe rotation.wait.begin rotation.already_done app.stop app.launch service.ready probe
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
check "events: gateway.unhealthy before gateway.ready, then service.ready" \
  ev subseq app.launch gateway.unhealthy gateway.ready service.ready
check "events: gateway.unhealthy carries http_code 000" ev has gateway.unhealthy "http_code=000"
check "events: gateway.ready carries http_code 200" ev has gateway.ready "http_code=200"
check "events: no service.unhealthy" ev notype service.unhealthy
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
check "events: gateway.unhealthy then service.unhealthy" ev subseq gateway.unhealthy service.unhealthy
check "events: no gateway.ready" ev notype gateway.ready
check "events: no service.ready" ev notype service.ready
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
check "events: gateway.skipped with reason routing_off" ev has gateway.skipped "reason=routing_off"
check "events: no gateway.unhealthy" ev notype gateway.unhealthy
check "events: no gateway.ready (nothing was verified)" ev notype gateway.ready
check_not_grep "curl log: no gateway probe was issued" "$T/curl.log" '-x http'
egress set routing true
case_end

# ---- case F2: a non-quota failure is retried once and counted (smoke) -------------------------------
case_begin "F2: ERR_PROXY_TUNNEL right after a heal is retried once and reported as transient_retries"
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
check_grep "summary: transient_retries: 1" "$T/smoke-f2/summary.txt" '^transient_retries: 1$'
check_grep "summary: VERDICT PASS" "$T/smoke-f2/summary.txt" '^VERDICT: PASS'
check_grep "run log: the transient was retried" "$T/smoke-f2.log" 'call   1/3: no answer for a non-quota reason \(verdict=3\); retrying the same call once in 5s'
check_grep "run log: call 1 healed" "$T/smoke-f2.log" 'call   1/3: healed \(fresh exit\)'
check_grep "evidence: the failed attempt is kept (call_1.try2.err holds the 502)" "$T/smoke-f2/call_1.try2.err" 'ERR_PROXY_TUNNEL.*502'
check_grep "evidence: call_1.try1.out holds the provider's wall code" "$T/smoke-f2/call_1.try1.out" 'provider\.free-limit'
check_grep "evidence: call_1.try1.err holds the wall message" "$T/smoke-f2/call_1.try1.err" 'Free usage limit reached'
check_grep "evidence: call_1.out holds the marker of the LAST attempt" "$T/smoke-f2/call_1.out" '^SMOKE-1$'
check "events: wall, heal, rotation detected, bounce, probe, heal.verified, transient retry, call" \
  ev subseq run.begin wall.hit heal.pass rotation.wait.begin rotation.observed app.stop app.launch \
  service.ready probe heal.verified call.retry call run.summary
check "events: call.retry names the call and the settle" ev has call.retry "seq=1" "reason=other" "settle_s=5"
check "events: exactly one heal.pass (the transient did not trigger a second heal)" ev count heal.pass 1
check "events: exactly three call" ev countwhere call verdict=ok 3
check "events: no call.failed" ev notype call.failed
check "the independent evidence verifier also PASSes this run" python3 -I scripts/smoke_evidence.py "$T/smoke-f2"
check "the events verifier accepts this smoke's events" python3 -I scripts/events_evidence.py "$EVENTS"
check_eq "call 1 ran three times (wall, transient, ok); calls 2 and 3 once each" "wall+rotate tunnel ok ok ok" "$(calls_seen)"
case_end

# ---- case F2 b: the very first call gets the same single retry (no heal before it) ------------------
case_begin "F2: a non-quota failure on the first call, with no heal before it, is retried once"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f2b"
rt_set WAZI_SMOKE_CALLS 1
queue call tunnel ok
run_rt wazi_quota_smoke.sh > "$T/smoke-f2b.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: the call answered" "$T/smoke-f2b/summary.txt" '^calls_ok: 1/1$'
check_grep "summary: transient_retries: 1" "$T/smoke-f2b/summary.txt" '^transient_retries: 1$'
check "events: the retry, then success; no heal was run" ev subseq call.retry call run.summary
check "events: no heal.pass (a transient never heals)" ev notype heal.pass
check_eq "the call ran twice (tunnel, ok)" "tunnel ok" "$(calls_seen)"
case_end

# ---- case F2 c: the retry is single; a repeat is final ------------------------------------------
case_begin "F2: a non-quota failure that repeats after its one retry is final"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f2c"
rt_set WAZI_SMOKE_CALLS 1
rt_set WAZI_MAX_CONSECUTIVE_FAILURES 0
queue call tunnel tunnel ok
run_rt wazi_quota_smoke.sh > "$T/smoke-f2c.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: the call failed" "$T/smoke-f2c/summary.txt" '^calls_failed: 1$'
check_grep "summary: exactly one retry was spent on it" "$T/smoke-f2c/summary.txt" '^transient_retries: 1$'
check "events: the retry, then the failure" ev subseq call.retry call.failed run.summary
check_eq "the call ran exactly twice (its retry included)" "tunnel tunnel" "$(calls_seen)"
case_end

# ---- case 429 a: a bare 429 is an ordinary failure -------------------------------------------------
case_begin "429: a bare 429 is an ordinary failure: retried once, never healed"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-429"
rt_set WAZI_SMOKE_CALLS 2
rt_set WAZI_MAX_CONSECUTIVE_FAILURES 0
queue call 429 ok 429 429
queue probe ok
run_rt wazi_quota_smoke.sh > "$T/smoke-429.log" 2>&1; rc=$?
check_eq "smoke exits 1 (call 2 failed; nothing was healed)" 1 "$rc"
check_grep "summary: call 1 answered after its retry" "$T/smoke-429/summary.txt" '^calls_ok: 1/2$'
check_grep "summary: nothing was healed" "$T/smoke-429/summary.txt" '^calls_healed_after_rotation: 0$'
check_grep "summary: call 2 failed after its retry" "$T/smoke-429/summary.txt" '^calls_failed: 1$'
check_grep "summary: one retry per call" "$T/smoke-429/summary.txt" '^transient_retries: 2$'
check_grep "run log: the lone 429 is retried without a heal" "$T/smoke-429.log" 'call   1/2: no answer for a non-quota reason \(verdict=3\); retrying the same call once in 5s'
check_eq "each call ran twice (429, then ok or 429)" "429 ok 429 429" "$(calls_seen)"
check "events: no wall was declared" ev notype wall.hit
check "events: no heal was started" ev notype heal.begin
check "events: two retries, then one failure" ev subseq call.retry call.retry call.failed run.summary
check "events: the probe queue was never touched (no heal, no probe)" bash -c '[ "$(grep -c queue=probe "$1")" = 0 ]' _ "$T/opencode.log"
case_end

# ---- case 429 b: a 429 with quota wording is the wall ---------------------------------------------
case_begin "429 with quota wording: treated as the free-tier wall and healed"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-429q"
rt_set WAZI_SMOKE_CALLS 2
queue call quota429+rotate ok ok
queue probe ok
run_rt wazi_quota_smoke.sh > "$T/smoke-429q.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: call 1 healed, call 2 direct" "$T/smoke-429q/summary.txt" '^calls_ok: 1/2$'
check_grep "summary: one heal" "$T/smoke-429q/summary.txt" '^calls_healed_after_rotation: 1$'
check_grep "run log: the wall was declared on call 1" "$T/smoke-429q.log" 'call   1/2: free-tier window hit'
check "events: wall.hit for call 1, then a verified heal, then call 1 answered" \
  ev subseq wall.hit heal.begin heal.verified call run.summary
check "events: no transient retry (the wall is healed, not retried)" ev notype call.retry
case_end

# ---- case: the smoke heals a call again when the fresh exit is burned too ------------------------
case_begin "smoke: a call that hits the wall again after its heal is healed again while each heal brings a new exit"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-again"
rt_set WAZI_SMOKE_CALLS 3
queue call wall+rotate wall+rotate ok ok ok
queue probe ok ok
run_rt wazi_quota_smoke.sh > "$T/smoke-again.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: two calls direct, one healed" "$T/smoke-again/summary.txt" '^calls_ok: 2/3$'
check_grep "summary: one call healed (twice)" "$T/smoke-again/summary.txt" '^calls_healed_after_rotation: 1$'
check_grep "summary: VERDICT PASS" "$T/smoke-again/summary.txt" '^VERDICT: PASS'
check_grep "run log: the second heal is not a failure" "$T/smoke-again.log" 'call   1/3: healed \(fresh exit\)'
check_not_grep "run log: no 'hit the wall again after its heal'" "$T/smoke-again.log" 'hit the wall again after its heal'
check_eq "calls ran as planned (wall, wall, ok, ok, ok)" "wall+rotate wall+rotate ok ok ok" "$(calls_seen)"
check "events: wall, heal, wall again, heal onto a fresh exit (announced), call ok" \
  ev subseq wall.hit heal.verified wall.hit heal.verified call.fresh_exit call run.summary
check "events: no call.failed" ev notype call.failed
case_end

# ---- case: the smoke's transient retry waits for a heal in progress -----------------------------
case_begin "smoke: a transient retry waits for another runner's heal to finish instead of racing its bounce"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-idle"
rt_set WAZI_SMOKE_CALLS 3
( exec 9>"$T/rift-heal.lock"; flock 9; sleep 6 ) &      # another runner's heal, in progress for 6 s
queue call tunnel ok ok ok
run_rt wazi_quota_smoke.sh > "$T/smoke-idle.log" 2>&1; rc=$?
check_eq "smoke exits 0" 0 "$rc"
check_grep "summary: VERDICT PASS" "$T/smoke-idle/summary.txt" '^VERDICT: PASS'
check "events: the retry reports how long it waited for the other heal (at least 1 s)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
r = [e for e in ev if e["event"] == "call.retry"]
sys.exit(0 if r and isinstance(r[0].get("heal_wait_s"), int) and r[0]["heal_wait_s"] >= 1 else 1)' "$EVENTS"
check "events: the retried call went out only after the other heal released the lock (6 s or more after the failure)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
calls = [e for e in ev if e["event"] == "call" and e.get("seq") == 1]
sys.exit(0 if len(calls) == 2 and calls[1]["verdict"] == "ok" and calls[1]["ts"] - calls[0]["ts"] >= 6000 else 1)' "$EVENTS"
case_end

# ---- case F6: circuit breaker opens after 3 consecutive failures (smoke) ---------------------------
case_begin "F6: three calls fail in a row -> run stops early with the circuit-breaker verdict"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6"
rt_set WAZI_SMOKE_CALLS 6
queue call tunnel tunnel tunnel tunnel tunnel tunnel      # each failing call spends its one retry
run_rt wazi_quota_smoke.sh > "$T/smoke-f6.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: circuit_breaker open" "$T/smoke-f6/summary.txt" '^circuit_breaker: open$'
check_grep "summary: three failures" "$T/smoke-f6/summary.txt" '^calls_failed: 3$'
check_grep "summary: one retry spent per failed call" "$T/smoke-f6/summary.txt" '^transient_retries: 3$'
check_grep "summary: exact circuit-breaker verdict line" "$T/smoke-f6/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check_grep "run log: reason printed before the summary" "$T/smoke-f6.log" 'circuit breaker open: 3 call\(s\) failed in a row \(WAZI_MAX_CONSECUTIVE_FAILURES=3\); stopping the run early'
check_eq "only 3 of 6 calls were attempted (two runs each)" "tunnel tunnel tunnel tunnel tunnel tunnel" "$(calls_seen)"
check_eq "only calls 1-3 have output files (calls 4-6 were never run; retries are kept as .try files)" 3 "$(ls "$T/smoke-f6"/call_*.out 2>/dev/null | grep -vE '\.try[0-9]+\.out$' | wc -l)"
check "events: three call.failed then run.stopped, then run.summary" \
  ev subseq call.failed call.failed call.failed run.stopped run.summary
check "events: run.stopped names the call and the count" \
  ev has run.stopped "at_call=3" "consecutive_fails=3" "reason=circuit_breaker"
check "events: no call answered" ev countwhere call verdict=ok 0
check "events: no heal was attempted (non-quota failures never heal in the smoke)" ev notype heal.begin
case_end

# ---- case F6: the counter resets on a success -----------------------------------------------------
case_begin "F6: a success resets the counter (fail, fail, ok, fail, fail, fail -> stops at the 6th)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6b"
rt_set WAZI_SMOKE_CALLS 6
queue call tunnel tunnel tunnel tunnel ok tunnel tunnel tunnel tunnel tunnel tunnel tunnel
run_rt wazi_quota_smoke.sh > "$T/smoke-f6b.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: 1 ok" "$T/smoke-f6b/summary.txt" '^calls_ok: 1/6$'
check_grep "summary: 5 failed" "$T/smoke-f6b/summary.txt" '^calls_failed: 5$'
check_grep "summary: the breaker opened on the 6th call" "$T/smoke-f6b/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check "events: the breaker opened only after the third consecutive failure" \
  ev subseq call.failed call.failed call call.failed call.failed call.failed run.stopped
check "events: exactly one run.stopped" ev count run.stopped 1
case_end

# ---- case F6: below the limit the run completes normally -----------------------------------------
case_begin "F6: fewer consecutive failures than the limit -> run completes, breaker closed"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set WAZI_SMOKE_DIR "$T/smoke-f6c"
rt_set WAZI_SMOKE_CALLS 2
queue call tunnel tunnel tunnel tunnel
run_rt wazi_quota_smoke.sh > "$T/smoke-f6c.log" 2>&1; rc=$?
check_eq "smoke exits 1" 1 "$rc"
check_grep "summary: breaker stays closed" "$T/smoke-f6c/summary.txt" '^circuit_breaker: closed$'
check_grep "summary: the ordinary FAIL verdict (not the breaker's)" "$T/smoke-f6c/summary.txt" '^VERDICT: FAIL — 2 call\(s\) failed even after app self-healing\.$'
check "events: no run.stopped" ev notype run.stopped
case_end

# ---- case: agent task runner — a heal and a post-rotation retry end in PASS --------------------
case_begin "agent task: a wall hit is healed and a transient right after it is retried (run_agent_task.sh, PASS)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 2
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-a"
rt_set WAZI_BOUNCE_ROTATION_WAIT_S 0    # turn 2's transient must not wait for a rotation
queue turn wall+rotate ok tunnel ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-a.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "summary: both turns ok" "$T/task-a/summary.txt" '^task_turns_ok: 2/2$'
check_grep "summary: one turn healed" "$T/task-a/summary.txt" '^turns_healed_after_rotation: 1$'
check_grep "summary: nothing failed" "$T/task-a/summary.txt" '^turns_failed: 0$'
check_grep "summary: transient_retries: 1" "$T/task-a/summary.txt" '^transient_retries: 1$'
check_grep "summary: breaker closed" "$T/task-a/summary.txt" '^circuit_breaker: closed$'
check_grep "summary: VERDICT PASS" "$T/task-a/summary.txt" '^VERDICT: PASS'
check_grep "summary: first heal at turn 1" "$T/task-a/summary.txt" '^first_heal_at: turn 1$'
check_grep "run log: turn 1 hit the wall" "$T/task-a.log" 'turn 1/2: free-tier window hit'
check_grep "run log: turn 2's transient was retried in place" "$T/task-a.log" 'turn 2/2: retrying the same turn once in 5s'
check_eq "turns ran as planned (turn 1: wall, ok; turn 2: transient, ok)" "wall+rotate ok tunnel ok" "$(turns_seen)"
check "events: wall, heal, turn 1 ok, F2 retry, turn 2 ok" \
  ev subseq wall.hit heal.verified call call.retry call run.summary
check "events: the transient retry is attributed to turn 2" ev has call.retry "unit=turn" "seq=2" "reason=other"
check "events: the wall hit is attributed to turn 1" ev has wall.hit "unit=turn" "seq=1"
check "events: no circuit breaker" ev notype run.stopped
check_grep "the run-level artifacts hold the turns' output" "$T/task-a/opencode-events.jsonl" 'turn done'
case_end

# ---- case: agent task runner — the circuit breaker ------------------------------------------------
case_begin "agent task: three failed turns in a row stop the run (run_agent_task.sh, circuit breaker)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
# Every failing turn first gets its one transient retry, then the bounce:
# each of the three turns consumes two `fail`.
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
check_grep "summary: one transient retry per turn" "$T/task-b/summary.txt" '^transient_retries: 3$'
check_grep "summary: breaker open" "$T/task-b/summary.txt" '^circuit_breaker: open$'
check_grep "summary: circuit-breaker verdict line" "$T/task-b/summary.txt" '^VERDICT: FAIL — stopped after 3 consecutive failures \(circuit breaker\)\.$'
check_grep "run log: the reason, before the summary" "$T/task-b.log" 'circuit breaker open: 3 turn\(s\) failed in a row \(WAZI_MAX_CONSECUTIVE_FAILURES=3\); stopping the run early'
check_eq "only turns 1-3 ran, each with its retry; turn 4 was never started" "fail fail fail fail fail fail" "$(turns_seen)"
check "events: three call.failed then run.stopped, then run.summary" \
  ev subseq call.failed call.failed call.failed run.stopped run.summary
check "events: run.stopped names the unit, the call and the count" \
  ev has run.stopped "unit=turn" "at_call=3" "consecutive_fails=3" "reason=circuit_breaker"
check "events: a non-quota bounce-heal waited 0 s for a rotation (the capped wait)" ev has rotation.wait.begin "wait_s=0"
check "events: exactly one run.stopped" ev count run.stopped 1
case_end

# ---- case A: a heal finished elsewhere ON THE BURNED EXIT --------------------------------------
case_begin "concurrency: a heal finished elsewhere on the exit this call burned is not trusted; the healer waits for a new rotation"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
queue probe ok ok
# Another runner's heal "verified" a moment after this one was asked for — but
# on the exit this call burned (seen live: a one-call probe passes where a
# twenty-call turn does not). The probe alone must not be believed then.
BURNED="$(egress get ip)"
rt_set WAZI_BURNED_EXIT_IP "$BURNED"
python3 -I - "$EVENTS" "$BURNED" <<'PY'
import json, sys, time
now = int(time.time() * 1000) + 5000     # stamped just after this healer's request
def ev(ts, name, **fields):
    return json.dumps(dict(ts=ts, event=name, **fields)) + "\n"
with open(sys.argv[1], "a") as out:
    out.write(ev(now - 3000, "heal.begin", rotations=9, transport="WARP built-in (MASQUE)", exit_ip=sys.argv[2], pid=424242))
    out.write(ev(now - 1000, "probe", phase="heal", pass_=1, verdict="ok", rc=0, seconds=1.0, out_bytes=5).replace("pass_", "pass"))
    out.write(ev(now, "heal.verified", probes=1, seconds=3.0, rotations=9, transport="WARP built-in (MASQUE)", exit_ip=sys.argv[2], pid=424242))
PY
( sleep 1; egress rotate 198.51.100.71 >/dev/null ) &      # the next rotation, for the healer to wait for
run_rt start_wazi_app.sh heal > "$T/heal-same-exit.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check_grep "log: the other heal's exit is named as the burned one" "$T/heal-same-exit.log" 'ended on the exit this call burned'
check_grep "log: waited for a rotation, then verified on pass 1" "$T/heal-same-exit.log" 'heal verified \(pass 1/3\)'
check "events: declined, rotation wait, observed rotation, bounce, probe, verified" \
  ev subseq heal.coalesced_declined rotation.wait.begin rotation.observed bounce.begin probe heal.verified
check "events: no coalesced (probe-only) heal" ev notype heal.coalesced
check "events: the wait names the burned exit" ev has rotation.wait.begin "burned_ip=$BURNED"
check "events: exactly one bounce" ev count bounce.begin 1
case_end

# ---- case B: a turn that keeps hitting the wall does not run out of attempts --------------------
case_begin "agent task: a turn keeps hitting the wall while every heal brings a new exit -> it does not run out of attempts (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1            # two attempts as such; the third needs the rule under test
rt_set TASK_ARTIFACT_DIR "$T/task-wall"
queue turn wall+rotate wall+rotate ok
queue probe ok ok
run_rt run_agent_task.sh > "$T/task-wall.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "run log: the third attempt passed" "$T/task-wall.log" 'turn 1/1: ok \([0-9]+s, attempt 3\)'
check_grep "summary: the turn is ok" "$T/task-wall/summary.txt" '^task_turns_ok: 1/1$'
check_grep "summary: nothing failed" "$T/task-wall/summary.txt" '^turns_failed: 0$'
check_grep "summary: VERDICT PASS" "$T/task-wall/summary.txt" '^VERDICT: PASS'
check_eq "turns ran as planned (wall, wall, ok)" "wall+rotate wall+rotate ok" "$(turns_seen)"
check "events: each heal onto a fresh exit made the next attempt free (twice)" ev countwhere turn.fresh_exit seq=1 2
check "events: no call.failed" ev notype call.failed
case_end

# ---- case B (bound): the same, but no new exit ever comes -----------------------------------------
case_begin "agent task: heals that never bring a new exit do not extend the turn (run_agent_task.sh, the bound)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-wall-bound"
queue turn wall wall ok
queue probe ok ok
run_rt run_agent_task.sh > "$T/task-wall-bound.log" 2>&1; rc=$?
check_eq "runner exits 1" 1 "$rc"
check_grep "run log: the turn failed after its two attempts" "$T/task-wall-bound.log" 'turn 1/1: FAILED after 2 attempts'
check_grep "summary: one turn failed" "$T/task-wall-bound/summary.txt" '^turns_failed: 1$'
check_grep "summary: VERDICT FAIL" "$T/task-wall-bound/summary.txt" '^VERDICT: FAIL'
check "events: no attempt was made free" ev notype turn.fresh_exit
check_eq "turns ran as planned (wall, wall; the third was not allowed)" "wall wall" "$(turns_seen)"
case_end

# ---- case C: a transient retry waits for a heal in progress --------------------------------------
case_begin "agent task: a transient retry waits for another runner's heal to finish instead of racing its bounce (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-idle"
rt_set WAZI_BOUNCE_ROTATION_WAIT_S 0
# Another runner's heal holds the lock for the next 6 s (in real life: the
# 20-55 s in which the gateway refuses tunnels after a bounce). A retry that
# goes out after its fixed 5 s settle runs into that window and fails again.
( exec 9>"$T/rift-heal.lock"; flock 9; sleep 6 ) &      # rt_fresh pointed the scripts at this file
queue turn tunnel ok
run_rt run_agent_task.sh > "$T/task-idle.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "summary: the turn is ok" "$T/task-idle/summary.txt" '^task_turns_ok: 1/1$'
check "events: the retry reports how long it waited for the other heal (at least 1 s)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
r = [e for e in ev if e["event"] == "call.retry"]
sys.exit(0 if r and isinstance(r[0].get("heal_wait_s"), (int, float)) and r[0]["heal_wait_s"] >= 1 else 1)' "$EVENTS"
check "events: the retried call went out only after the other heal released the lock (6 s or more after the failure)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
calls = [e for e in ev if e["event"] == "call" and e.get("unit") == "turn"]
sys.exit(0 if len(calls) == 2 and calls[1]["verdict"] == "ok" and calls[1]["ts"] - calls[0]["ts"] >= 6000 else 1)' "$EVENTS"
check_grep "run log: the wait is announced" "$T/task-idle.log" 'another heal is in progress; waiting for it before the retry'
check "events: no bounce of its own" ev notype bounce.begin
case_end

# ---- case C2: a second transient failure that overlapped a bounce is retried, not bounced ---------
case_begin "agent task: a second transient failure that overlapped another runner's bounce is retried again, not bounced (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-collateral"
rt_set WAZI_BOUNCE_ROTATION_WAIT_S 0
# This runner's second attempt dies because ANOTHER runner bounced the shared
# engine under it: that heal verifies while the attempt is in flight (the
# fake engine's "+heal" marker). Bouncing again would only kill the other
# runners' turns in turn.
queue turn tunnel tunnel+heal ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-collateral.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "run log: the third run passed (free retries keep the attempt number)" "$T/task-collateral.log" 'turn 1/1: ok \([0-9]+s, attempt 1\)'
check_grep "summary: the turn is ok" "$T/task-collateral/summary.txt" '^task_turns_ok: 1/1$'
check_grep "summary: VERDICT PASS" "$T/task-collateral/summary.txt" '^VERDICT: PASS'
check_eq "turns ran as planned (tunnel, tunnel under a bounce, ok)" "tunnel tunnel+heal ok" "$(turns_seen)"
check "events: the second retry is attributed to the bounce that overlapped the attempt" \
  ev has call.retry "seq=1" "reason=other" "collateral=true"
check "events: two retries in total" ev count call.retry 2
check "events: this runner bounced nothing and started no heal (the only heal and bounce are the other runner's, pid 434343)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
own = [e for e in ev if e["event"] in ("heal.begin", "heal.pass") and e.get("pid") != 434343]
bounces = sum(1 for e in ev if e["event"] == "bounce.begin")   # the real bounce event carries no pid: the planted one is the only one allowed
sys.exit(1 if own or bounces > 1 else 0)' "$EVENTS"
case_end

# ---- case Q1: the window is spent on every exit; the provider says when it resets ------------------
case_begin "agent task: no fresh exit and the provider says when the window resets -> the turn pauses, then continues (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0            # one attempt as such
rt_set TASK_ARTIFACT_DIR "$T/task-pause"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4       # the cap stands in for the hour: the pause lasts 4 s here
ctl retry_after_ms 600000             # "the window resets in 10 minutes"
queue turn wall wall ok               # never a new exit: every heal lands on the burned one
queue probe ok ok
run_rt run_agent_task.sh > "$T/task-pause.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "run log: the pause is announced with the provider's number" "$T/task-pause.log" 'resets in 10 minutes. Pausing 4s'
check_grep "run log: the turn then passed" "$T/task-pause.log" 'turn 1/1: ok \([0-9]+s, attempt 1\)'
check_grep "summary: the turn is ok" "$T/task-pause/summary.txt" '^task_turns_ok: 1/1$'
check_grep "summary: nothing failed" "$T/task-pause/summary.txt" '^turns_failed: 0$'
check_grep "summary: VERDICT PASS" "$T/task-pause/summary.txt" '^VERDICT: PASS'
check_eq "turns ran as planned (wall, wall, ok)" "wall wall ok" "$(turns_seen)"
check "events: two pauses, each resumed" ev subseq run.quota_pause run.quota_resume run.quota_pause run.quota_resume run.summary
check "events: the pause carries the provider's number and its own length" ev has run.quota_pause "unit=turn" "seq=1" "retry_after_ms=600000" "pause_s=4"
check "events: no search wait when the app's log shows nothing wrong" ev has run.quota_resume "search_wait_s=0"
check "events: no call.failed" ev notype call.failed
check "events: nothing was announced as a fresh exit" ev notype turn.fresh_exit
case_end

# ---- case Q3: when the pause ends, the app's own search gets time to find the exit -----------------
case_begin "agent task: when the pause ends the app's own search is still empty -> the turn waits for it, then continues (run_agent_task.sh)"
rt_fresh; mode_pattern
queue probe ok
run_rt start_wazi_app.sh start > "$T/q3-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$T/opencode.log"; : > "$EVENTS"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-resume-wait"
rt_set WAZI_QUOTA_PAUSE_MAX_S 3
rt_set WAZI_HEAL_PASSES 1
ctl retry_after_ms 600000
queue turn wall ok                   # the wall, then (after the pause and the search) the answer
queue probe ok
# The app's search after the bounce (which empties its log): as soon as the
# heal has verified, "still nothing"; ten seconds later, an exit with quota.
( until grep -q '"heal.verified"' "$EVENTS" 2>/dev/null; do sleep 0.5; done
  printf '[egress] rotation finished {\n  healthy: false\n}\n' > "$T/wazi-app.log"
  sleep 10; printf '[egress] rotation finished {\n  healthy: true\n}\n' > "$T/wazi-app.log" ) &
run_rt run_agent_task.sh > "$T/task-resume-wait.log" 2>&1; rc=$?
wait
check_eq "runner exits 0" 0 "$rc"
check "events: the resume waited for the app's search (one 10 s poll)" ev has run.quota_resume "search_wait_s=10"
check "events: pause, resume, then the answer" ev subseq run.quota_pause run.quota_resume call
check_grep "run log: the turn then passed" "$T/task-resume-wait.log" 'turn 1/1: ok \([0-9]+s, attempt 1\)'
check_eq "turns ran as planned (wall, ok)" "wall ok" "$(turns_seen)"
ctl retry_after_ms ""
: > "$T/wazi-app.log"
case_end

# ---- case Q2: without the provider's number there is no pause --------------------------------------
case_begin "agent task: no fresh exit and no reset time from the provider -> no pause, the turn fails as before"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-nopause"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4
ctl retry_after_ms ""                  # the provider said nothing this time
queue turn wall wall
queue probe ok
run_rt run_agent_task.sh > "$T/task-nopause.log" 2>&1; rc=$?
check_eq "runner exits 1" 1 "$rc"
check_grep "run log: the turn failed after its one attempt" "$T/task-nopause.log" 'turn 1/1: FAILED after 1 attempts'
check "events: no pause" ev notype run.quota_pause
case_end

# ---- case S: the app's own search ended without a healthy exit -----------------------------------
case_begin "heal: the app's own exit search ended without a healthy exit -> the wait stops at once and the pass bounces"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"      # the usual reason to wait: the exit is still the burned one
queue probe ok
# What the real app wrote on 2027-01-01 14:39 after trying every candidate:
# the search is over, nothing healthy, and no rotation will come from it.
cat > "$T/wazi-app.log" <<'APPLOG'
[egress] candidate {
  transport: 'WARP built-in (MASQUE)',
  ip: '104.28.215.69',
  verdict: 'rotate',
  pass: 3
}
[egress] rotation finished {
  healthy: false,
  transport: 'WARP built-in (WireGuard)',
  ip: '2a09:bac5:3983:2646::3d0:3d'
}
APPLOG
run_rt start_wazi_app.sh heal > "$T/heal-stall.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check_grep "log: the app's search is named as the reason" "$T/heal-stall.log" "own exit search ended without a healthy exit"
check "events: the wait began, stalled at once, and the pass bounced and verified" \
  ev subseq rotation.wait.begin rotation.stalled bounce.begin probe heal.verified
check "events: the stall names the reason" ev has rotation.stalled "reason=app_search_unhealthy"
check "events: no rotation.timeout (nothing waited for the full wait)" ev notype rotation.timeout
case_end

# ---- case AC: at most N turns use the engine at once ---------------------------------------------
case_begin "agent task: RIFT_MAX_ACTIVE_TURNS=1 -> a second runner's turn waits for the first one's turn to end, and a freed slot goes to a waiting runner (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 2
rt_set TASK_ARTIFACT_DIR "$T/task-slots"
rt_set RIFT_MAX_ACTIVE_TURNS 1
rt_set FAKE_SLOW_S 2
queue turn slow slow slow slow
run_rt run_agent_task.sh > "$T/task-slots-a.log" 2>&1 &
A=$!
sleep 0.5      # A has its slot and its first turn is in flight
run_rt run_agent_task.sh > "$T/task-slots-b.log" 2>&1 &
B=$!
wait $A; rc_a=$?
wait $B; rc_b=$?
check_eq "both runners exit 0" "0 0" "$rc_a $rc_b"
check "events: four slots taken, all slot 1, the second one after a wait of at least 1 s" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
taken = [e for e in ev if e["event"] == "turn.slot_taken"]
sys.exit(0 if len(taken) == 4 and all(e["slot"] == 1 for e in taken) and taken[0]["waited_s"] <= 1 and taken[1]["waited_s"] >= 1 else 1)' "$EVENTS"
check "events: the slot alternates between the runners (a freed slot goes to the runner that was waiting, not back to the one that released it)" \
  python3 -I -c '
import json, sys
ev = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
pids = [e["pid"] for e in ev if e["event"] == "turn.slot_taken"]
sys.exit(0 if pids[0] != pids[1] and pids[1] != pids[2] and pids[2] != pids[3] else 1)' "$EVENTS"
check_grep "run log B: the wait is reported" "$T/task-slots-b.log" 'waited [0-9]+s for a free turn slot \(1 of 1\)'
check_eq "turns ran as planned" "slow slow slow slow" "$(turns_seen)"
case_end

# ---- case CF: a heal that failed elsewhere is not repeated by those who waited -------------------
case_begin "concurrency: a heal that failed while others were waiting for the lock is not repeated by them"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
queue probe wall wall wall       # the probes say: no exit has quota
rt_set WAZI_HEAL_PASSES 2
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
run_rt start_wazi_app.sh heal > "$T/heal-fails.log" 2>&1 &
H=$!
sleep 1      # the first healer holds the lock
( sleep 1; echo "rift_second_healer_ready" ) >/dev/null 2>&1 &
run_rt start_wazi_app.sh heal > "$T/heal-waits.log" 2>&1; rc=$?
wait $H; rc_h=$?
check_eq "the first heal fails (exit 1)" 1 "$rc_h"
check "the first heal failed with the wall verdict" ev has heal.failed "verdict=wall"
check_eq "the waiting heal fails too (exit 1), without probing again" 1 "$rc"
check_grep "log: it says why" "$T/heal-waits.log" "another heal failed after this one was asked for; not repeating it"
check "events: one heal.failed by the first healer, one heal.not_repeated by the second" \
  ev subseq heal.failed heal.not_repeated
check_eq "the engine was probed only by the first healer (two passes, both the wall)" "wall wall" "$(grep 'queue=probe' "$T/opencode.log" | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//')"
case_end

# ---- case E: "a fresh exit" means one this turn has not used, not merely a different one ---------------
case_begin "agent task: an app that alternates between two burned exits does not make attempts free (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-alternate"
ctl rotate_ips "198.51.100.61 198.51.100.62"      # the real app cycles through a small pool this way
ctl rotate_n 0
queue turn wall+rotate wall+rotate wall+rotate wall+rotate ok
queue probe ok ok ok ok
run_rt run_agent_task.sh > "$T/task-alternate.log" 2>&1; rc=$?
check_eq "runner exits 1 (bounded: after the two exits were each used once, no attempt was free)" 1 "$rc"
check_grep "run log: the turn failed after four attempts (one, one free per exit, then the two it was allowed)" "$T/task-alternate.log" 'turn 1/1: FAILED after 4 attempts'
check "events: exactly two fresh exits announced (one per exit in the pool), never a third" ev countwhere turn.fresh_exit seq=1 2
check_eq "turns ran as planned (four walls, each onto an exit this turn had already burned or then burned)" \
  "wall+rotate wall+rotate wall+rotate wall+rotate" "$(turns_seen)"
ctl rotate_ips ""
case_end

# ---- case D1: the pause arithmetic counts the time already spent since the wall ---------------------
case_begin "rift_quota_pause_s: the pause ends when the window resets, less the time already spent on the heal"
printf '{"type":"error","error":{"type":"provider.free-limit","status":429,"retryAfterMs":600000}}\n' > "$T/turn-pause.jsonl"
pause_got="$( ( source .github/scripts/factory_common.sh; WAZI_QUOTA_PAUSE_MAX_S=5400 WAZI_QUOTA_PAUSE_MARGIN_S=60 rift_quota_pause_s "$T/turn-pause.jsonl" 0 "$(( $(date +%s%3N) - 500000 ))" ) )"
check "10 minutes to reset, 500 s already spent, 60 s margin -> 40 s (39 or 40: the milliseconds spent in between)" \
  bash -c '[ "$1" -ge 39 ] && [ "$1" -le 40 ]' _ "$pause_got"
check_eq "the reset already passed during the heal -> no pause" "" "$( ( source .github/scripts/factory_common.sh; WAZI_QUOTA_PAUSE_MAX_S=5400 rift_quota_pause_s "$T/turn-pause.jsonl" 0 "$(( $(date +%s%3N) - 600000 ))" ) )"
case_end

# ---- case D2: a heal that failed for a non-quota reason is not "no quota" --------------------------
case_begin "agent task: a heal that failed for a non-quota reason does not pause the turn for a window reset (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-pause-other"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4
rt_set WAZI_HEAL_PASSES 2
ctl retry_after_ms 600000             # the provider did say when the window resets...
queue probe ok
run_rt start_wazi_app.sh start > "$T/d2-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$T/opencode.log"
printf '[egress] rotation finished {\n  healthy: true\n}\n' > "$T/wazi-app.log"   # ...and its own search found a healthy exit: quota may well exist
queue turn wall                       # ...but the heal's probes fail for another reason
queue probe fail fail
run_rt run_agent_task.sh > "$T/task-pause-other.log" 2>&1; rc=$?
check_eq "runner exits 1" 1 "$rc"
check_grep "run log: the turn failed after its one attempt" "$T/task-pause-other.log" 'turn 1/1: FAILED after 1 attempts'
check "events: the heal failed for a non-quota reason" ev has heal.failed "verdict=other"
check "events: no pause (quota may well exist)" ev notype run.quota_pause
ctl retry_after_ms ""
case_end

# ---- case F: a failed heal is repeated when its failure says nothing about the exits ------------------
case_begin "concurrency: a heal that failed for a non-quota reason IS repeated by those who waited for it"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
queue probe fail fail ok ok ok ok
rt_set WAZI_HEAL_PASSES 2
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
run_rt start_wazi_app.sh heal > "$T/heal-fails-other.log" 2>&1 &
H=$!
sleep 1      # the first healer holds the lock and fails its two probes with "fail" (not the wall)
( sleep 1; egress rotate 198.51.100.73 >/dev/null ) &
run_rt start_wazi_app.sh heal > "$T/heal-waits-other.log" 2>&1; rc=$?
wait $H; rc_h=$?
check_eq "the first heal fails (exit 1, verdict other)" 1 "$rc_h"
check_eq "the waiting heal runs its own passes and succeeds (exit 0)" 0 "$rc"
check "events: no heal.not_repeated" ev notype heal.not_repeated
check "events: the second healer bounced and verified" ev subseq heal.failed heal.begin bounce.begin probe heal.verified
check_eq "the engine was probed by both healers (fail, fail, ok)" "fail fail ok" "$(grep 'queue=probe' "$T/opencode.log" | sed -E 's/.*behaviour=//' | tr '\n' ' ' | sed 's/ $//')"
case_end

# ---- case S2: the app's search fell back to the usage reset (no "rotation finished" line) --------------
case_begin "heal: the app's own search fell back to the usage reset -> the wait stops at once (no rotation.finished line needed)"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
queue probe ok
run_rt start_wazi_app.sh start > "$T/s2-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$EVENTS"
cat > "$T/wazi-app.log" <<'APPLOG'
[egress] candidate {
  transport: 'WARP built-in (WireGuard)',
  ip: '198.51.100.9',
  verdict: 'rotate',
  pass: 3
}
egress health rotation fell back to usage reset without starting { status: 'missing' }
[egress] candidate {
  transport: 'Direct',
  ip: '198.51.100.10',
  verdict: 'unverified',
  pass: 1
}
egress health rotation fell back to usage reset without starting { status: 'missing' }
APPLOG
t0="$(now_ms)"
run_rt start_wazi_app.sh heal > "$T/heal-fallback.log" 2>&1; rc=$?
elapsed_ms=$(( $(now_ms) - t0 ))
check_eq "heal exits 0" 0 "$rc"
check "events: rotation.stalled with the app's search as the reason" ev has rotation.stalled "reason=app_search_unhealthy"
check "events: the pass bounced and verified" ev subseq rotation.stalled bounce.begin probe heal.verified
check_lt "the wait did not sit out its 8 s (ms)" "$elapsed_ms" 7500
: > "$T/wazi-app.log"
case_end

# ---- case G2: a finished search WITH a healthy exit must not stall the wait ------------------------
case_begin "heal: the app's own exit search ended with a healthy exit -> the wait goes on as usual (no stall)"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
queue probe ok
cat > "$T/wazi-app.log" <<'APPLOG'
[egress] rotation finished {
  healthy: true,
  transport: 'WARP built-in (WireGuard)',
  ip: '198.51.100.5'
}
APPLOG
run_rt start_wazi_app.sh heal > "$T/heal-nostall.log" 2>&1; rc=$?
check_eq "heal exits 0" 0 "$rc"
check "events: no rotation.stalled" ev notype rotation.stalled
check "events: the wait ran to its timeout (8 s), then bounced and verified" \
  ev subseq rotation.wait.begin rotation.timeout bounce.begin probe heal.verified
check_grep "log: the stall reason is not claimed" "$T/heal-nostall.log" 'no rotation observed'
check_not_grep "log: no stall message" "$T/heal-nostall.log" 'own exit search ended without a healthy exit'
case_end

# ---- case: exit 0 without any text is not an answer -----------------------------------------------
case_begin "agent task: a turn that exits 0 without any text is not an answer (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-silent"
rt_set WAZI_BOUNCE_ROTATION_WAIT_S 0
queue turn silent ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-silent.log" 2>&1; rc=$?
check_eq "runner exits 0 (the silent attempt was retried, then answered)" 0 "$rc"
check_grep "run log: the silent attempt is named" "$T/task-silent.log" 'exited 0 without any text'
check_grep "summary: the turn is ok after the retry" "$T/task-silent/summary.txt" '^task_turns_ok: 1/1$'
check_grep "summary: one transient retry" "$T/task-silent/summary.txt" '^transient_retries: 1$'
check_eq "turns ran as planned (silent, ok)" "silent ok" "$(turns_seen)"
case_end

# ---- case C1: two runners hit the wall at the same moment ---------------------------------------
case_begin "concurrency: two runners hit the wall together -> one bounce, both healed"
rt_fresh; mode_pattern
: > "$T/opencode.log"
ctl gateway_code 200
# The app is up (a start in an earlier case left it running); both runners meet
# the wall on their first call and both ask for a heal. To make "together"
# certain on any machine, the first heal is held in its service wait: the
# engine reports down for the next 5 s, so the second runner is asking for
# the lock long before the first heal gets to its bounce.
ctl service_down 1
( sleep 5; ctl service_down 0 ) >/dev/null 2>&1 &
# One response queue per runner, so the outcome does not depend on which
# runner's first call or retry the engine happens to serve first (on a slow
# runner a retry once took the wall meant for the other's first call).
queue call wall+rotate ok
queue call-b wall+rotate ok
queue probe ok ok ok ok
( env ${RT_ENV[@]+"${RT_ENV[@]}"} WAZI_SMOKE_DIR="$T/con-a" WAZI_MAX_CONSECUTIVE_FAILURES=0 WAZI_SMOKE_CALLS=1 \
    bash .github/scripts/wazi_quota_smoke.sh > "$T/con-a.log" 2>&1; echo $? > "$T/con-a.rc" ) &
( env ${RT_ENV[@]+"${RT_ENV[@]}"} FAKE_QUEUE_SUFFIX=-b WAZI_SMOKE_DIR="$T/con-b" WAZI_MAX_CONSECUTIVE_FAILURES=0 WAZI_SMOKE_CALLS=1 \
    bash .github/scripts/wazi_quota_smoke.sh > "$T/con-b.log" 2>&1; echo $? > "$T/con-b.rc" ) &
wait
check_eq "runner A exits 0" 0 "$(cat "$T/con-a.rc")"
check_eq "runner B exits 0" 0 "$(cat "$T/con-b.rc")"
check "events: both runners asked for a heal" ev count heal.begin 2
check "events: both heals verified" ev count heal.verified 2
check "events: exactly ONE bounce for the whole episode (the second healer waited and only probed)" ev count bounce.begin 1
check "events: the second healer coalesced onto the first one's bounce" ev count heal.coalesced 1
check "events: one healer waited for the lock (a second or more)" ev min heal.lock_taken waited_s 1
check "events: the other healer took the lock at once" ev countwhere heal.lock_taken waited_s=0 1
check "events: no heal.lock_timeout" ev notype heal.lock_timeout
check "events: no call.failed (nobody's call was lost to the other's bounce)" ev notype call.failed
check_grep "runner A: call answered after the heal" "$T/con-a/summary.txt" '^calls_healed_after_rotation: 1$'
check_grep "runner B: call answered after the heal" "$T/con-b/summary.txt" '^calls_healed_after_rotation: 1$'
ctl service_down 0
if [ "$CASE_FAILED" -ne 0 ]; then
  echo "    the episode, as recorded:" >&2
  python3 -I "$T/check_events.py" "$EVENTS" dump 2>/dev/null | sed 's/^/      /' >&2 || true
fi
case_end

# ---- case C2: a healer that cannot get the lock bounces nothing -------------------------------
case_begin "concurrency: a healer that cannot take the heal lock bounces nothing"
rt_fresh; mode_pattern
: > "$T/opencode.log"
queue probe ok
( exec 9>"$T/rift-heal.lock"; flock 9; sleep 8 ) &
HOLDER=$!
rt_set WAZI_HEAL_LOCK_WAIT_S 0
run_rt start_wazi_app.sh heal > "$T/heal-lock.log" 2>&1; rc=$?
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
check_eq "heal exits 1 without the lock" 1 "$rc"
check_grep "log: says another heal is running" "$T/heal-lock.log" 'another heal has been running'
check "events: heal.lock_timeout written" ev count heal.lock_timeout 1
check "events: no heal.begin (it never got to heal)" ev notype heal.begin
check "events: no bounce" ev notype bounce.begin
case_end

# ---- case CFR: a failed heal that rotated the exit is still not repeated by those who waited ---------
case_begin "concurrency: a failed heal that rotated the exit on its way is not repeated by those who waited for the lock"
rt_fresh; mode_pattern
: > "$T/opencode.log"; : > "$EVENTS"
queue probe ok
run_rt start_wazi_app.sh start > "$T/cfr-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$EVENTS"
queue probe wall+rotate wall+rotate wall+rotate
rt_set WAZI_HEAL_PASSES 2
rt_set WAZI_BURNED_EXIT_IP "$(egress get ip)"
run_rt start_wazi_app.sh heal > "$T/cfr-first.log" 2>&1 &
H=$!
sleep 1      # the first healer holds the lock
run_rt start_wazi_app.sh heal > "$T/cfr-waiter.log" 2>&1; rc=$?
wait $H; rc_h=$?
check_eq "the first heal fails (exit 1)" 1 "$rc_h"
check "events: the first heal failed with the wall verdict" ev has heal.failed "verdict=wall"
check_eq "the waiting heal fails too (exit 1)" 1 "$rc"
check "events: the waiter did not repeat it" ev count heal.not_repeated 1
check "events: the waiter wrote no heal.begin of its own" ev count heal.begin 1
check "events: exactly the first heal's two bounces" ev count bounce.begin 2
check_grep "waiter log: says why" "$T/cfr-waiter.log" 'another heal failed after this one was asked for; not repeating it'
case_end

# ---- case G6: the engine's host answers 403 -> the tunnel is open -----------------------------------------
case_begin "F3: the engine's own host answers 403 through the gateway -> the tunnel is open and the service is ready"
rt_fresh; mode_pattern
: > "$T/curl.log"
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 200
ctl engine_code 403
run_rt start_wazi_app.sh bounce > "$T/g6.log" 2>&1; rc=$?
check_eq "bounce exits 0" 0 "$rc"
check_grep "log: healthy with the gateway verified" "$T/g6.log" 'background service is healthy after [0-9]+s; egress gateway verified \(http_code 200\)'
check_not_grep "log: no refusal claimed" "$T/g6.log" 'refused the tunnel probe'
check "events: gateway.ready, service.ready; no gateway.unhealthy" ev subseq gateway.ready service.ready
check "events: no gateway.unhealthy" ev notype gateway.unhealthy
ctl engine_code 200
case_end

# ---- case: a tool's output naming a content-filter word does not make a transport error final -----------
case_begin "agent task: a tool's output naming a content-filter word does not make a transport error a final refusal (run_agent_task.sh)"
rt_fresh; mode_pattern
queue probe ok
run_rt start_wazi_app.sh start > "$T/tt-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-tooltunnel"
queue turn tooltunnel ok
run_rt run_agent_task.sh > "$T/task-tooltunnel.log" 2>&1; rc=$?
check_eq "runner exits 0 (retried once, then answered)" 0 "$rc"
check_not_grep "run log: no content-filter refusal" "$T/task-tooltunnel.log" 'refused by a content filter'
check_grep "run log: the transient was retried" "$T/task-tooltunnel.log" 'retrying the same turn once'
check_eq "turns ran as planned (tooltunnel, ok)" "tooltunnel ok" "$(turns_seen)"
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
check "events: the service was declared ready" ev count service.ready 1
queue probe fail ok
egress rotate >/dev/null
rt_set WAZI_BURNED_EXIT_IP 203.0.113.7
run_rt start_wazi_app.sh heal > "$T/pf-heal.log" 2>&1; rc=$?
check_eq "heal (2 passes) exits 0" 0 "$rc"
check_grep "log: verified on pass 2" "$T/pf-heal.log" 'heal verified \(pass 2/3\)'
check "the pidfile now names a live process (the one from the last bounce)" bash -c 'kill -0 "$(head -n 1 "$1")"' _ "$T/app.pid"
check_eq "app launched 3 times in total (start + one bounce per pass)" 3 "$(wc -l < "$T/app-launches.log")"
check "events: three app.launch, three app.stop (start's stop + two bounces)" ev count app.stop 3
fake_app_stop
if [ -f "$T/app.pid" ]; then bad "a stale pidfile was left behind"; else ok "no stale pidfile remains"; fi
case_end

# ---- case: durations never go negative when the clock steps back -----------------------------
case_begin "rift_ms_diff_s: a clock that stepped backwards never yields a negative duration"
( source .github/scripts/rift_events.sh
  [ "$(rift_ms_diff_s 1000500 1000000)" = "0.0" ] && [ "$(rift_ms_diff_s 1000000 1002500)" = "2.5" ] )
check "a reading 0.5 s before its start is 0.0; a normal one is unaffected" test $? -eq 0
# An event stamped with the reading behind its duration: the two cannot disagree.
( export RIFT_EVENTS_FILE="$T/stamp.jsonl"; : > "$RIFT_EVENTS_FILE"; source .github/scripts/rift_events.sh
  t0=1700000000000; now=1700000002500
  rift_emit probe.done "ts:=$now" "seconds=$(rift_ms_diff_s "$t0" "$now")" )
check "rift_emit ts:=<ms> stamps the event with that reading and does not write a ts field" \
  grep -qE '^\{"ts":1700000002500,"event":"probe.done","seconds":2.5\}$' "$T/stamp.jsonl"
case_end

# ---- case G4: the gateway answers the trace probe but refuses the engine's own host -------------
case_begin "F3: the gateway answers the trace probe but refuses the engine's own host -> not ready until that host answers"
rt_fresh; mode_pattern
: > "$T/curl.log"
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 200
ctl engine_code 000               # the trace probe passes; opencode.ai is refused (live, run 4: eight minutes)
( sleep 12; ctl engine_code 200 ) &   # ...for the first polls of the wait, then it answers
run_rt start_wazi_app.sh bounce > "$T/g4.log" 2>&1; rc=$?
check_eq "bounce exits 0 once the engine's host answers" 0 "$rc"
check_grep "log: names the refused host" "$T/g4.log" 'egress gateway refused the tunnel probe \(http_code 000\) for https://opencode\.ai/'
check_grep "log: healthy with the gateway verified" "$T/g4.log" 'background service is healthy after [0-9]+s; egress gateway verified \(http_code 200\)'
check "events: gateway.unhealthy (the engine's host), then gateway.ready, service.ready" ev subseq gateway.unhealthy gateway.ready service.ready
check "events: gateway.unhealthy carries http_code 000" ev has gateway.unhealthy "http_code=000"
check_grep "curl log: the engine's host was asked through the proxy" "$T/curl.log" '-x http://127\.0\.0\.1:13430 https://opencode\.ai/$'
ctl engine_code 200
case_end

# ---- case G5: a model from another provider asks no OpenCode host --------------------------------
case_begin "F3: a model from another provider -> the gateway probe asks no OpenCode host"
rt_fresh; mode_pattern
: > "$T/curl.log"
rt_set RIFT_GATEWAY_PROBE 1
rt_set WAZI_WORKLOAD_MODEL "anthropic/claude-sonnet-4"
ctl gateway_code 200
ctl engine_code 000
run_rt start_wazi_app.sh bounce > "$T/g5.log" 2>&1; rc=$?
check_eq "bounce exits 0" 0 "$rc"
check_not_grep "curl log: no probe of opencode.ai" "$T/curl.log" 'opencode\.ai'
check_grep "curl log: the trace probe was made" "$T/curl.log" 'https://www\.cloudflare\.com/cdn-cgi/trace'
ctl engine_code 200
case_end

# ---- case D3: a heal.failed from before this runner's heal does not put the turn to sleep -------
case_begin "agent task: a heal.failed written before this runner's own heal began does not pause the turn (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-pause-old"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4
rt_set WAZI_HEAL_LOCK_WAIT_S 0
ctl retry_after_ms 600000
printf '[egress] rotation finished {\n  healthy: true\n}\n' > "$T/wazi-app.log"
( exec 9>"$T/rift-heal.lock"; flock 9; sleep 30 ) & HOLDER=$!
queue turn wall+healfailed ok       # another run's heal failed on the wall during the call; this runner's own heal cannot start
run_rt run_agent_task.sh > "$T/task-pause-old.log" 2>&1; rc=$?
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
check_eq "runner exits 0 (no pause; the next attempt answered)" 0 "$rc"
check "events: this runner's heal never started (the lock was held)" ev count heal.lock_timeout 1
check "events: the only heal.failed is the other run's" ev count heal.failed 1
check "events: no pause" ev notype run.quota_pause
check_eq "turns ran as planned (wall, ok)" "wall+healfailed ok" "$(turns_seen)"
ctl retry_after_ms ""
case_end

# ---- case D4: a heal that failed while the app's own search found nothing -> wait for the window
case_begin "agent task: a heal that failed while the app's own search found no healthy exit -> the turn pauses for the window (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-pause-dead"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4
rt_set WAZI_HEAL_PASSES 1
ctl retry_after_ms 600000
queue probe ok
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 200
run_rt start_wazi_app.sh start > "$T/d4-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$T/opencode.log"
ctl gateway_code 000               # ...and now the gateway refuses every tunnel (live, run 4: eight minutes)
ctl engine_code 000                # the engine's own host included
cat > "$T/wazi-app.log" <<'APPLOG'
[egress] rotation finished {
  healthy: false,
  transport: 'WARP built-in (WireGuard)',
  ip: '198.51.100.5'
}
APPLOG
queue turn wall ok                # the wall, then (after the pause) the answer
queue probe fail                  # the heal's probe gets nothing at all: the tunnel is dead
run_rt run_agent_task.sh > "$T/task-pause-dead.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check "events: the heal failed for a non-quota reason" ev has heal.failed "verdict=other"
check "events: the turn paused and resumed, then answered" ev subseq heal.failed run.quota_pause run.quota_resume call
check_grep "run log: the pause is announced" "$T/task-pause-dead.log" 'Pausing 4s'
check_grep "summary: the turn is ok" "$T/task-pause-dead/summary.txt" '^task_turns_ok: 1/1$'
check_eq "turns ran as planned (wall, ok)" "wall ok" "$(turns_seen)"
ctl retry_after_ms ""
ctl gateway_code 200
ctl engine_code 200
: > "$T/wazi-app.log"
case_end

# ---- case D5: the app found an exit and the tunnel is open -> no pause, the turn retries ----------------
case_begin "agent task: a heal that failed for another reason while the engine's host answers -> no pause, the turn retries (run_agent_task.sh)"
rt_fresh; mode_pattern
queue probe ok
rt_set RIFT_GATEWAY_PROBE 1
ctl gateway_code 200
run_rt start_wazi_app.sh start > "$T/d5-start.log" 2>&1
: > "$T/opencode.log"; : > "$EVENTS"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-pause-open"
rt_set WAZI_QUOTA_PAUSE_MAX_S 4
rt_set WAZI_HEAL_PASSES 1
rt_set WAZI_RESUME_WAIT_S 10      # one poll of the wait after the pause (the tunnel stays refused here)
ctl retry_after_ms 600000
cat > "$T/wazi-app.log" <<'APPLOG'
[egress] rotation finished {
  healthy: false,
  transport: 'WARP built-in (WireGuard)',
  ip: '198.51.100.5'
}
APPLOG
queue turn wall ok ok                # the wall; the heal's probe fails; the retry answers
queue probe fail
( until grep -q '"bounce.done"' "$EVENTS" 2>/dev/null; do sleep 0.5; done
  printf '[egress] rotation finished {\n  healthy: true\n}\n' > "$T/wazi-app.log" ) &   # the relaunched app's search finds an exit
run_rt run_agent_task.sh > "$T/task-pause-open.log" 2>&1; rc=$?
wait
check_eq "runner exits 0" 0 "$rc"
check "events: the heal failed for a non-quota reason" ev has heal.failed "verdict=other"
check "events: no pause (the tunnel is open and the app found an exit)" ev notype run.quota_pause
check_eq "turns ran as planned (wall, ok)" "wall ok" "$(turns_seen)"
ctl retry_after_ms ""
: > "$T/wazi-app.log"
case_end

# ---- case: the wall followed by one more engine error is still the wall -----------------------------
case_begin "agent task: a wall followed by one more error event is still the wall (run_agent_task.sh)"
rt_fresh; mode_pattern
queue probe ok
run_rt start_wazi_app.sh start > "$T/wt-start.log" 2>&1
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-walltrail"
queue turn walltrail ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-walltrail.log" 2>&1; rc=$?
check_eq "runner exits 0 (healed, then answered)" 0 "$rc"
check_grep "run log: the wall was seen" "$T/task-walltrail.log" 'free-tier window hit'
check "events: wall.hit, then a heal" ev subseq wall.hit heal.begin heal.verified
check_eq "turns ran as planned (walltrail, ok)" "walltrail ok" "$(turns_seen)"
case_end

# ---- case: a tool's output naming a content-filter word does not turn the wall into a refusal --
case_begin "agent task: a tool's output naming a content-filter word does not turn the wall into a refusal (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 1
rt_set TASK_ARTIFACT_DIR "$T/task-toolword"
queue probe ok
run_rt start_wazi_app.sh start > "$T/tw-start.log" 2>&1    # the app is up, as it is after any earlier case
: > "$T/opencode.log"
queue turn toolmoderation ok
queue probe ok
run_rt run_agent_task.sh > "$T/task-toolword.log" 2>&1; rc=$?
check_eq "runner exits 0 (healed, then answered)" 0 "$rc"
check_grep "run log: the wall was seen" "$T/task-toolword.log" 'free-tier window hit'
check_not_grep "run log: no content-filter refusal" "$T/task-toolword.log" 'refused by a content filter'
check "events: wall.hit, then a heal, then the turn's answer" ev subseq wall.hit heal.begin heal.verified call
check_eq "turns ran as planned (toolmoderation, ok)" "toolmoderation ok" "$(turns_seen)"
case_end

# ---- case: a turn that exits 0 after tool calls, without a final text --------------------------
case_begin "agent task: a turn that exits 0 after tool calls, without a final text, is an answer (run_agent_task.sh)"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-tools"
queue turn tools
run_rt run_agent_task.sh > "$T/task-tools.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "run log: the turn is ok on the first attempt" "$T/task-tools.log" 'turn 1/1: ok \([0-9]+s, attempt 1\)'
check_not_grep "run log: not treated as an empty run" "$T/task-tools.log" 'without any text'
check_eq "turns ran as planned (tools only)" "tools" "$(turns_seen)"
case_end

# ---- case: no turn slot can be opened ---------------------------------------------------------
case_begin "agent task: no turn slot can be opened -> the runner says so once and runs without the limit"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
rt_set TASK_ARTIFACT_DIR "$T/task-noslot"
rt_set TASK_TURNS 2                   # the slot is asked for twice: the warning must still come once
rt_set RIFT_MAX_ACTIVE_TURNS 1
rt_set RIFT_TURN_SLOTS_DIR "$T/slots-unusable"
mkdir -p "$T/slots-unusable/slot.1"      # a directory where the slot file should be: nothing can open it
queue turn ok
t0="$(now_ms)"
run_rt run_agent_task.sh > "$T/task-noslot.log" 2>&1; rc=$?
check_eq "runner exits 0" 0 "$rc"
check_grep "run log: says so" "$T/task-noslot.log" 'cannot open a turn slot in .*slots-unusable; running without the turn limit'
check_eq "the warning is printed once" 1 "$(grep -c 'cannot open a turn slot' "$T/task-noslot.log")"
check "events: no turn.slot_taken" ev notype turn.slot_taken
check_lt "no time was spent waiting for a slot (ms)" "$(( $(now_ms) - t0 ))" 20000
case_end

# ---- case: a runner killed with -9 frees its turn slot at once ---------------------------------
case_begin "turn slots: a runner killed with -9 while it holds the only turn slot frees it at once"
rt_fresh; mode_pattern
: > "$T/opencode.log"
rt_set RIFT_MAX_ACTIVE_TURNS 1
rt_set TASK_PROMPT "Exercise the fake engine."
rt_set TASK_TURNS 1
rt_set TASK_HEAL_RETRIES 0
queue turn slow ok                       # runner A sits in a 30 s call; runner B answers
( env ${RT_ENV[@]+"${RT_ENV[@]}"} FAKE_SLOW_S=30 TASK_ARTIFACT_DIR="$T/task-killed" \
    bash .github/scripts/run_agent_task.sh > "$T/task-killed.log" 2>&1; echo $? > "$T/task-killed.rc" ) & JOB=$!
# ONLY this case's own runner is killed: the child of the subshell this case
# started. (A lookup by command line once picked the lowest-pid runner on the
# machine, which was a live soak's.)
holder="$(pgrep -P "$JOB" -f 'run_agent_task.sh' | head -1)"
for i in $(seq 1 60); do [ -n "$holder" ] && grep -q 'queue=turn' "$T/opencode.log" 2>/dev/null && break; sleep 0.5; holder="$(pgrep -P "$JOB" -f 'run_agent_task.sh' | head -1)"; done
if [ -z "$holder" ]; then echo "    (runner A never started; nothing to kill)"; CASE_FAILED=1; fi
[ -n "$holder" ] && pkill -9 -P "$holder" 2>/dev/null
[ -n "$holder" ] && kill -9 "$holder" 2>/dev/null
rt_set TASK_ARTIFACT_DIR "$T/task-after-kill"
t0="$(now_ms)"
run_rt run_agent_task.sh > "$T/task-after-kill.log" 2>&1; rc=$?
check_eq "runner B exits 0" 0 "$rc"
check_grep "runner B: took the freed slot without waiting" "$T/task-after-kill.log" 'turn 1/1: ok \([0-9]+s, attempt 1\)'
check "events: runner B's slot was taken with no wait" ev has turn.slot_taken "waited_s=0"
check_lt "runner B did not wait for the killed runner's 30 s call (ms)" "$(( $(now_ms) - t0 ))" 20000
wait
case_end

# ---- case: the event stream is well-formed and carries no secret ---------------------------------
case_begin "events: well-formed JSON lines, integer ms timestamps, every required event seen, no secret"
for f in "$T"/events-*.jsonl; do
  check "clean: $(basename "$f")" python3 -I "$T/check_events.py" "$f" clean "$SECRET"
done
check "every required event was emitted by the real scripts in this run" python3 -I -c '
import glob, json, sys
seen = set()
for path in glob.glob(sys.argv[1] + "/events-*.jsonl"):
    seen.update(json.loads(line)["event"] for line in open(path) if line.strip())
need = {"start.begin", "start.ready", "app.launch", "app.stop", "service.alive", "service.ready", "service.unhealthy",
        "egress.routing", "gateway.ready", "gateway.unhealthy", "gateway.timeout", "gateway.skipped",
        "bounce.begin", "bounce.done", "probe", "rotation.wait.begin", "rotation.observed",
        "rotation.already_done", "rotation.timeout", "heal.begin", "heal.pass", "heal.verified", "heal.failed",
        "call", "wall.hit", "call.failed", "call.retry", "run.stopped", "run.begin", "run.summary"}
missing = sorted(need - seen)
sys.exit("never emitted: %s" % missing if missing else 0)' "$T"
check "the emitter itself redacts credential-shaped fields (last line of defence)" bash -c '
  set -uo pipefail; source .github/scripts/factory_common.sh >/dev/null 2>&1
  RIFT_EVENTS_FILE="$1" emit_event unit "proxyUrl=http://wazi:pw-secret@127.0.0.1:13430" "service_url=http://127.0.0.1:49374/" "pass:=2" "http_code:=000" "ip=203.0.113.7" </dev/null
  grep -q "\"proxyUrl\":\"\\[redacted\\]\"" "$1" && grep -q "\"pass\":2" "$1" && grep -q "\"http_code\":\"000\"" "$1" \
    && grep -q "\"ip\":\"203.0.113.7\"" "$1" && ! grep -qi "pw-secret" "$1" \
    && python3 -I -c "import json,sys; json.loads(open(sys.argv[1]).readline())" "$1"' _ "$T/redact.jsonl"
check_grep "the redacted unit event carries a ms timestamp, its name and the number" "$T/redact.jsonl" '"ts":[0-9]{13},"event":"unit"'
case_end

# --- summary -------------------------------------------------------------------------------------
echo
echo "quota-heal harness: $PASS case(s) passed, $FAIL failed, $CHECKS checks"
[ "$FAIL" -eq 0 ]

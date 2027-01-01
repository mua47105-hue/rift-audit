#!/usr/bin/env bash
set -uo pipefail

# --- Shared library for the Wazi Code CI template -----------------------------
# Everything here is project-agnostic: model policy, one attached engine call,
# quota self-heal, rate-limit detection, artifact/log helpers, the quota/rate
# pattern table, the egress-state readers and the event emitter.
#
# The issue-drain stop-condition machinery (lane scopes, P0/P1/P2 severity
# queries, shared drain decisions) that this library carried in the original
# factory repo is deliberately NOT part of the template — see
# docs/06-ADVANCED-FACTORY.md for the pattern if you want to rebuild it.

# --- Model policy -------------------------------------------------------------
# Single source of truth for the template's free-model policy. The Muse Amber
# fallback is resolved DYNAMICALLY from `opencode models` at runtime — an ID
# is never hardcoded, so an unlisted/renamed model can never be selected.
FACTORY_BASE_MODEL="opencode/deepseek-v4.1-flash-free"

# --- Engine binary ------------------------------------------------------------
# One resolver for every script. An explicit OC_BIN wins (tests point it at a
# fake); otherwise the install script's hard-gated binary is preferred over
# anything else an image may put on PATH.
rift_resolve_oc_bin() {
  if [ -n "${OC_BIN:-}" ]; then
    return 0
  fi
  if [ -x "$HOME/.local/bin/opencode" ]; then
    OC_BIN="$HOME/.local/bin/opencode"
  elif command -v opencode >/dev/null 2>&1; then
    OC_BIN="$(command -v opencode)"
  else
    OC_BIN="$HOME/.local/bin/opencode"
  fi
}
rift_resolve_oc_bin

# The builder's libraries: the event writer (docs/events.md) and the one
# quota pattern table. Every script that sources this file gets both.
# shellcheck source=rift_events.sh
# shellcheck source=rift_patterns.sh
SCRIPT_DIR_FC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR_FC/rift_events.sh"
. "$SCRIPT_DIR_FC/rift_patterns.sh"

# Emit the live `opencode models` catalog (empty string when unavailable).
factory_models_catalog() {
  "$OC_BIN" models 2>/dev/null || true
}

# Resolve the Muse Amber free fallback from the live catalog: prefer a 1.1
# free entry, then any muse-amber. If Muse Amber is absent (or the catalog is
# unavailable), fall back cleanly to the DeepSeek V4.1 Flash base model.
resolve_muse_amber_model() {
  local catalog candidate
  catalog="$(factory_models_catalog)"
  if [ -n "$catalog" ]; then
    candidate="$(printf '%s\n' "$catalog" | python3 -c '
import re
import sys

best = None
for line in sys.stdin.read().splitlines():
    # Live catalog names the family "muse-ember" (also matches "amber" —
    # the same model family under either spelling) with a -free suffix.
    match = re.search(r"\S*muse\S*(?:amber|ember)\S*", line, flags=re.I)
    if match is None:
        continue
    model_id = match.group(0)
    score = 0
    if re.search(r"1\.1", model_id, flags=re.I):
        score += 2
    if re.search(r"free", model_id, flags=re.I):
        score += 1
    key = (-score, len(model_id), model_id)
    if best is None or key < best[0]:
        best = (key, model_id)
if best is not None:
    print(best[1])
' 2>/dev/null || true)"
    if [ -n "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  fi
  echo "$FACTORY_BASE_MODEL"
}

# Next lighter variant in the #high -> #xhigh -> base chain. Empty when the
# model has no `#variant` suffix left to fall back from.
next_variant_fallback() {
  local model="$1"
  case "$model" in
    *"#high") echo "${model%#*}#xhigh" ;;
    *"#xhigh"|"#"*) echo "${model%%#*}" ;;
    *) echo "" ;;
  esac
}

# --- Quota classification ------------------------------------------------------
# ONE table decides what counts as the free-tier wall: rift_patterns.sh. A bare
# 429 is not the wall there unless free or quota wording sits near it, and a
# content-filter refusal is told apart first, because a refused reply says
# nothing about the window.

# classify_output <file...>  ->  prints one of free_limit | filtered | other
#   The files are read together and classified once: a check that read stdin
#   would leave nothing for the next one.
classify_output() {
  local text
  text="$(cat "$@" 2>/dev/null)"
  case "$(printf '%s' "$text" | rift_classify_text -)" in
    wall) echo free_limit ;;
    filtered) echo filtered ;;
    *) echo other ;;
  esac
  return 0
}

# rift_heal_busy -> exit 0 while another process holds the heal lock (the
#   lock itself is taken in start_wazi_app.sh; several runners share the path).
rift_heal_busy() {
  ( exec 9>"${RIFT_HEAL_LOCK:-/tmp/rift-heal.lock}" 2>/dev/null && ! flock -n 9 2>/dev/null )
}

# rift_wait_heal_idle <max_s> -> waits (1 s polls) while another process holds
#   the heal lock, at most <max_s>; prints the seconds waited (0 = none).
#   The shared engine refuses tunnels for 20-55 s after a bounce: a retry sent
#   into that window fails again. Max 0 disables the wait.
rift_wait_heal_idle() {
  local max="${1:-0}" waited=0
  [ "$max" -gt 0 ] 2>/dev/null || { echo 0; return 0; }
  while rift_heal_busy; do
    [ "$waited" -ge "$max" ] && break
    sleep 1; waited=$((waited + 1))
  done
  echo "$waited"
}

# rift_last_event_ms <event> -> the ts (ms) of the newest event of that name in
#   the events file, or nothing.
rift_last_event_ms() {
  python3 -I - "${RIFT_EVENTS_FILE:-${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl}" "$1" <<'PY' 2>/dev/null
import json
import sys

name, newest = sys.argv[2], None
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        for line in handle:
            if '"' + name + '"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and event.get("event") == name and isinstance(event.get("ts"), int):
                newest = max(newest or 0, event["ts"])
except OSError:
    pass
if newest is not None:
    print(newest)
PY
  return 0
}
# The ts of the newest heal.verified. Tells a healer that waited for the lock
# whether the heal it waited for succeeded after this one was asked for, and a
# runner whether a bounce landed on top of one of its attempts.
rift_last_heal_verified_ms() { rift_last_event_ms heal.verified; }

# rift_engine_host_urls -> the hosts the engine itself must reach through the
#   egress gateway, space separated; nothing when none is known. An explicitly
#   set RIFT_GATEWAY_ENGINE_URL wins (empty: none). Otherwise, for a model of
#   OpenCode's own provider (RIFT_ENGINE_MODEL, WAZI_PROBE_MODEL or
#   WAZI_WORKLOAD_MODEL starting with "opencode/"), opencode.ai.
rift_engine_host_urls() {
  if [ "${RIFT_GATEWAY_ENGINE_URL+set}" = set ]; then printf '%s\n' "$RIFT_GATEWAY_ENGINE_URL"; return 0; fi
  case "${RIFT_ENGINE_MODEL:-${WAZI_PROBE_MODEL:-${WAZI_WORKLOAD_MODEL:-opencode/deepseek-v4.1-flash-free}}}" in
    opencode/*) printf '%s\n' "https://opencode.ai/" ;;
    *) printf '%s\n' "" ;;
  esac
}

# rift_engine_host_state -> unreachable | reachable | unknown. A tunnel to a
#   host the engine needs, through the egress gateway, right now. Any answer
#   from the origin (200, 403, 429...) means the tunnel opened; curl's failure
#   to connect through the proxy means it was refused. unknown when there is
#   no host to ask, the gateway probe is off, or routing is off.
rift_engine_host_state() {
  local urls url port code rc
  urls="$(rift_engine_host_urls)"
  [ -n "$urls" ] && [ "${RIFT_GATEWAY_PROBE:-1}" != "0" ] || { echo unknown; return 0; }
  egress_routing_on || { echo unknown; return 0; }
  port="$(egress_gateway_port)"; port="${port:-13430}"
  for url in $urls; do
    rc=0; code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -x "http://127.0.0.1:${port}" "$url" 2>/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ] && [ "$code" != "000" ] && [ -n "$code" ]; then echo reachable; return 0; fi
  done
  echo unreachable
}

# Turn slots: no more than RIFT_MAX_ACTIVE_TURNS (runner default 3; 0 = no
# limit) turns use the one engine at the same time. Quota spent on eight
# half-finished turns completes nothing; spent on three finished turns it is
# progress. A slot is a lock on a file in RIFT_TURN_SLOTS_DIR (default
# /tmp/rift-turn-slots, one directory per machine), held on fd 8 by the turn's
# runner and released by rift_turn_slot_release or by the runner's exit.
rift_turn_slot_acquire() {
  RIFT_TURN_SLOT=0 RIFT_TURN_SLOT_WAITED=0
  local n="${RIFT_MAX_ACTIVE_TURNS:-0}" i dir="${RIFT_TURN_SLOTS_DIR:-/tmp/rift-turn-slots}" waited=0
  [ "$n" -gt 0 ] 2>/dev/null || return 0
  # A runner that just released a slot waits one poll interval before asking
  # again, so a runner that is already waiting can win the freed slot (seen
  # live: the same three of eight workers won every slot for minutes).
  [ "${RIFT_TURN_SLOT_HELD:-0}" -eq 1 ] && sleep 2
  mkdir -p "$dir" 2>/dev/null || return 0
  # When not one slot file can be opened (the directory is not writable, a
  # slot path is a directory): say so once and run without the limit, instead
  # of waiting forever for a slot nobody can take.
  local usable=0
  for i in $(seq 1 "$n"); do
    if ( exec 8>"$dir/slot.$i" ) 2>/dev/null; then usable=1; break; fi
  done
  if [ "$usable" -eq 0 ]; then
    if [ "${RIFT_TURN_SLOT_WARNED:-0}" -ne 1 ]; then
      printf '[rift] cannot open a turn slot in %s; running without the turn limit\n' "$dir" >&2
      RIFT_TURN_SLOT_WARNED=1
    fi
    return 0
  fi
  while :; do
    for i in $(seq 1 "$n"); do
      exec 8>"$dir/slot.$i" 2>/dev/null || continue
      if flock -n 8 2>/dev/null; then RIFT_TURN_SLOT=$i RIFT_TURN_SLOT_WAITED=$waited RIFT_TURN_SLOT_HELD=1; return 0; fi
      exec 8>&-
    done
    [ "$(( waited % 60 ))" -eq 0 ] && printf '[rift] another turn is using the engine; waiting for a free turn slot (%d/%d busy, %ds so far).\n' "$n" "$n" "$waited" >&2
    sleep 2; waited=$((waited + 2))
  done
}
rift_turn_slot_release() { { exec 8>&-; } 2>/dev/null; RIFT_TURN_SLOT=0; }   # the redirect is scoped: `exec` alone would silence the runner's stderr for good

# rift_no_quota_since <ms> -> exit 0 when the events say that no exit has
#   free quota, as far as a heal that began at <ms> could learn it: since then
#   a heal of this engine ended on the wall's verdict (its own, or the one a
#   waiter did not repeat); or ended for another reason while the app's own
#   exit search had found no healthy exit (the heal's wait saw that and wrote
#   rotation.stalled, or the app's log says so now). Only what was written
#   since <ms> counts: the events file is shared, and a failure from an
#   earlier run or an earlier window must not put a turn to sleep for an hour.
#   (Live, run 4: after a bounce the proxy refused every tunnel for the
#   model's host for eight minutes; the probes printed nothing, and the
#   heal's verdict was "other". The app's own search had found nothing
#   either. Bouncing again could not help; waiting for the window could.)
rift_no_quota_since() {
  local since="${1:-0}" learned
  learned="$(python3 -I - "${RIFT_EVENTS_FILE:-${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl}" "$since" <<'EOF_PY'
import json
import sys

newest, verdict, stalled, stalled_ts, bounced_ts = 0, None, False, 0, 0
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if '"heal.failed"' not in line and '"heal.not_repeated"' not in line and '"rotation.stalled"' not in line and '"bounce.done"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict) or not isinstance(event.get("ts"), int) or event["ts"] < int(sys.argv[2]):
                continue
            if event.get("event") == "rotation.stalled":
                if event.get("reason") == "app_search_unhealthy":
                    stalled, stalled_ts = True, max(stalled_ts, event["ts"])
            elif event.get("event") == "bounce.done":
                bounced_ts = max(bounced_ts, event["ts"])   # a bounce relaunches the app: its search starts over
            elif event["ts"] >= newest:
                newest, verdict = event["ts"], str(event.get("verdict", ""))
except (OSError, ValueError):
    pass
if verdict == "wall":
    print("wall")
elif verdict:
    print("failed" + ("+stalled" if stalled and stalled_ts > bounced_ts else ""))
EOF_PY
  )"
  [ -n "$learned" ] || return 1
  [ "$learned" = wall ] && return 0
  # A failure with another verdict: the app's search found nothing (now, or
  # during the heal's own wait)... and the engine's host is not answering
  # through the gateway now, when that can be asked. A tunnel that is open
  # means the engine could reach a provider: retry, do not sleep for an hour.
  case "$learned" in *+stalled) ;; *) rift_app_search_unhealthy || return 1 ;; esac
  [ "$(rift_engine_host_state)" != reachable ] || return 1
  return 0
}

# rift_bounce_overlapped <attempt_start_ms> [own_heal_ms] -> exit 0 when the
#   engine was bounced under the attempt that started at that moment by
#   ANOTHER runner: a heal is in progress now, or one verified from 30 s
#   before the attempt started onwards and after the caller's own last heal
#   (the engine keeps settling for a few seconds after a heal verifies; a
#   bounce the caller asked for itself is not collateral damage).
rift_bounce_overlapped() {
  local since=$(( ${1:-0} - 30000 )) own="${2:-0}" last
  rift_heal_busy && return 0
  last="$(rift_last_heal_verified_ms)"
  [ -n "$last" ] && [ "$last" -ge "$since" ] && [ "$last" -gt $(( own + 1000 )) ]
}

# rift_retry_after_ms <engine events file> [byte_offset] -> the largest
#   retryAfterMs among the free-limit errors recorded from <offset> on, or
#   nothing. The engine's error event for the wall carries it: how long until
#   the free window of the exit in use resets (measured live: 61-74 minutes).
rift_retry_after_ms() {
  python3 -I - "$1" "${2:-0}" <<'PY' 2>/dev/null
import json
import sys

best = None
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        handle.seek(int(sys.argv[2]))
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            error = event.get("error") if isinstance(event, dict) else None
            if isinstance(error, dict) and error.get("type") == "provider.free-limit" \
                    and isinstance(error.get("retryAfterMs"), int):
                best = error["retryAfterMs"] if best is None else max(best, error["retryAfterMs"])
except (OSError, ValueError):
    pass
if best is not None:
    print(best)
PY
}

# rift_last_event_value <event> <key> -> the key's value on the newest event
#   of that name in the events file (a number, true/false or a string), or
#   nothing.
rift_last_event_value() {
  python3 -I - "${RIFT_EVENTS_FILE:-${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl}" "$1" "$2" <<'PY' 2>/dev/null
import json
import sys

name, key, newest, value = sys.argv[2], sys.argv[3], None, None
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        for line in handle:
            if '"' + name + '"' not in line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if isinstance(event, dict) and event.get("event") == name and isinstance(event.get("ts"), int):
                if newest is None or event["ts"] >= newest:
                    newest, value = event["ts"], event.get(key)
except OSError:
    pass
if value is not None:
    print(value if isinstance(value, (int, float, bool, str)) else json.dumps(value))
PY
  return 0
}

# rift_quota_pause_s <engine events file> [byte_offset] [wall_ms] -> seconds to
#   wait for the free window to reset, or nothing when waiting is not the answer.
#   The free tier is a window of about an hour per exit. Once every exit the
#   app can reach is spent, bouncing only costs gateway downtime; the window
#   has to reset. The provider says when (retryAfterMs, counted from the wall
#   hit at wall_ms); the time spent on heals since then is already behind us.
#   A pause is taken only when the reset is at least WAZI_QUOTA_PAUSE_MIN_MS
#   (600000) away at the wall, lasts until then less WAZI_QUOTA_PAUSE_MARGIN_S
#   (60), and is capped at WAZI_QUOTA_PAUSE_MAX_S (5400; 0 disables pausing).
rift_quota_pause_s() {
  local after pause_s since_ms now_ms
  [ "${WAZI_QUOTA_PAUSE_MAX_S:-5400}" -gt 0 ] 2>/dev/null || return 1
  after="$(rift_retry_after_ms "$1" "${2:-0}")"
  [ -n "$after" ] || return 1
  [ "$after" -ge "${WAZI_QUOTA_PAUSE_MIN_MS:-600000}" ] 2>/dev/null || return 1
  since_ms="${3:-}"; now_ms="$(date +%s%3N)"
  [ -n "$since_ms" ] && [ "$since_ms" -le "$now_ms" ] 2>/dev/null || since_ms="$now_ms"
  pause_s=$(( (after - (now_ms - since_ms)) / 1000 - ${WAZI_QUOTA_PAUSE_MARGIN_S:-60} ))
  [ "$pause_s" -gt 0 ] 2>/dev/null || return 1
  [ "$pause_s" -le "${WAZI_QUOTA_PAUSE_MAX_S:-5400}" ] || pause_s="${WAZI_QUOTA_PAUSE_MAX_S:-5400}"
  echo "$pause_s"
}

# rift_app_search_unhealthy -> exit 0 when the app's last exit search ended
#   without a healthy exit. The whole log is read (up to 1 MB): a search
#   writes more than a tail's worth. The app writes its searches to WAZI_APP_LOG:
#   candidate exits with a verdict each, then either "rotation finished" with
#   healthy: true or false, or "egress health rotation fell back to usage
#   reset" (every candidate was burned; the app waits for the usage window and
#   searches again about every five minutes - live, run 4: for over an hour,
#   without one "rotation finished" line). After either of those no rotation
#   comes from the app on its own, so waiting for one is pointless; a bounce
#   (a restart) runs the search again.
rift_app_search_unhealthy() {
  python3 -I - "${WAZI_APP_LOG:-/tmp/wazi-app.log}" <<'PY' 2>/dev/null
import sys

try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as handle:
        handle.seek(0, 2)
        size = handle.tell()
        handle.seek(max(0, size - 1048576))   # the whole log for any real search; a cap only against a runaway file
        tail = handle.read()
except OSError:
    sys.exit(1)
marks = ["[egress] rotation finished", "[egress] candidate", "[egress] usage limit detected",
         "egress health rotation fell back to usage reset"]
last = max(tail.rfind(m) for m in marks)
block = tail[last:]
spent = block.startswith("egress health rotation fell back to usage reset") or (
    block.startswith("[egress] rotation finished") and "healthy: false" in block)
sys.exit(0 if spent else 1)
PY
}

# rift_wait_app_search <max_s> -> waits (10 s polls) while the app's own last
#   exit search found nothing, for at most <max_s>; prints the seconds waited.
#   The app searches again about every five minutes (live, run 4). A call sent
#   in between dies on a tunnel that leads nowhere - it hangs for about 100 s
#   and comes back empty - and costs the turn a retry. Used when a pause for
#   the usage window ends: the window is open, but the app has to find it.
rift_wait_app_search() {
  local max="${1:-0}" waited=0
  [ "$max" -gt 0 ] 2>/dev/null || { echo 0; return 0; }
  while rift_app_search_unhealthy; do
    [ "$waited" -lt "$max" ] || break
    [ "$(rift_engine_host_state)" = reachable ] && break   # the engine can get through: no need to wait for the app's word
    sleep 10; waited=$((waited + 10))
  done
  echo "$waited"
}

rift_int() {
  case "$1" in
    ''|*[!0-9]*) printf '%s\n' "$2" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# --- Events ----------------------------------------------------------------------
# emit_event <name> [key=value ...] [key:=number ...]
#   One JSON object per line in the schema of docs/events.md, written by
#   rift_emit (rift_events.sh). `key:=<number>` is written unquoted, every
#   other value as a string. Observability only: it never fails the caller.
#
#   SECURITY: egress.json holds a loopback proxy URL with a password. NEVER
#   pass raw values from that file (proxyUrl, the gateway URL); only transport,
#   exit_ip and counts. rift_emit redacts credential-shaped fields as a last
#   line of defence, so one slip cannot leak a secret into the event stream.
emit_event() {
  rift_emit "$@"
  return 0
}

# rift_last_event_epoch <event...>
#   Prints the epoch second of the newest event with any of the given names in
#   the events file, or nothing when there is none. Lets a run learn about a
#   heal or rotation an EARLIER process performed (e.g. the start step's bounce).
rift_last_event_epoch() {
  python3 - "${RIFT_EVENTS_FILE:-${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl}" "$@" <<'PY' 2>/dev/null || true
import json
import sys

path, names = sys.argv[1], set(sys.argv[2:])
newest = None
try:
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if not isinstance(event, dict):
                continue
            stamp = event.get("ts")
            if event.get("event") in names and isinstance(stamp, (int, float)):
                newest = stamp if newest is None else max(newest, stamp)
except OSError:
    pass
if newest is not None:
    print(int(newest // 1000))
PY
  return 0
}


# --- Egress state readers -----------------------------------------------------------
# The app's egress.json is the ground truth for egress state. Every reader goes
# through egress_read so one override (EGRESS_JSON) moves all of them. Only the
# non-secret fields are ever read: routing, autoRotate, gatewayPort, rotations[],
# history[], active.transport and active.ip. The password-bearing proxyUrl in
# `active` is never touched.
egress_read() {
  # egress_read <mode> with mode one of:
  #   count      number of entries in rotations[] (-1 when unreadable)
  #   last       newest entry of rotations[] ("" when none or unreadable)
  #   ip         active.ip ("" when unset or unreadable)
  #   transport  active.transport ("" when unset or unreadable)
  #   routing    yes | no
  #   port       gatewayPort ("" when unset or unreadable)
  #   exits      unique exit IPs from history[] then active.ip; "direct" when none
  #   summary    one-line human summary (what egress_summary prints)
  #   state      "<count>|<last>|<ip>|<transport>" for the rotation poll loop
  python3 - "${EGRESS_JSON:-$HOME/.config/ai.wazicode.desktop/egress/egress.json}" "$1" <<'PY'
import json
import sys

path, mode = sys.argv[1], sys.argv[2]
EMPTY = {"count": "-1", "last": "", "ip": "", "transport": "", "routing": "no",
         "port": "", "exits": "unknown", "state": "-1|||"}
try:
    with open(path) as handle:
        state = json.load(handle)
    rotations = state.get("rotations") or []
    active = state.get("active") or {}
    if mode == "count":
        print(len(rotations))
    elif mode == "last":
        print(rotations[-1] if rotations else "")
    elif mode == "ip":
        print(active.get("ip") or "")
    elif mode == "transport":
        print(active.get("transport") or "")
    elif mode == "routing":
        print("yes" if state.get("routing") else "no")
    elif mode == "port":
        port = state.get("gatewayPort")
        print(port if isinstance(port, int) else "")
    elif mode == "exits":
        seen = []
        for item in state.get("history") or []:
            ip = item.get("ip")
            if ip and ip not in seen:
                seen.append(ip)
        ip = active.get("ip")
        if ip and ip not in seen:
            seen.append(ip)
        print(" ".join(seen) if seen else "direct")
    elif mode == "summary":
        print(
            "routing=%s autoRotate=%s rotations=%d active_transport=%s exit_ip=%s"
            % (
                state.get("routing"),
                state.get("autoRotate"),
                len(rotations),
                active.get("transport") or "direct",
                active.get("ip") or "-",
            )
        )
    elif mode == "state":
        print("%d|%s|%s|%s" % (len(rotations), rotations[-1] if rotations else "",
                               active.get("ip") or "", active.get("transport") or ""))
except Exception as exc:
    if mode == "summary":
        print("egress state unreadable: %s" % exc)
    else:
        print(EMPTY.get(mode, ""))
sys.exit(0)
PY
}

egress_rotations() { egress_read count; }
egress_last_rotation() { egress_read last; }
egress_exit_ip() { egress_read ip; }
egress_transport() { egress_read transport; }
egress_gateway_port() { egress_read port; }
egress_exits() { egress_read exits; }
egress_summary() { egress_read summary; }
egress_routing_on() { [ "$(egress_read routing)" = "yes" ]; }

# A rotation "marker": changes whenever rotations[] grows or gets a newer last
# entry (the list is a rolling window of roughly the last hour, so its LENGTH
# can fall; its newest entry can only move forward). Lets a caller notice a
# rotation that happened while a call was running.
egress_rotation_marker() {
  local fields
  fields="$(egress_read state)"
  echo "${fields%%|*}|$(echo "$fields" | cut -d'|' -f2)"
}

# rift_note_rotation <state_before> <unit> <seq> <attempt>
#   The app's own watchdog can rotate while a call or turn is running, with no
#   heal involved. Compare the egress "state" line captured before the unit ran
#   (egress_read state) with the current one; on a rotation (rotations[] grew,
#   or its newest entry moved, or the active exit changed) emit rotation.detected
#   so the run's events show why the next seconds may be unsettled.
rift_note_rotation() {
  local before="$1" unit="$2" seq="$3" attempt="$4" after
  local c_before c_after l_before l_after ip_before ip_after
  after="$(egress_read state)"
  c_before="$(printf '%s' "$before" | cut -d'|' -f1)"; c_after="$(printf '%s' "$after" | cut -d'|' -f1)"
  l_before="$(printf '%s' "$before" | cut -d'|' -f2)"; l_after="$(printf '%s' "$after" | cut -d'|' -f2)"
  ip_before="$(printf '%s' "$before" | cut -d'|' -f3)"; ip_after="$(printf '%s' "$after" | cut -d'|' -f3)"
  if [ "$c_after" -gt "$c_before" ] 2>/dev/null \
     || { [ -n "$l_after" ] && [ -n "$l_before" ] && [ "$l_after" != "$l_before" ]; } \
     || { [ -n "$ip_after" ] && [ -n "$ip_before" ] && [ "$ip_after" != "$ip_before" ]; }; then
    emit_event rotation.detected "source=during_${unit}" "seq:=$seq" "attempt:=$attempt" \
      "count_before:=$c_before" "count_after:=$c_after" "exit_ip=$ip_after" \
      "transport=$(printf '%s' "$after" | cut -d'|' -f4)"
  fi
  return 0
}

# --- One attached engine call --------------------------------------------------
run_opencode_live() {
  local model="$1"
  local budget_minutes="$2"
  local prompt_file="$3"
  local event_log="$4"
  local error_log="$5"

  # Wazi engine (OpenCode v3) notes:
  # - Every invocation attaches to the background service the Wazi desktop
  #   app owns (start_wazi_app.sh launched it; discovery via
  #   ~/.local/state/opencode/service.json). The app's egress gateway rides
  #   the engine traffic behind a probe-verified WARP exit and its watchdog
  #   rotates to a fresh exit whenever the free-tier window is exhausted —
  #   no per-call proxy wiring here (the app owns egress, not the runner).
  # - `--auto/--archived/--format json/--model provider/model#variant` are
  #   all v3-compatible.
  # - stdin is </dev/null: the v3 CLI polls stdin for piped input whenever no
  #   TTY is attached and would block forever on an open, never-EOF pipe.
  # - Output is captured to FILES, not pipes: the background service is a
  #   grandchild process, and a piped capture can block on EOF forever after
  #   a budget-timeout kill. File capture keeps budget-kill semantics intact.
  local raw_out="/tmp/.oc-raw-$$.jsonl"
  local raw_err="/tmp/.oc-raw-$$.stderr"
  timeout --signal=TERM --kill-after=60s "${budget_minutes}m" \
    "$OC_BIN" run --auto --archived --format json \
    --model "$model" \
    "$(cat "$prompt_file")" \
    </dev/null >"$raw_out" 2>"$raw_err"
  local rc=$?
  cat "$raw_out" >> "$event_log"
  cat "$raw_err" >> "$error_log"
  # Post-run filtered tail (the process tree has exited, so no live pipe is
  # involved). Full JSONL + stderr still land in the uploaded artifacts.
  tail -n 200 "$raw_out" | python3 -u -c '
import json
import sys

for line in sys.stdin:
    value = line.strip()
    if not value:
        continue
    try:
        event = json.loads(value)
    except json.JSONDecodeError:
        print(value[:400], flush=True)
        continue
    kind = event.get("type") or event.get("event") or "event"
    if kind in {"tool_use", "tool_call", "tool", "step_start", "step_finish", "error"}:
        name = event.get("name") or event.get("tool") or ""
        message = event.get("message") or event.get("error") or ""
        print(f"[opencode:{kind}] {name} {str(message)[:200]}".strip(), flush=True)
    elif kind in {"text", "message", "assistant"}:
        text = event.get("text") or event.get("content") or ""
        if text:
            print(str(text)[:400], flush=True)
    else:
        print(f"[opencode:{kind}] {value[:240]}", flush=True)
' || true
  rm -f "$raw_out" "$raw_err"
  return "$rc"
}

# Heal the app-managed egress after a free-limit hit: the Wazi desktop app's
# own watchdog rotates to a fresh probe-verified WARP exit (its usage
# auto-reset scans the engine log every 2s); this helper waits for that
# rotation, bounces the app so the engine re-binds through the new exit, and
# verifies a live probe (start_wazi_app.sh heal, up to WAZI_HEAL_PASSES
# bounce+probe passes). Returns 1 (caller falls back to the model-rotation
# path) when the heal cannot be completed — never fatal.
#
#   $1 (optional)  cap on the rotation wait in seconds. Use it when the heal is
#                  really a bounce after a NON-quota failure: no rotation is
#                  coming, so do not sit out the full WAZI_ROTATION_WAIT_S.
# The caller may export WAZI_BURNED_EXIT_IP (the exit IP the failed unit used);
# when the active exit already differs, the rotation wait is skipped.
factory_wazi_app_heal() {
  if [ ! -f .github/scripts/start_wazi_app.sh ]; then
    return 1
  fi
  local rotation_wait_s="${1:-}" healed
  if [ -n "$rotation_wait_s" ]; then
    WAZI_ROTATION_WAIT_S="$rotation_wait_s" \
      bash .github/scripts/start_wazi_app.sh heal 2>&1
  else
    bash .github/scripts/start_wazi_app.sh heal 2>&1
  fi
  healed=$?
  if [ "$healed" -ne 0 ]; then
    echo "::warning::Wazi app egress heal did not verify; falling back to model rotation." >&2
    return 1
  fi
  echo "::notice::Wazi app healed: engine re-bound behind a fresh verified exit (per-IP free-tier window reset)."
  return 0
}

# Detect a fast-fail rate-limit (bare 429 / the free-tier wall) from the
# OpenCode JSONL event log and stderr log. $1 = event log, $2 = stderr log,
# $3 = elapsed seconds, $4 = max elapsed for a "fast" fail.
opencode_hit_rate_limit() {
  local event_log="$1" stderr_log="$2" elapsed="$3" max_elapsed="$4"
  [ "$elapsed" -lt "$max_elapsed" ] || return 1
  [ -f "$event_log" ] || [ -f "$stderr_log" ] || return 1
  { cat "$event_log" 2>/dev/null || true; cat "$stderr_log" 2>/dev/null || true; } \
    | grep -qiE -- "$FREE_LIMIT_STRONG_RE|$RATE_LIMIT_WEAK_RE" 2>/dev/null
}

# --- Artifact / log helpers ----------------------------------------------------
prune_artifacts() {
  local prefix="$1"
  local keep_existing="${2:-2}"
  local repository="${GITHUB_REPOSITORY:-}"
  if [ -z "$repository" ] || ! command -v gh >/dev/null 2>&1; then
    echo "::warning::Cannot prune artifacts: repository context or gh CLI is unavailable."
    return 0
  fi
  local artifact_data
  if ! artifact_data="$(gh api "repos/${repository}/actions/artifacts?per_page=100")"; then
    echo "::warning::Unable to list workflow artifacts for pruning."
    return 0
  fi
  local stale_ids
  stale_ids="$(python3 -c '
import json
import sys

prefix = sys.argv[1]
keep = int(sys.argv[2])
items = json.load(sys.stdin).get("artifacts", [])
items = sorted(
    (item for item in items if item.get("name", "").startswith(prefix)),
    key=lambda item: item.get("created_at", ""),
    reverse=True,
)
for item in items[keep:]:
    print(item["id"])
' "$prefix" "$keep_existing" <<< "$artifact_data")" || {
    echo "::warning::Unable to parse workflow artifact inventory."
    return 0
  }
  while IFS= read -r artifact_id; do
    [ -n "$artifact_id" ] || continue
    if ! gh api --method DELETE "repos/${repository}/actions/artifacts/${artifact_id}" >/dev/null; then
      echo "::warning::Could not delete old artifact ${artifact_id}."
    fi
  done <<< "$stale_ids"
}

package_logs() {
  local artifact_path="$1"
  shift
  local -a existing_files=()
  local path
  mkdir -p "$(dirname "$artifact_path")"
  for path in "$@"; do
    if [ -f "$path" ]; then
      existing_files+=("$path")
    fi
  done
  if [ "${#existing_files[@]}" -eq 0 ]; then
    echo "No run logs exist to package at ${artifact_path}." >&2
    return 1
  fi
  tar -czf "$artifact_path" -- "${existing_files[@]}"
}

append_step_summary() {
  local heading="$1"
  local result="$2"
  local branch="$3"
  local detail="$4"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '## %s\n\n' "$heading"
      printf '| Result | Branch | Detail |\n|---|---|---|\n'
      printf '| %s | `%s` | %s |\n' "$result" "$branch" "$detail"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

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

# --- Quota / rate-limit pattern table -------------------------------------------
# ONE table, used by every script (start_wazi_app.sh, wazi_quota_smoke.sh,
# run_agent_task.sh and this library). Matching is case-insensitive.
#
# STRONG patterns are the provider's own free-tier wall messages. Any hit means
# the per-IP window is exhausted: the unit (call, turn or probe) gets verdict 2
# and the app is asked to heal (rotate + bounce).
#
# WEAK is a bare HTTP 429 anywhere in the output, not part of a longer number.
# A lone 429 is also what a momentary per-second rate limit looks like, so on
# its own it NEVER triggers a heal: the unit is simply retried. Only a second
# consecutive bare-429 verdict on the SAME unit (RIFT_RATE_LIMIT_STREAK) is
# treated as the wall.
FREE_LIMIT_STRONG_RE='free usage limit|provider\.free-limit|FreeUsageLimitError|free usage reached|usage limit reached|daily free limit|free limit reached|quota exhausted'
RATE_LIMIT_WEAK_RE='(^|[^0-9])429([^0-9]|$)'
RIFT_RATE_LIMIT_STREAK="${RIFT_RATE_LIMIT_STREAK:-2}"

# classify_output <file...>  ->  prints exactly one of free_limit | rate_limit | other
# Scans the files for the table above. A STRONG hit anywhere wins over a bare
# 429 in any file, whatever the file order. Missing files are skipped.
classify_output() {
  local file
  [ "$#" -gt 0 ] || { echo other; return 0; }
  for file in "$@"; do
    [ -f "$file" ] || continue
    if grep -qiE -- "$FREE_LIMIT_STRONG_RE" "$file" 2>/dev/null; then
      echo free_limit
      return 0
    fi
  done
  for file in "$@"; do
    [ -f "$file" ] || continue
    if grep -qiE -- "$RATE_LIMIT_WEAK_RE" "$file" 2>/dev/null; then
      echo rate_limit
      return 0
    fi
  done
  echo other
  return 0
}

# rift_apply_rate_limit_streak <verdict> <streak>  ->  prints "<verdict> <streak> <promoted>"
#   Applies the bare-429 rule to ONE unit's verdict. Verdict 4 (a bare 429)
#   increments the streak; on the RIFT_RATE_LIMIT_STREAK-th consecutive hit
#   the verdict is promoted to 2 (the wall), the streak resets to 0 and
#   <promoted> is 1, so the caller can tell a promoted streak from a wall
#   message. Any other verdict resets the streak. The streak belongs to one
#   unit (call, turn or probe): start it at 0 for each new unit.
rift_apply_rate_limit_streak() {
  local verdict="$1" streak="$2"
  if [ "$verdict" -eq 4 ]; then
    streak=$((streak + 1))
    if [ "$streak" -ge "$RIFT_RATE_LIMIT_STREAK" ]; then
      echo "2 0 1"
      return 0
    fi
  else
    streak=0
  fi
  echo "$verdict $streak 0"
}

# rift_int <value> <default>  ->  prints value when it is a whole number (0
# allowed: "wait 0 s" is a real setting), otherwise the default. Keeps a typo in
# an env var from turning into a sleep/arithmetic error mid-run.
rift_int() {
  case "$1" in
    ''|*[!0-9]*) printf '%s\n' "$2" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# --- Events ----------------------------------------------------------------------
# emit_event <type> [key=value ...] [key:=json ...]
#   Appends {"ts":"<ISO-8601 UTC with milliseconds>","type":<type>,...} to
#   ${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}. `key=value` is always written as
#   a string; `key:=<json>` carries a number, bool or null (e.g. "pass:=2").
#   Observability only: it never fails the caller.
#
#   SECURITY: egress.json holds a loopback proxy URL with a password. NEVER pass
#   raw values from that file (proxyUrl, the gateway URL, the engine URL); only
#   transport, ip and counts. As a last line of defence the writer replaces any
#   field whose key or value looks like a credential with "[redacted]", so one
#   slip cannot leak a secret into the event stream.
emit_event() {
  local type="$1" file="${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}"
  shift
  python3 - "$file" "$type" "$@" <<'PY' 2>/dev/null || true
import datetime
import json
import re
import sys

path, kind = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc)
event = {"ts": now.strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (now.microsecond // 1000),
         "type": kind}
# Field names (compared exactly, case and separators ignored: "proxy_url",
# "proxyUrl" and "Proxy-URL" are all "proxyurl") and value shapes that must
# never reach the event stream.
SECRET_KEYS = {"password", "passwd", "secret", "token", "accesstoken", "refreshtoken",
               "authtoken", "apikey", "authorization", "auth", "proxy", "proxyurl",
               "url", "serviceurl", "gatewayurl", "cookie", "cookies",
               "credential", "credentials"}
SECRET_VALUE_RE = re.compile(r"://[^/\s:@]+:[^/\s@]+@|https?://127\.0\.0\.1", re.I)
for field in sys.argv[3:]:
    key, sep, raw = field.partition("=")
    if not sep or not key:
        continue
    if key.endswith(":"):
        key = key[:-1]
        try:
            value = json.loads(raw)
        except ValueError:
            value = raw
    else:
        value = raw
    if (re.sub(r"[^a-z0-9]", "", key.lower()) in SECRET_KEYS
            or (isinstance(value, str) and SECRET_VALUE_RE.search(value))):
        value = "[redacted]"
    event[key] = value
with open(path, "a", encoding="utf-8") as handle:
    handle.write(json.dumps(event, separators=(",", ":")) + "\n")
PY
  return 0
}

# rift_last_event_epoch <type...>
#   Prints the epoch second of the newest event of any of the given types in the
#   events file, or nothing when there is none. Lets a run learn about a heal or
#   rotation an EARLIER process performed (e.g. the start step's bounce).
rift_last_event_epoch() {
  python3 - "${RIFT_EVENTS_FILE:-/tmp/rift-events.jsonl}" "$@" <<'PY' 2>/dev/null || true
import datetime
import json
import sys

path, kinds = sys.argv[1], set(sys.argv[2:])
newest = None
try:
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            stamp = event.get("ts") if isinstance(event, dict) else None
            if event.get("type") in kinds and isinstance(stamp, str):
                if newest is None or stamp > newest:
                    newest = stamp
except OSError:
    pass
if newest is None:
    sys.exit(0)
try:
    moment = datetime.datetime.strptime(newest, "%Y-%m-%dT%H:%M:%S.%fZ")
except ValueError:
    sys.exit(0)
print(int(moment.replace(tzinfo=datetime.timezone.utc).timestamp()))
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

# rift_in_grace <epoch> <grace_s>  ->  exit 0 when epoch is set and not older than grace_s.
rift_in_grace() {
  local stamp="${1:-}" grace="$2" now
  [ -n "$stamp" ] || return 1
  case "$stamp" in ''|*[!0-9]*) return 1 ;; esac
  now="$(date +%s)"
  [ $((now - stamp)) -le "$grace" ]
}

# rift_note_rotation <state_before> <unit> <seq> <attempt>
#   The app's own watchdog can rotate while a call or turn is running, with no
#   heal involved. Compare the egress "state" line captured before the unit ran
#   (egress_read state) with the current one; on a rotation (rotations[] grew,
#   or its newest entry moved, or the active IP changed) set LAST_ROTATION_TS to
#   now, which opens the post-rotation grace window (F2), and emit the event.
#   The caller must initialise LAST_ROTATION_TS ("" when unknown).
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
    LAST_ROTATION_TS="$(date +%s)"
    emit_event rotation_detected "source=during_${unit}" "seq:=$seq" "attempt:=$attempt" \
      "count_before:=$c_before" "count_after:=$c_after" "ip=$ip_after" \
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

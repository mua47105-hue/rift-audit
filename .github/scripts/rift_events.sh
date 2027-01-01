#!/usr/bin/env bash
# RIFT events — one JSON object per line, appended to $RIFT_EVENTS_FILE.
#
# Sourced by the lifecycle scripts (start_wazi_app.sh, wazi_quota_smoke.sh,
# rift_doctor.sh). It prints nothing and fails silently, so a script's own text
# output stays byte for byte what the template printed. The file defaults to
# events.jsonl beside the smoke's call files, so the upstream workflow's
# artifact upload carries it without a workflow change.
#
#   rift_emit <event> [key=value ...] [key:=number ...]
#
# Values that look like numbers are written unquoted; everything else is a
# JSON string with backslashes, quotes, tabs and newlines escaped. `key:=v`
# forces v to be written as JSON (a number, true, false or null), so a count
# that happens to be "0" or a negative number keeps its type. Field names
# and event names are fixed tokens from docs/events.md, never free text.
#
# Env: RIFT_EVENTS_FILE (default ${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl).
#
# Redaction is the last line of defence: a field whose name says it is a
# credential, or whose value is a URL with a password in it (the loopback
# proxy URL in egress.json carries one), is written as "[redacted]". Callers
# must still never pass such a value: only transport, exit_ip and counts
# leave the egress state.

RIFT_RUN_DIR="${RIFT_RUN_DIR:-/tmp/wazi-smoke}"
RIFT_EVENTS_FILE="${RIFT_EVENTS_FILE:-$RIFT_RUN_DIR/events.jsonl}"

rift_emit() {
  local event="$1"; shift
  [ -n "${RIFT_EVENTS_FILE:-}" ] || return 0
  local dir; dir="$(dirname -- "$RIFT_EVENTS_FILE")"
  mkdir -p "$dir" 2>/dev/null || return 0
  # The caller may pass ts:=<ms> to stamp the event with the reading it used
  # for a duration in the same event, so the two cannot disagree (on a slow
  # machine each reading costs a few hundred milliseconds).
  local ts; ts="$(date +%s%3N 2>/dev/null)" || return 0
  local kv0
  for kv0 in "$@"; do
    case "$kv0" in ts:=*) ts="${kv0#ts:=}" ;; esac
  done
  [[ "$ts" =~ ^[1-9][0-9]*$ ]] || ts="$(date +%s%3N)"   # a millisecond timestamp; "0" would not be one
  local json="{\"ts\":${ts},\"event\":\"${event}\""
  local kv k v
  for kv in "$@"; do
    case "$kv" in ts:=*) continue ;; esac   # consumed above as the event's own timestamp
    if [[ "$kv" == *:=* ]]; then
      k="${kv%%:*}"; v="${kv#*:=}"
      if [[ "$v" =~ ^-?(0|[1-9][0-9]*)([.][0-9]+)?([eE][+-]?[0-9]+)?$ || "$v" == true || "$v" == false || "$v" == null ]]; then
        # key:=value forces a JSON literal. Something like an HTTP code "000"
        # is not a JSON number and is written below as the string it is.
        json="${json},\"${k}\":${v}"
        continue
      fi
    else
      k="${kv%%=*}"; v="${kv#*=}"
    fi
    local key_norm="${k,,}"; key_norm="${key_norm//[^a-z0-9]/}"
    case "$key_norm" in
      password|passwd|secret|token|accesstoken|refreshtoken|authtoken|apikey|authorization|cookie|cookies|credential|credentials|proxy|proxyurl)
        v="[redacted]" ;;
    esac
    if [[ "$v" =~ ://[^/[:space:]]:[^/[:space:]]@ ]]; then v="[redacted]"; fi
    v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; v="${v//$'\t'/ }"; v="${v//$'\n'/ }"
    if [[ "$v" =~ ^(-?[1-9][0-9]*|0)([.][0-9]+)?$ ]]; then
      json="${json},\"${k}\":${v}"
    else
      json="${json},\"${k}\":\"${v}\""
    fi
  done
  printf '%s}\n' "$json" >> "$RIFT_EVENTS_FILE" 2>/dev/null || true
}

# Seconds between two millisecond timestamps, to one decimal.
# Never negative: on a cloud VM the clock can step back between two readings
# (seen on a GitHub runner: a probe that took -0.7 s).
rift_ms_diff_s() { python3 -c 'import sys; print(round(max(0, int(sys.argv[2]) - int(sys.argv[1])) / 1000, 1))' "$1" "$2" 2>/dev/null || echo 0; }

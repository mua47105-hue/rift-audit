#!/usr/bin/env bash
# RIFT events — one JSON object per line, appended to $RIFT_EVENTS_FILE.
#
# Sourced by the lifecycle scripts (start_wazi_app.sh, wazi_quota_smoke.sh,
# rift_doctor.sh). It prints nothing and fails silently, so a script's own text
# output stays byte for byte what the template printed. The file defaults to
# events.jsonl beside the smoke's call files, so the upstream workflow's
# artifact upload carries it without a workflow change.
#
#   rift_emit <event> [key=value ...]
#
# Values that look like numbers are written unquoted; everything else is a
# JSON string with backslashes, quotes, tabs and newlines escaped. Field names
# and event names are fixed tokens from docs/events.md, never free text.
#
# Env: RIFT_EVENTS_FILE (default ${RIFT_RUN_DIR:-/tmp/wazi-smoke}/events.jsonl).

RIFT_RUN_DIR="${RIFT_RUN_DIR:-/tmp/wazi-smoke}"
RIFT_EVENTS_FILE="${RIFT_EVENTS_FILE:-$RIFT_RUN_DIR/events.jsonl}"

rift_emit() {
  local event="$1"; shift
  [ -n "${RIFT_EVENTS_FILE:-}" ] || return 0
  local dir; dir="$(dirname -- "$RIFT_EVENTS_FILE")"
  mkdir -p "$dir" 2>/dev/null || return 0
  local ts; ts="$(date +%s%3N 2>/dev/null)" || return 0
  local json="{\"ts\":${ts},\"event\":\"${event}\""
  local kv k v
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"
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
rift_ms_diff_s() { python3 -c 'import sys; print(round((int(sys.argv[2]) - int(sys.argv[1])) / 1000, 1))' "$1" "$2" 2>/dev/null || echo 0; }

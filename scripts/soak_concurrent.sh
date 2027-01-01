#!/usr/bin/env bash
# soak_concurrent.sh — many real coding tasks at once, through the quota runtime.
#
# The owner's scenario: "five to ten sub-agents at the same time", so the free
# quota runs out quickly and the automatic heal has to work under contention.
# Each worker is one run_agent_task.sh process (the factory's own runner) with
# a small, real coding task of its own, in its own directory. All workers share
# one events file, so the run can be read back as one timeline.
#
# Usage: bash scripts/soak_concurrent.sh <workers> <turns> <outdir> [model]
# Env:   WAZI_HOME (where the Wazi app is installed), and everything the runner
#        and the lifecycle scripts read.
#
# Exit 0 when every worker finished with PASS. The evidence is in <outdir>:
# events.jsonl, w<N>.log, w<N>/summary.txt and summary.txt at the top.

set -uo pipefail

WORKERS="${1:-8}"
TURNS="${2:-3}"
OUT="${3:-/tmp/rift-soak/run-$(date +%H%M%S)}"
MODEL="${4:-opencode/deepseek-v4.1-flash-free#high}"
mkdir -p "$OUT"
ROOT="$(git rev-parse --show-toplevel)" || exit 2
# The workers run a snapshot of the committed scripts, not this working tree.
# bash reads a script as it runs: editing a runner while a soak is in flight
# changes what it executes once its loop ends (live, run 4: a worker answered
# all six turns and then died before its summary on a half-read line).
CODE="$OUT/code"
rm -rf "$CODE"; mkdir -p "$CODE"
git archive HEAD .github scripts | tar -x -C "$CODE" || { echo "soak: cannot snapshot HEAD" >&2; exit 2; }
CODE_SHA="$(git rev-parse --short HEAD)"
if [ -n "$(git status --porcelain -- .github scripts)" ]; then
  echo "soak: WARNING: uncommitted changes under .github/ or scripts/ are NOT what runs; the soak runs commit ${CODE_SHA}" | tee -a "$OUT/soak.log"
fi
EVENTS="$OUT/events.jsonl"
: > "$EVENTS"

TASKS=(
  "a command-line CSV cleaner that drops empty rows, trims whitespace and prints how many rows it removed"
  "a command-line tool that pretty-prints JSON files and sorts object keys, with sensible errors on bad input"
  "a Markdown table generator that turns a list of rows into an aligned table with a header separator"
  "a password strength checker library that scores length, character classes and common words"
  "a word and line counter that reports the ten most frequent words, ignoring punctuation"
  "a unit converter for length, mass and temperature with a registry of units that is easy to extend"
  "a tiny in-memory todo list with add, complete and list commands, saved to a JSON file"
  "a timer utility that formats durations in a human way (2h 05m 10s) and measures blocks of code"
  "a Roman numeral parser and formatter that validates its input strictly"
  "a dice-rolling expression parser supporting NdM, addition and simple repetition"
)

echo "soak: ${WORKERS} workers x ${TURNS} turns on ${MODEL}; code at commit ${CODE_SHA} (snapshot: ${CODE}); evidence in ${OUT}" | tee "$OUT/soak.log"
START="$(date +%s)"
PIDS=()
for i in $(seq 1 "$WORKERS"); do
  task="${TASKS[$(( (i - 1) % ${#TASKS[@]} ))]}"
  dir="soak/w${i}"
  (
    cd "$CODE" || exit 2
    TASK_PROMPT="Work only inside the directory ${dir}/ (create it). Build ${task}, as a Python 3 module plus unit tests that run with: python3 -m unittest discover -s ${dir} -p 'test_*.py'. Keep a short README.md in that directory. Do not create or modify any file outside ${dir}/." \
    TASK_TURNS="$TURNS" TASK_MODEL="$MODEL" TASK_HEAL_RETRIES=3 \
    TASK_ARTIFACT_DIR="$OUT/w${i}" \
    RIFT_EVENTS_FILE="$EVENTS" RIFT_RUN_DIR="$OUT" \
    bash .github/scripts/run_agent_task.sh > "$OUT/w${i}.log" 2>&1
    echo "$?" > "$OUT/w${i}.rc"
  ) &
  PIDS+=("$!")
  sleep 2   # real sub-agents are dispatched one after another, not in the same millisecond
done

wait

ELAPSED=$(( $(date +%s) - START ))
{
  echo "=== soak summary: ${WORKERS} workers x ${TURNS} turns ==="
  ok_workers=0
  for i in $(seq 1 "$WORKERS"); do
    rc="$(cat "$OUT/w${i}.rc" 2>/dev/null || echo '?')"
    line="$(grep -E '^VERDICT' "$OUT/w${i}/summary.txt" 2>/dev/null | head -1)"
    turns="$(grep -E '^task_turns_ok' "$OUT/w${i}/summary.txt" 2>/dev/null | head -1)"
    [ "$rc" = 0 ] && ok_workers=$((ok_workers + 1))
    echo "worker ${i}: exit ${rc} | ${turns:-no summary} | ${line:-no verdict}"
  done
  echo "workers_passed: ${ok_workers}/${WORKERS}"
  python3 -I - "$EVENTS" <<'PY'
import json, sys
from collections import Counter

counts = Counter()
first = last = None
for line in open(sys.argv[1], encoding="utf-8"):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    counts[e.get("event")] += 1
    ts = e.get("ts")
    if isinstance(ts, int):
        first = ts if first is None else min(first, ts)
        last = ts if last is None else max(last, ts)
print("events: " + ", ".join("%s=%d" % (k, counts[k]) for k in (
    "call", "wall.hit", "heal.begin", "heal.verified", "heal.failed", "bounce.begin", "bounce.done",
    "rotation.observed", "gateway.unhealthy", "call.retry", "call.failed", "run.stopped") if counts[k]))
if first is not None:
    print("event span_s: %.0f" % ((last - first) / 1000))
PY
  echo "elapsed_s: ${ELAPSED}"
} | tee "$OUT/summary.txt"

passed="$(grep -E '^workers_passed' "$OUT/summary.txt" | cut -d/ -f1 | tr -dc 0-9)"
[ "$passed" = "$WORKERS" ]

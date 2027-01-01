#!/usr/bin/env python3
"""Read a soak's events.jsonl back as one timeline.

    python3 scripts/soak_report.py /tmp/rift-soak/run1/events.jsonl [--all]

Prints, per heal: when it began, how long it took, how many passes and
bounces, and — the point of a concurrent run — what happened to the other
workers meanwhile: their calls that failed for a non-quota reason while a
heal was in progress are the cost of bouncing a shared engine.
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import Counter


def load(path: str) -> list[dict]:
    events = []
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            line = line.strip()
            if not line:
                continue
            try:
                event = json.loads(line)
            except ValueError:
                print(f"line {number} is not JSON: {line[:100]}", file=sys.stderr)
                continue
            if isinstance(event, dict) and isinstance(event.get("ts"), int):
                events.append(event)
    events.sort(key=lambda e: e["ts"])
    return events


def fmt_s(ms: float) -> str:
    return f"{ms / 1000:.1f}s"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("events")
    ap.add_argument("--all", action="store_true", help="print every event, not only the timeline")
    args = ap.parse_args()
    events = load(args.events)
    if not events:
        print("no events")
        return 1
    t0 = events[0]["ts"]
    counts = Counter(e["event"] for e in events)

    # Heals: begin -> verified | failed
    heals: list[dict] = []
    open_heal: dict | None = None
    for e in events:
        name = e["event"]
        if name == "heal.begin":
            open_heal = {"begin": e["ts"], "passes": 0, "bounces": 0, "probes": [], "end": None, "outcome": None, "verdict": None}
            heals.append(open_heal)
        elif open_heal is not None and name in ("heal.pass",):
            open_heal["passes"] += 1
        elif open_heal is not None and name == "bounce.begin":
            open_heal["bounces"] += 1
        elif open_heal is not None and name == "probe":
            open_heal["probes"].append(e.get("verdict"))
        elif name in ("heal.verified", "heal.failed"):
            if open_heal is not None and open_heal["end"] is None:
                open_heal["end"] = e["ts"]
                open_heal["outcome"] = name
                open_heal["verdict"] = e.get("verdict")
    heals = [h for h in heals if h["end"] is not None]

    # Overlap: heals whose window intersects another's
    overlaps = 0
    for i, a in enumerate(heals):
        for b in heals[i + 1:]:
            if a["begin"] < b["end"] and b["begin"] < a["end"]:
                overlaps += 1

    # Calls that failed for a non-quota reason while a heal was in progress
    collateral = []
    for e in events:
        if e["event"] == "call" and e.get("verdict") == "other":
            for h in heals:
                if h["begin"] - 2000 <= e["ts"] <= h["end"] + 15000:
                    collateral.append(e)
                    break

    print(f"events: {len(events)} over {fmt_s(events[-1]['ts'] - t0)}")
    print("counts: " + ", ".join(f"{k}={counts[k]}" for k in sorted(counts)))
    print(f"heals: {len(heals)}  (pairs overlapping in time: {overlaps})")
    for n, h in enumerate(heals, 1):
        print(f"  heal {n}: at {fmt_s(h['begin'] - t0)}, took {fmt_s(h['end'] - h['begin'])}, "
              f"passes={h['passes']} bounces={h['bounces']} probes={h['probes']} -> {h['outcome']}"
              + (f" ({h['verdict']})" if h.get("verdict") else ""))
    bounces = counts.get("bounce.begin", 0)
    print(f"bounces in total: {bounces}; wall hits: {counts.get('wall.hit', 0)}")
    print(f"calls that failed for a non-quota reason near a heal: {len(collateral)}")
    for e in collateral[:12]:
        print(f"  at {fmt_s(e['ts'] - t0)}: unit={e.get('unit', 'call')} seq={e.get('seq')} attempt={e.get('attempt')} rc={e.get('rc')} seconds={e.get('seconds')}")
    # Per worker (pid on the runner's events): turns that ended ok / failed,
    # free retries, fresh exits, and the walls it hit.
    by_pid: dict[int, dict] = {}
    for e in events:
        pid = e.get("pid")
        if not isinstance(pid, int):
            continue
        if e["event"] == "run.begin":
            by_pid.setdefault(pid, {"ok": 0, "failed": 0, "walls": 0, "retries": 0, "collateral": 0, "fresh": 0, "stopped": None, "summary": None})
        w = by_pid.get(pid)
        if w is None:
            continue
        name = e["event"]
        if name == "call" and e.get("verdict") == "ok" and e.get("unit") == "turn":
            w["ok"] += 1
        elif name == "call.failed":
            w["failed"] += 1
        elif name == "wall.hit":
            w["walls"] += 1
        elif name == "call.retry":
            w["retries"] += 1
            w["collateral"] += 1 if e.get("collateral") is True else 0
        elif name == "turn.fresh_exit":
            w["fresh"] += 1
        elif name == "run.stopped":
            w["stopped"] = e.get("reason")
        elif name == "run.summary":
            w["summary"] = e
    lost = sum(w["failed"] for w in by_pid.values())
    fresh = sum(w["fresh"] for w in by_pid.values())
    coll = sum(w["collateral"] for w in by_pid.values())
    print(f"workers seen: {len(by_pid)}  turns ok: {sum(w['ok'] for w in by_pid.values())}  turns lost: {lost}  "
          f"free retries after a fresh exit: {fresh}  retries after another runner's bounce: {coll}")
    for pid, w in sorted(by_pid.items(), key=lambda kv: events.index(next(e for e in events if e.get('pid') == kv[0] and e['event'] == 'run.begin'))):
        state = "stopped (" + str(w["stopped"]) + ")" if w["stopped"] else ("finished" if w["summary"] else "running")
        print(f"  pid {pid}: turns ok={w['ok']} lost={w['failed']} walls={w['walls']} retries={w['retries']} "
              f"(collateral {w['collateral']}) fresh exits={w['fresh']}  {state}")
    slot_waits = sorted(e.get("waited_s", 0) for e in events if e["event"] == "turn.slot_taken")
    if slot_waits:
        print(f"turn slots: {len(slot_waits)} taken; {sum(1 for w in slot_waits if w)} after a wait; "
              f"median wait {slot_waits[len(slot_waits) // 2]}s, longest {slot_waits[-1]}s; "
              f"sum of waits {sum(slot_waits)}s")
    pauses = [e for e in events if e["event"] == "run.quota_pause"]
    for e in pauses:
        print(f"QUOTA PAUSE at {fmt_s(e['ts'] - t0)}: unit={e.get('unit')} seq={e.get('seq')} pid={e.get('pid')} "
              f"retry_after_ms={e.get('retry_after_ms')} pause_s={e.get('pause_s')}")
    stalls = [e for e in events if e["event"] == "rotation.stalled"]
    if stalls:
        print(f"rotation waits that stopped because the app's own search had given up: {len(stalls)}")
    stops = [e for e in events if e["event"] == "run.stopped"]
    for e in stops:
        print(f"RUN STOPPED at {fmt_s(e['ts'] - t0)}: {e.get('reason')} at call {e.get('at_call')} consecutive_fails={e.get('consecutive_fails')}")
    summaries = [e for e in events if e["event"] == "run.summary"]
    for n, e in enumerate(summaries, 1):
        print(f"run.summary {n}: ok={e.get('ok')} healed={e.get('healed')} failed={e.get('failed')} of {e.get('calls')} "
              f"in {e.get('elapsed_s')}s stopped={e.get('stopped')} transient_retries={e.get('transient_retries')}")
    if args.all:
        print("--- every event")
        for e in events:
            extra = {k: v for k, v in e.items() if k not in ("ts", "event")}
            print(f"{fmt_s(e['ts'] - t0):>9}  {e['event']:26s} {json.dumps(extra, ensure_ascii=False)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

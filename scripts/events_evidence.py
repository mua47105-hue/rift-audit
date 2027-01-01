#!/usr/bin/env python3
"""Validate a RIFT events.jsonl and read the heals back from it.

The lifecycle scripts write one JSON object per line (docs/events.md). This
tool checks that contract from the file and recomputes what a heal did, so a
heal duration in a report is read from the events rather than derived:

  - every line is a JSON object with an integer `ts` and a known `event`;
  - every event carries exactly the fields docs/events.md lists, with the
    listed type (int, num or str);
  - no value looks like a credential (a URL with a password, a token);
  - each heal that begins ends exactly once, `probes` on the ending event
    equals the number of heal probes between its bounds, `heal.verified` is
    written only when the last of those probes answered, and `seconds` agrees
    with the timestamps to within a second;
  - a `run.summary` adds up (ok + healed + failed == attempted).

Usage
  events_evidence.py <events.jsonl> [--json]
Exit 0 = the file is complete and consistent, 1 = at least one problem, 2 = the
file cannot be read.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

# event -> {field: type}. Every event also has ts (int) and event (str).
SCHEMA: dict[str, dict[str, str]] = {
    "start.begin": {"passes": "int"},
    "app.launch": {"display": "str"},
    "service.alive": {"url": "str", "waited_s": "int"},
    "egress.routing": {"waited_s": "int", "transport": "str", "exit_ip": "str"},
    "gateway.ready": {"port": "int", "waited_s": "int"},
    "gateway.timeout": {"port": "int", "waited_s": "int", "last_code": "int|str"},   # a numeric code is written as a number
    "probe": {"phase": "str", "verdict": "str", "rc": "int", "seconds": "num"},
    "start.ready": {"pass": "int", "seconds": "num", "rotations": "int", "transport": "str", "exit_ip": "str"},
    "start.failed": {"passes": "int", "seconds": "num", "transport": "str", "exit_ip": "str"},
    "rotation.observed": {"from": "int", "to": "int", "waited_s": "int", "transport": "str", "exit_ip": "str"},
    "rotation.timeout": {"waited_s": "int", "transport": "str", "exit_ip": "str"},
    "bounce.begin": {},
    "bounce.done": {"seconds": "num"},
    "heal.begin": {"rotations": "int", "transport": "str", "exit_ip": "str"},
    "heal.verified": {"probes": "int", "seconds": "num", "rotations": "int", "transport": "str", "exit_ip": "str"},
    "heal.failed": {"probes": "int", "verdict": "int|str", "seconds": "num", "rotations": "int", "transport": "str", "exit_ip": "str"},
    "run.begin": {"calls": "int", "model": "str", "rotations": "int", "transport": "str", "exit_ip": "str"},
    "call": {"seq": "int", "attempt": "int", "verdict": "str", "rc": "int", "seconds": "num", "rotations": "int"},
    "call.retry": {"seq": "int", "reason": "str", "settle_s": "int"},
    "call.failed": {"seq": "int", "verdict": "int|str", "consecutive_fails": "int"},
    "wall.hit": {"seq": "int", "rotations": "int", "transport": "str", "exit_ip": "str"},
    "run.stopped": {"reason": "str", "at_call": "int"},
    "run.summary": {"ok": "int", "healed": "int", "failed": "int", "attempted": "int", "calls": "int",
                    "rotations_start": "int", "rotations_end": "int", "elapsed_s": "int", "stopped": "bool|str"},
    "doctor.begin": {"repair": "int", "probe": "int"},
    "doctor.check": {"check": "str", "status": "str", "detail": "str", "repair": "int"},
    "doctor.repair": {"what": "str", "from": "str"},
    "doctor.rechecked": {"checks": "str"},
    "doctor.summary": {"failed": "int", "checks": "int"},
    # The multi-pass heal, the gateway-gated readiness and the cross-process
    # heal lock (docs/events.md, "Heal in detail" and "Several runners").
    "app.stop": {},
    "service.ready": {"waited_s": "int"},
    "service.unhealthy": {"waited_s": "int", "reason": "str"},
    "gateway.unhealthy": {"http_code": "int|str", "waited_s": "int"},
    "gateway.skipped": {"reason": "str"},
    "bounce.failed": {"seconds": "num", "reason": "str"},
    "heal.pass": {"pass": "int", "passes": "int", "rotations": "int", "exit_ip": "str"},
    "heal.bounce_failed": {"pass": "int"},
    "heal.probe_failed": {"pass": "int", "verdict": "int"},
    "heal.lock_taken": {"waited_s": "int"},
    "heal.lock_timeout": {"waited_s": "int"},
    "heal.coalesced": {"waited_ms": "int"},
    "heal.coalesced_probe_failed": {"verdict": "str"},
    "heal.coalesced_declined": {"exit_ip": "str", "burned_ip": "str"},
    "turn.fresh_exit": {"seq": "int", "attempt": "int", "exit_ip": "str", "heal_s": "int", "budget_s": "int"},
    "call.fresh_exit": {"seq": "int", "attempt": "int", "exit_ip": "str", "heal_s": "int", "budget_s": "int"},
    "rotation.wait.begin": {"baseline_count": "int", "wait_s": "int"},
    "rotation.already_done": {"baseline_count": "int", "burned_ip": "str", "exit_ip": "str"},
    "rotation.detected": {"source": "str", "seq": "int", "attempt": "int", "count_before": "int",
                          "count_after": "int", "exit_ip": "str", "transport": "str"},
    "rotation.stalled": {"waited_s": "int", "reason": "str", "exit_ip": "str"},
    "run.quota_pause": {"unit": "str", "seq": "int", "attempt": "int", "retry_after_ms": "int", "pause_s": "int"},
    "run.quota_resume": {"unit": "str", "seq": "int", "paused_s": "int"},
    "turn.slot_taken": {"slot": "int", "waited_s": "int"},
    "heal.not_repeated": {"waited_ms": "int"},
}
# Optional fields: present only on some occurrences.
OPTIONAL: dict[str, dict[str, str]] = {
    "probe": {"out_bytes": "int", "try": "int", "pass": "int"},
    "service.ready": {"source": "str"},
    "gateway.ready": {"http_code": "int|str"},
    "rotation.timeout": {"rotations": "int"},
    "rotation.wait.begin": {"baseline_last": "int", "burned_ip": "str", "exit_ip": "str"},
    "heal.begin": {"pid": "int"}, "heal.pass": {"pid": "int"}, "heal.lock_taken": {"pid": "int"},
    "heal.coalesced": {"pid": "int"}, "heal.coalesced_probe_failed": {"pid": "int"},
    "heal.verified": {"pid": "int", "coalesced": "bool"},
    "heal.failed": {"pid": "int", "passes": "int"},
    "heal.coalesced_declined": {"pid": "int"},
    "call": {"unit": "str", "pid": "int"}, "call.retry": {"unit": "str", "pid": "int", "heal_wait_s": "int", "collateral": "bool"},
    "call.failed": {"unit": "str", "pid": "int", "attempts": "int"},
    "wall.hit": {"unit": "str", "pid": "int"},
    "run.begin": {"unit": "str", "pid": "int", "max_consecutive_failures": "int"},
    "run.stopped": {"unit": "str", "pid": "int", "consecutive_fails": "int"},
    "run.quota_pause": {"pid": "int"}, "run.quota_resume": {"pid": "int", "search_wait_s": "int"},
    "turn.slot_taken": {"pid": "int", "seq": "int", "attempt": "int"}, "heal.not_repeated": {"pid": "int", "verdict": "str"},
    "run.summary": {"unit": "str", "pid": "int", "transient_retries": "int"},
    "turn.fresh_exit": {"pid": "int"}, "call.fresh_exit": {"pid": "int"},
}
CREDENTIAL_RE = re.compile(r"://[^\s/@:]+:[^\s/@]+@|ghp_[A-Za-z0-9]{20,}|github_pat_|-----BEGIN")
HEAL_ENDS = ("heal.verified", "heal.failed")


def _type_ok(value, kind: str) -> bool:
    if kind == "int":
        return isinstance(value, int) and not isinstance(value, bool)
    if kind == "num":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    if kind == "bool":
        return isinstance(value, bool)
    if kind == "int|str":   # the first receipts wrote a verdict code; the scripts now write a word
        return (isinstance(value, int) and not isinstance(value, bool)) or isinstance(value, str)
    if kind == "bool|str":  # the first receipts wrote "yes"/"no"
        return isinstance(value, bool) or isinstance(value, str)
    return isinstance(value, str)


def check_event(line_no: int, obj: object) -> list[str]:
    if not isinstance(obj, dict):
        return [f"line {line_no}: not a JSON object"]
    problems = []
    ts, name = obj.get("ts"), obj.get("event")
    if not isinstance(ts, int) or isinstance(ts, bool):
        problems.append(f"line {line_no}: ts is not an integer")
    if not isinstance(name, str) or name not in SCHEMA:
        return problems + [f"line {line_no}: unknown event {name!r}"]
    required, optional = SCHEMA[name], OPTIONAL.get(name, {})
    allowed = set(required) | set(optional) | {"ts", "event"}
    for key, kind in required.items():
        if key not in obj:
            problems.append(f"line {line_no}: {name} lacks {key}")
        elif not _type_ok(obj[key], kind):
            problems.append(f"line {line_no}: {name}.{key} is not {kind}: {obj[key]!r}")
    for key, kind in optional.items():
        if key in obj and not _type_ok(obj[key], kind):
            problems.append(f"line {line_no}: {name}.{key} is not {kind}: {obj[key]!r}")
    extra = set(obj) - allowed
    if extra:
        problems.append(f"line {line_no}: {name} has fields not in docs/events.md: {sorted(extra)}")
    for key, value in obj.items():
        if isinstance(value, str) and CREDENTIAL_RE.search(value):
            problems.append(f"line {line_no}: {name}.{key} looks like a credential")
    return problems


def load(path: Path) -> tuple[list[dict], list[str]]:
    events: list[dict] = []
    problems: list[str] = []
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        return [], [f"cannot read {path}: {error}"]
    for line_no, line in enumerate(text.splitlines(), start=1):
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError as error:
            problems.append(f"line {line_no}: not JSON ({error.msg})")
            continue
        problems.extend(check_event(line_no, obj))
        events.append(obj if isinstance(obj, dict) else {})
    return events, problems


def heals(events: list[dict]) -> tuple[list[dict], list[str]]:
    """Walk the events and recompute each heal: its probes, its end, its seconds."""
    found: list[dict] = []
    problems: list[str] = []
    open_begin: dict | None = None
    probes: list[dict] = []
    for ev in events:
        name = ev.get("event")
        if name == "heal.begin":
            if open_begin is not None:
                problems.append("a heal.begin follows an unfinished heal.begin")
            open_begin, probes = ev, []
        elif name == "probe" and ev.get("phase") == "heal" and open_begin is not None:
            probes.append(ev)
        elif name in HEAL_ENDS:
            if open_begin is None:
                problems.append(f"{name} without a heal.begin")
                continue
            begin_ts, end_ts = open_begin.get("ts", 0), ev.get("ts", 0)
            expected_seconds = round((end_ts - begin_ts) / 1000, 1)
            verdicts = [p.get("verdict") for p in probes]
            record = {
                "begin_ts": begin_ts, "end": name, "seconds": ev.get("seconds"),
                "probes": ev.get("probes"), "probe_verdicts": verdicts,
                "exit_ip": ev.get("exit_ip"), "transport": ev.get("transport"),
            }
            found.append(record)
            if ev.get("probes") != len(probes):
                problems.append(f"{name} says probes={ev.get('probes')} but {len(probes)} heal probe(s) were logged")
            if name == "heal.verified" and (not probes or verdicts[-1] != "ok"):
                problems.append("heal.verified without a last heal probe that answered")
            if name == "heal.failed" and verdicts and verdicts[-1] == "ok" and ev.get("verdict") in (None, 0, 3):
                problems.append("heal.failed although the last heal probe answered")
            if ev.get("seconds") is None or abs(float(ev["seconds"]) - expected_seconds) > 1.0:   # the events are stamped with the reading behind "seconds"
                problems.append(f"{name}.seconds is {ev.get('seconds')} but the timestamps give {expected_seconds}")
            open_begin, probes = None, []
    if open_begin is not None:
        problems.append("a heal.begin is never ended")
    return found, problems


def summaries(events: list[dict]) -> list[str]:
    problems = []
    for ev in events:
        if ev.get("event") == "run.summary":
            total = ev.get("ok", 0) + ev.get("healed", 0) + ev.get("failed", 0)
            if total != ev.get("attempted"):
                problems.append(f"run.summary adds up to {total} but attempted {ev.get('attempted')}")
    return problems


def recount(path: Path) -> tuple[list[str], list[dict]]:
    events, problems = load(path)
    found, heal_problems = heals(events)
    return problems + heal_problems + summaries(events), found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Validate events.jsonl and read the heals back.")
    parser.add_argument("events", type=Path)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    if not args.events.exists():
        print(f"no events file at {args.events}")
        return 2
    problems, found = recount(args.events)
    if args.json:
        print(json.dumps({"events": str(args.events), "heals": found, "problems": problems}, indent=2))
    else:
        for h in found:
            print(f"heal: {h['end']} in {h['seconds']}s, probes={h['probes']} {h['probe_verdicts']}, exit {h['exit_ip']} ({h['transport']})")
        for p in problems:
            print(f"  - {p}")
        print(f"EVENTS VERDICT: {'PASS' if not problems else 'FAIL'} ({len(found)} heal(s))")
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(main())

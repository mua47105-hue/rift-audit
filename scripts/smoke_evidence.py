#!/usr/bin/env python3
"""Independent recount of a Wazi quota smoke run.

The smoke script (`.github/scripts/wazi_quota_smoke.sh`) prints its own verdict.
This tool trusts none of it: it reads the raw evidence the run left behind and
recomputes the verdict from scratch, with a check at least as strict as the
script's own.

  script   : a call counts as answered when its output CONTAINS "SMOKE-<seq>"
             and does not mention the free-limit wall
  verifier : a call counts as answered when its output, ANSI-stripped, holds a
             WHOLE LINE equal to "SMOKE-<seq>" and does not mention the wall

A whole-line match implies the substring, so anything the verifier passes the
script also passes. The converse is not true, and that gap is the point: a
reply like "SMOKE-1 is my answer" passes the script and fails here.

Verdicts
  PASS        every call 1..N answered, and the script's summary agrees
  FAIL        at least one call did not answer, or the script's summary claims
              something the raw files contradict
  UNVERIFIED  the evidence is incomplete (a missing file, an unreadable
              summary), so no verdict can be drawn; never reported as PASS

Usage
  smoke_evidence.py <smoke-dir> [--json]
Exit code 0 = PASS, 1 = FAIL, 2 = UNVERIFIED, 3 = usage error.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

MARKER_PREFIX = "SMOKE-"
# Same wall markers the smoke script greps for (case-insensitive).
WALL_RE = re.compile(r"free usage limit|provider\.free-limit", re.IGNORECASE)
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
# A per-call output larger than this is truncated before matching, so a runaway
# process can never hang the recount. The relay frame cap in BRIEF.md is 2 MB.
MAX_OUTPUT_BYTES = 2 * 1024 * 1024

SUMMARY_FILE = "summary.txt"
SUMMARY_KEYS = {
    "calls_ok": "calls_ok",
    "healed": "calls_healed_after_rotation",
    "failed": "calls_failed",
    "rotations": "app_rotations_during_run",
    "exit_ips": "exit_ips_seen",
    "elapsed_s": "elapsed_s",
}


class Evidence:
    """The raw evidence of one smoke run, parsed but not yet judged."""

    def __init__(self, calls: int | None, script_failed: int | None,
                 script_verdict: str | None, outputs: dict[int, str | None]):
        self.calls = calls
        self.script_failed = script_failed
        self.script_verdict = script_verdict
        self.outputs = outputs


class Verdict:
    def __init__(self, status: str, unanswered: list[int], reasons: list[str]):
        self.status = status
        self.unanswered = unanswered
        self.reasons = reasons

    def as_dict(self) -> dict:
        return {"status": self.status, "unanswered": self.unanswered, "reasons": self.reasons}


def strip_ansi(text: str) -> str:
    """Remove terminal escape sequences (CSI, OSC) so a coloured marker still matches."""
    return ANSI_RE.sub("", text)


def marker_for(seq: int) -> str:
    return f"{MARKER_PREFIX}{seq}"


def call_answered(text: str | None, seq: int) -> bool:
    """True when `text` holds a whole line equal to this call's marker and no wall marker."""
    if text is None:
        return False
    plain = strip_ansi(text)
    if WALL_RE.search(plain):
        return False
    return any(line.strip() == marker_for(seq) for line in plain.splitlines())


def read_output(path: Path) -> str | None:
    """Read a per-call output, truncated to MAX_OUTPUT_BYTES. None when absent."""
    try:
        with path.open("rb") as handle:
            data = handle.read(MAX_OUTPUT_BYTES)
    except (FileNotFoundError, IsADirectoryError):
        return None
    return data.decode("utf-8", errors="replace")


def parse_summary(text: str) -> tuple[int | None, int | None, str | None]:
    """Return (calls N, calls_failed, VERDICT word) from a summary.txt body."""
    calls = failed = None
    verdict = None
    for line in text.splitlines():
        if line.startswith(SUMMARY_KEYS["calls_ok"] + ":"):
            value = line.split(":", 1)[1].strip()
            if "/" in value:
                try:
                    calls = int(value.split("/", 1)[1])
                except ValueError:
                    calls = None
        elif line.startswith(SUMMARY_KEYS["failed"] + ":"):
            try:
                failed = int(line.split(":", 1)[1].strip())
            except ValueError:
                failed = None
        elif line.startswith("VERDICT:"):
            verdict = line.split(":", 1)[1].strip().split(" ", 1)[0].upper() or None
    return calls, failed, verdict


def load_evidence(smoke_dir: Path) -> tuple[Evidence | None, list[str]]:
    """Read summary.txt and every call_<seq>.out. Returns (None, problems) when unreadable."""
    problems: list[str] = []
    summary_path = smoke_dir / SUMMARY_FILE
    try:
        summary_text = summary_path.read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        return None, [f"{SUMMARY_FILE} unreadable: {error}"]

    calls, failed, script_verdict = parse_summary(summary_text)
    if calls is None or calls < 1:
        problems.append(f"{SUMMARY_FILE} names no whole call count (looked for '{SUMMARY_KEYS['calls_ok']}: ok/N')")
        return None, problems

    outputs: dict[int, str | None] = {}
    for seq in range(1, calls + 1):
        outputs[seq] = read_output(smoke_dir / f"call_{seq}.out")
    return Evidence(calls, failed, script_verdict, outputs), problems


def judge(evidence: Evidence) -> Verdict:
    """Recompute the verdict from the raw per-call outputs, then confront the script's summary."""
    unanswered = [seq for seq in range(1, evidence.calls + 1)
                  if not call_answered(evidence.outputs.get(seq), seq)]
    reasons: list[str] = []

    missing = [seq for seq in unanswered if evidence.outputs.get(seq) is None]
    if missing:
        reasons.append("no output file for call(s) " + ", ".join(map(str, missing)))
        return Verdict("UNVERIFIED", unanswered, reasons)

    if unanswered:
        for seq in unanswered:
            reasons.append(f"call {seq} did not answer with a whole line '{marker_for(seq)}'")
    else:
        reasons.append(f"all {evidence.calls} calls answered with their own marker")

    # Confront the script's own claims with what the raw files say.
    if unanswered and evidence.script_verdict == "PASS":
        reasons.append("summary says PASS but " + ", ".join(map(str, unanswered)) + " did not answer")
    if not unanswered and evidence.script_verdict == "FAIL":
        reasons.append("summary says FAIL but every call answered")
    if evidence.script_failed is not None:
        if evidence.script_failed != len(unanswered) and not missing:
            reasons.append(
                f"summary counts {evidence.script_failed} failed call(s), raw files show {len(unanswered)}")

    status = "PASS" if not unanswered and not any(
        r.startswith("summary") for r in reasons) else "FAIL"
    return Verdict(status, unanswered, reasons)


def recount(smoke_dir: Path) -> tuple[Verdict | None, list[str]]:
    evidence, problems = load_evidence(smoke_dir)
    if evidence is None:
        return None, problems
    return judge(evidence), []


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Independent recount of a Wazi quota smoke run.")
    parser.add_argument("smoke_dir", type=Path, help="folder holding summary.txt and call_<seq>.out")
    parser.add_argument("--json", action="store_true", help="print the verdict as JSON")
    args = parser.parse_args(argv)

    verdict, problems = recount(args.smoke_dir)
    if verdict is None:
        verdict = Verdict("UNVERIFIED", [], problems)

    if args.json:
        print(json.dumps({"smoke_dir": str(args.smoke_dir), **verdict.as_dict()}, indent=2))
    else:
        for reason in verdict.reasons:
            print(f"  - {reason}")
        print(f"EVIDENCE VERDICT: {verdict.status}")

    return {"PASS": 0, "FAIL": 1, "UNVERIFIED": 2}[verdict.status]


if __name__ == "__main__":
    sys.exit(main())

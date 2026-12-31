#!/usr/bin/env python3
"""Independent recount of a Wazi quota smoke run.

The smoke script (`.github/scripts/wazi_quota_smoke.sh`) prints its own verdict.
This tool trusts none of it: it reads the raw evidence the run left behind and
recomputes the verdict from scratch, with checks at least as strict as the
script's own.

  script   : a call counts as answered when its output CONTAINS "SMOKE-<seq>"
             and does not mention the free-limit wall
  verifier : a call counts as answered when its output, ANSI-stripped, holds a
             WHOLE LINE equal to "SMOKE-<seq>" and does not mention the wall

A whole-line match implies the substring, so anything the verifier passes the
script also passes. The converse is not true, and that gap is the point: a
reply like "SMOKE-1 is my answer" passes the script and fails here.

The verifier also confronts the script's summary with the raw files:
  - a summary that does not add up (ok + healed + failed != N, or
    ok + healed != the number of answered calls) is a FAIL;
  - a summary older than any call file belongs to an earlier run, so the
    evidence is UNVERIFIED (live mode only: see --archived);
  - a call count above MAX_CALLS is refused as UNVERIFIED, never looped over;
  - a summary with no verdict word, an unknown one, or an unparsable answered
    count is UNVERIFIED, as is any call file that cannot be read.

What this tool does NOT check: `elapsed_s` in the summary (file mtimes are not
reliable enough to audit a duration), which model answered, or the network.

Verdicts
  PASS        every call 1..N answered, and the script's summary agrees
  FAIL        at least one call did not answer, or the summary contradicts the
              raw files
  UNVERIFIED  the evidence is incomplete or stale (a missing file, an
              unreadable or outdated summary, an absurd call count); never
              reported as PASS

Usage
  smoke_evidence.py <smoke-dir> [--json] [--archived]
Exit code 0 = PASS, 1 = FAIL, 2 = UNVERIFIED, 3 = usage error.

--archived  Skip the summary-age check. Use it only on a copy whose mtimes are
            not the run's (a downloaded artifact, a git checkout), and say so
            when you report the result. Git's content history, not mtimes, is
            the integrity anchor for an archived run.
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
# A summary naming more calls than this is refused rather than looped over. The
# phase-1 hammer is 150 calls; 1,000 leaves room without inviting a hang.
MAX_CALLS = 1000

SUMMARY_FILE = "summary.txt"
KEY_OK = "calls_ok"
KEY_HEALED = "calls_healed_after_rotation"
KEY_FAILED = "calls_failed"


class Evidence:
    """The raw evidence of one smoke run, parsed but not yet judged."""

    def __init__(self, calls: int, script_ok: int | None, script_healed: int | None,
                 script_failed: int | None, script_verdict: str | None,
                 outputs: dict[int, str | None]):
        self.calls = calls
        self.script_ok = script_ok
        self.script_healed = script_healed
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
    """Read a per-call output, truncated to MAX_OUTPUT_BYTES. None when absent or unreadable."""
    try:
        with path.open("rb") as handle:
            data = handle.read(MAX_OUTPUT_BYTES)
    except OSError:  # missing, a directory, permission denied, ...
        return None
    return data.decode("utf-8", errors="replace")


def _int_after(prefix: str, line: str, numerator: bool = False) -> int | None:
    value = line.split(":", 1)[1].strip()
    if numerator and "/" in value:
        value = value.split("/", 1)[0]
    try:
        return int(value)
    except ValueError:
        return None


def parse_summary(text: str) -> tuple[int | None, int | None, int | None, int | None, str | None]:
    """Return (calls N, ok, healed, failed, VERDICT word) from a summary.txt body."""
    calls = ok = healed = failed = None
    verdict = None
    for line in text.splitlines():
        if line.startswith(KEY_OK + ":"):
            value = line.split(":", 1)[1].strip()
            ok = _int_after(KEY_OK, line, numerator=True)
            if "/" in value:
                try:
                    calls = int(value.split("/", 1)[1])
                except ValueError:
                    calls = None
        elif line.startswith(KEY_HEALED + ":"):
            healed = _int_after(KEY_HEALED, line)
        elif line.startswith(KEY_FAILED + ":"):
            failed = _int_after(KEY_FAILED, line)
        elif line.startswith("VERDICT:"):
            verdict = line.split(":", 1)[1].strip().split(" ", 1)[0].upper() or None
    return calls, ok, healed, failed, verdict


def load_evidence(smoke_dir: Path, archived: bool = False) -> tuple[Evidence | None, list[str]]:
    """Read summary.txt and every call_<seq>.out. Returns (None, problems) when unusable."""
    problems: list[str] = []
    summary_path = smoke_dir / SUMMARY_FILE
    try:
        summary_text = summary_path.read_text(encoding="utf-8", errors="replace")
        summary_mtime = summary_path.stat().st_mtime
    except OSError as error:
        return None, [f"{SUMMARY_FILE} unreadable: {error}"]

    calls, ok, healed, failed, script_verdict = parse_summary(summary_text)
    if calls is None or calls < 1:
        problems.append(f"{SUMMARY_FILE} names no whole call count (looked for '{KEY_OK}: ok/N')")
        return None, problems
    if calls > MAX_CALLS:
        problems.append(f"{SUMMARY_FILE} names {calls} calls, above the cap of {MAX_CALLS}; refusing to loop over it")
        return None, problems
    if script_verdict not in ("PASS", "FAIL"):
        problems.append(f"{SUMMARY_FILE} names no verdict or an unknown one ({script_verdict!r}); expected PASS or FAIL")
        return None, problems
    if ok is None:
        problems.append(f"{SUMMARY_FILE} has a {KEY_OK} line whose answered count does not parse")
        return None, problems

    outputs: dict[int, str | None] = {}
    for seq in range(1, calls + 1):
        path = smoke_dir / f"call_{seq}.out"
        outputs[seq] = read_output(path)
        if not archived and outputs[seq] is not None and path.stat().st_mtime > summary_mtime:
            problems.append(
                f"call_{seq}.out is newer than {SUMMARY_FILE}: the summary may belong to an earlier run")
            return None, problems
    return Evidence(calls, ok, healed, failed, script_verdict, outputs), problems


def judge(evidence: Evidence) -> Verdict:
    """Recompute the verdict from the raw per-call outputs, then confront the script's summary."""
    unanswered = [seq for seq in range(1, evidence.calls + 1)
                  if not call_answered(evidence.outputs.get(seq), seq)]
    reasons: list[str] = []

    missing = [seq for seq in unanswered if evidence.outputs.get(seq) is None]
    if missing:
        reasons.append("no readable output file for call(s) " + ", ".join(map(str, missing)))
        return Verdict("UNVERIFIED", unanswered, reasons)

    if unanswered:
        for seq in unanswered:
            reasons.append(f"call {seq} did not answer with a whole line '{marker_for(seq)}'")
    else:
        reasons.append(f"all {evidence.calls} calls answered with their own marker")

    # Confront the script's own claims with what the raw files say.
    summary_wrong = False
    if unanswered and evidence.script_verdict == "PASS":
        reasons.append("summary says PASS but " + ", ".join(map(str, unanswered)) + " did not answer")
        summary_wrong = True
    if not unanswered and evidence.script_verdict == "FAIL":
        reasons.append("summary says FAIL but every call answered")
        summary_wrong = True

    answered = evidence.calls - len(unanswered)
    s_ok, s_healed, s_failed = evidence.script_ok, evidence.script_healed, evidence.script_failed
    if any(v is not None and v < 0 for v in (s_ok, s_healed, s_failed)):
        reasons.append(f"summary has a negative count (ok={s_ok}, healed={s_healed}, failed={s_failed})")
        summary_wrong = True
    if s_failed is not None and s_failed != len(unanswered):
        reasons.append(f"summary counts {s_failed} failed call(s), raw files show {len(unanswered)}")
        summary_wrong = True
    if s_ok is not None and s_healed is not None and s_failed is not None:
        total = s_ok + s_healed + s_failed
        if total != evidence.calls:
            reasons.append(f"summary adds up to {total} calls ({s_ok} ok + {s_healed} healed + "
                           f"{s_failed} failed) but names {evidence.calls}")
            summary_wrong = True
        if s_ok + s_healed != answered:
            reasons.append(f"summary says {s_ok + s_healed} call(s) answered ({s_ok} ok + {s_healed} healed), "
                           f"raw files show {answered}")
            summary_wrong = True
    elif any(v is None for v in (s_ok, s_healed, s_failed)):
        reasons.append("summary lacks ok/healed/failed counts, so its arithmetic was not checked")

    status = "PASS" if not unanswered and not summary_wrong else "FAIL"
    return Verdict(status, unanswered, reasons)


def recount(smoke_dir: Path, archived: bool = False) -> tuple[Verdict | None, list[str]]:
    evidence, problems = load_evidence(smoke_dir, archived)
    if evidence is None:
        return None, problems
    return judge(evidence), []


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Independent recount of a Wazi quota smoke run.")
    parser.add_argument("smoke_dir", type=Path, help="folder holding summary.txt and call_<seq>.out")
    parser.add_argument("--json", action="store_true", help="print the verdict as JSON")
    parser.add_argument("--archived", action="store_true",
                        help="skip the summary-age check (for copies whose mtimes are not the run's)")
    args = parser.parse_args(argv)

    verdict, problems = recount(args.smoke_dir, args.archived)
    if verdict is None:
        verdict = Verdict("UNVERIFIED", [], problems)

    if args.json:
        print(json.dumps({"smoke_dir": str(args.smoke_dir), "archived": args.archived,
                          **verdict.as_dict()}, indent=2))
    else:
        for reason in verdict.reasons:
            print(f"  - {reason}")
        print(f"EVIDENCE VERDICT: {verdict.status}")

    return {"PASS": 0, "FAIL": 1, "UNVERIFIED": 2}[verdict.status]


if __name__ == "__main__":
    sys.exit(main())

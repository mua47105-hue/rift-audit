#!/usr/bin/env python3
"""Seed one real defect per property into throwaway copies and keep the red runs.

For each ledger row this plants a single edit in a `git archive HEAD` copy of
scripts/smoke_evidence.py, runs the row's check there, and writes the failing
output to verify/red/<id>.txt. The project tree is never seeded.

A check that stays green with its defect in place is reported as SURVIVED and
fails this script: that check is testing nothing.

Usage:  python3 -I scripts/seed_red.py
"""
from __future__ import annotations

import io
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHECK = ["python3", "-I", "verify/properties_evidence.py"]

# id -> (what the defect is, old text, new text)
# Note on redundancy: the three arithmetic checks in judge() (failed count, adds-up-to-N,
# ok+healed==answered) imply one another, so disabling any ONE of them alone changes
# nothing observable and the check rightly stays green. Those two edits were tried and
# are recorded here as survivors-by-redundancy, not as gaps.
DEFECTS = {
    "evidence-state": (
        "a fourth verdict status 'OK' instead of PASS",
        '    status = "PASS" if not unanswered and not summary_wrong else "FAIL"',
        '    status = "OK" if not unanswered and not summary_wrong else "FAIL"  # SEEDED',
    ),
    "evidence-transition": (
        "PASS is returned with no reason at all",
        '        reasons.append(f"all {evidence.calls} calls answered with their own marker")',
        '        pass  # SEEDED: no reason on PASS',
    ),
    "evidence-precondition": (
        "the stale-summary guard is removed (an aborted run's old summary is accepted)",
        "        if not archived and outputs[seq] is not None and path.stat().st_mtime > summary_mtime:",
        "        if False:  # SEEDED: stale guard removed",
    ),
    "evidence-precondition-cap": (
        "the call-count cap is removed (an absurd count is looped over)",
        "    if calls > MAX_CALLS:",
        "    if False:  # SEEDED: cap removed",
    ),
    "evidence-postcondition": (
        "the verdict ignores every summary contradiction (status looks only at unanswered calls)",
        '    status = "PASS" if not unanswered and not summary_wrong else "FAIL"',
        '    status = "PASS" if not unanswered else "FAIL"  # SEEDED: summary contradictions ignored',
    ),
    "evidence-invariant": (
        "whole-line marker match weakened to a substring match",
        "    return any(line.strip() == marker_for(seq) for line in plain.splitlines())",
        "    return marker_for(seq) in plain  # SEEDED: substring, not whole line",
    ),
    "evidence-liveness": (
        "judge() raises instead of returning on a missing output file",
        '        return Verdict("UNVERIFIED", unanswered, reasons)',
        '        raise RuntimeError("seeded: judge does not return on missing evidence")',
    ),
}


def archive_to(dest: Path) -> None:
    data = subprocess.run(["git", "archive", "HEAD"], cwd=ROOT, check=True, capture_output=True).stdout
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        tar.extractall(dest, filter="data")


def main() -> int:
    red_dir = ROOT / "verify" / "red"
    red_dir.mkdir(parents=True, exist_ok=True)
    # Control first: the UNSEEDED archive copy must pass. A check that fails on clean
    # code proves nothing, and every "red" below would be a crash, not a catch.
    with tempfile.TemporaryDirectory(prefix="red-control-") as tmp:
        archive_to(Path(tmp))
        control = subprocess.run(CHECK, cwd=tmp, capture_output=True, text=True, timeout=600)
        if control.returncode != 0:
            print("CONTROL FAILED: the unseeded check does not pass on HEAD; refusing to seed.")
            print((control.stdout + control.stderr)[-1500:])
            return 3
        print(f"control: clean copy at HEAD passes ({control.stdout.strip().splitlines()[-1]})")
    # A red is only a catch when the output names a property, not a traceback.
    survived: list[str] = []
    for ident, (what, old, new) in DEFECTS.items():
        with tempfile.TemporaryDirectory(prefix=f"red-{ident}-") as tmp:
            archive_to(Path(tmp))
            target = Path(tmp) / "scripts" / "smoke_evidence.py"
            source = target.read_text()
            if source.count(old) != 1:
                print(f"{ident}: cannot seed, anchor found {source.count(old)} times")
                return 2
            target.write_text(source.replace(old, new))
            proc = subprocess.run(CHECK, cwd=tmp, capture_output=True, text=True, timeout=600)
            out = proc.stdout + proc.stderr
            header = [
                f"# red run for {ident}, seeded by scripts/seed_red.py from {subprocess.run(
                    ['git', 'rev-parse', '--short', 'HEAD'], cwd=ROOT, capture_output=True, text=True
                ).stdout.strip()}",
                f"# defect: {what}",
                f"# command (in a git-archive copy): {' '.join(CHECK)}",
                f"# exit: {proc.returncode}",
                "",
            ]
            if proc.returncode == 0:
                print(f"SURVIVED  {ident}: the check stayed green with '{what}'")
                survived.append(ident)
                continue
            if "Traceback" in out:
                print(f"INVALID   {ident}: the check crashed instead of reporting a violation")
                print(out[-800:])
                return 4
            (red_dir / f"{ident}.txt").write_text("\n".join(header) + out)
            first = next((l.strip() for l in out.splitlines() if l.strip().startswith(("state", "transition", "precondition", "postcondition", "invariant", "liveness")) and ":" in l), "(see file)")
            print(f"red       {ident}: exit {proc.returncode} — {first}")
    if survived:
        print(f"\n{len(survived)} check(s) survived their defect: {', '.join(survived)}")
        return 1
    print(f"\nall {len(DEFECTS)} checks went red on their seeded defect; red files in verify/red/")
    return 0


if __name__ == "__main__":
    sys.exit(main())

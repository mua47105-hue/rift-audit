#!/usr/bin/env python3
"""Tests for scripts/smoke_evidence.py — the independent recount of a smoke run.

Three shapes, as BRIEF.md's proof rules ask:
  control       clean evidence            -> PASS
  planted case  a known flaw in a copy    -> FAIL naming the call
  honest limit  evidence missing          -> UNVERIFIED (never PASS)

Plus the invariant that makes the recount worth having: the verifier is at
least as strict as the smoke script's own substring check, and strictly
stricter on two named traps (a padded reply, a cross-sequence marker).

Run:  python3 -I scripts/test_smoke_evidence.py -v
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import smoke_evidence as se  # noqa: E402

TOOL = HERE / "smoke_evidence.py"


def write_run(folder: Path, calls: int, *, answered: dict[int, bool] | None = None,
              summary_failed: int = 0, summary_verdict: str = "PASS") -> Path:
    """Lay down a synthetic smoke run: summary.txt plus call_<seq>.out for 1..calls."""
    answered = answered or {}
    folder.mkdir(parents=True, exist_ok=True)
    for seq in range(1, calls + 1):
        ok = answered.get(seq, True)
        (folder / f"call_{seq}.out").write_text(f"SMOKE-{seq}\n" if ok else "I cannot help with that.\n")
        (folder / f"call_{seq}.err").write_text("")
    (folder / "summary.txt").write_text(
        "=== Wazi quota smoke summary ===\n"
        f"calls_ok: {calls - summary_failed}/{calls}\n"
        "calls_healed_after_rotation: 0\n"
        f"calls_failed: {summary_failed}\n"
        "app_rotations_during_run: 0 -> 0\n"
        "exit_ips_seen: direct\n"
        "elapsed_s: 12\n"
        f"VERDICT: {summary_verdict} — synthetic.\n"
    )
    return folder


def verdict_of(folder: Path) -> se.Verdict:
    verdict, problems = se.recount(folder)
    if verdict is None:
        return se.Verdict("UNVERIFIED", [], problems)
    return verdict


class Control(unittest.TestCase):
    def test_clean_evidence_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25))
        self.assertEqual(v.status, "PASS")
        self.assertEqual(v.unanswered, [])
        self.assertEqual(len(v.reasons), 1)

    def test_single_call_run_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 1))
        self.assertEqual(v.status, "PASS")

    def test_ansi_coloured_marker_still_answers(self):
        self.assertTrue(se.call_answered("\x1b[32mSMOKE-4\x1b[0m\n", 4))

    def test_trailing_spaces_and_crlf_answer(self):
        self.assertTrue(se.call_answered("SMOKE-4  \r\n", 4))


class PlantedCase(unittest.TestCase):
    def test_one_call_without_marker_fails_and_names_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, answered={7: False}))
        self.assertEqual(v.status, "FAIL")
        self.assertEqual(v.unanswered, [7])
        self.assertTrue(any("call 7" in r for r in v.reasons))
        self.assertTrue(any(r.startswith("summary says PASS") for r in v.reasons))

    def test_empty_output_file_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 3)
            (folder / "call_2.out").write_text("")
            v = verdict_of(folder)
        self.assertEqual(v.status, "FAIL")
        self.assertEqual(v.unanswered, [2])

    def test_wall_marker_in_output_is_not_an_answer(self):
        self.assertFalse(se.call_answered("SMOKE-2\nFree usage limit reached\n", 2))
        self.assertFalse(se.call_answered("error: provider.free-limit\n", 2))

    def test_summary_counts_disagree_with_files(self):
        # summary says 1 failed, files show every call answered: the summary is wrong.
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 5, summary_failed=1, summary_verdict="FAIL")
            v = verdict_of(folder)
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("summary counts 1 failed" in r for r in v.reasons))


class HonestLimit(unittest.TestCase):
    def test_missing_call_file_is_unverified_never_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 25)
            (folder / "call_13.out").unlink()
            v = verdict_of(folder)
        self.assertEqual(v.status, "UNVERIFIED")
        self.assertIn(13, v.unanswered)

    def test_no_summary_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(Path(tmp))
        self.assertEqual(v.status, "UNVERIFIED")

    def test_summary_without_whole_count_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 3)
            (folder / "summary.txt").write_text("calls_ok: ?\nVERDICT: PASS\n")
            v = verdict_of(folder)
        self.assertEqual(v.status, "UNVERIFIED")


class StricterThanTheScript(unittest.TestCase):
    """Invariant: verifier-pass implies script-pass. Two traps where only the verifier catches it."""

    def test_verifier_pass_implies_script_substring(self):
        samples = ["SMOKE-3\n", "\x1b[31mSMOKE-3\x1b[0m", "  SMOKE-3  ", "x\nSMOKE-3\ny"]
        for text in samples:
            with self.subTest(text=text):
                self.assertTrue(se.call_answered(text, 3))
                self.assertIn("SMOKE-3", text)

    def test_trap_padded_reply_passes_script_fails_verifier(self):
        text = "SMOKE-1 is my answer\n"
        self.assertIn("SMOKE-1", text)             # the script's grep -q would accept this
        self.assertFalse(se.call_answered(text, 1))

    def test_trap_cross_sequence_marker_passes_script_fails_verifier(self):
        text = "SMOKE-10\n"                        # grep -q "SMOKE-1" matches inside SMOKE-10
        self.assertIn("SMOKE-1", text)
        self.assertFalse(se.call_answered(text, 1))
        self.assertTrue(se.call_answered(text, 10))


class Liveness(unittest.TestCase):
    def test_matching_a_large_output_returns_promptly(self):
        big = ("filler\n" * 1_000_000) + "SMOKE-9\n"   # ~7 MB in memory
        start = time.monotonic()
        answered = se.call_answered(big, 9)
        elapsed = time.monotonic() - start
        self.assertTrue(answered)
        self.assertLess(elapsed, 5.0)

    def test_read_output_truncates_beyond_the_cap(self):
        # A marker past the 2 MB cap is never read, so a runaway output cannot make a call
        # "answered" by hiding its marker at the end of megabytes of noise.
        with tempfile.TemporaryDirectory() as tmp:
            late = Path(tmp) / "late.out"
            late.write_text("filler\n" * 500_000 + "SMOKE-9\n")
            self.assertFalse(se.call_answered(se.read_output(late), 9))
            early = Path(tmp) / "early.out"
            early.write_text("SMOKE-9\n" + "filler\n" * 500_000)
            self.assertTrue(se.call_answered(se.read_output(early), 9))

    def test_read_output_of_missing_file_is_none(self):
        self.assertIsNone(se.read_output(Path("/nonexistent/call_1.out")))


class CommandLine(unittest.TestCase):
    def run_tool(self, folder: Path) -> tuple[int, str]:
        proc = subprocess.run([sys.executable, "-I", str(TOOL), str(folder), "--json"],
                              capture_output=True, text=True, timeout=60)
        return proc.returncode, proc.stdout

    def test_exit_codes_pass_fail_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            clean = write_run(Path(tmp) / "clean", 4)
            rc, out = self.run_tool(clean)
            self.assertEqual(rc, 0)
            self.assertEqual(json.loads(out)["status"], "PASS")

            planted = write_run(Path(tmp) / "planted", 4, answered={2: False})
            rc, out = self.run_tool(planted)
            self.assertEqual(rc, 1, "a planted unanswered call must exit 1")
            self.assertEqual(json.loads(out)["unanswered"], [2])

            (Path(tmp) / "empty").mkdir()
            rc, out = self.run_tool(Path(tmp) / "empty")
            self.assertEqual(rc, 2)
            self.assertEqual(json.loads(out)["status"], "UNVERIFIED")

    def test_red_on_planted_defect_then_green_when_undone(self):
        """The one thing that must not break, in one place: plant, see red, undo, see green."""
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 25)
            rc, _ = self.run_tool(folder)
            self.assertEqual(rc, 0)
            (folder / "call_25.out").write_text("SMOKE-2\n")   # wrong marker, right prefix
            rc, out = self.run_tool(folder)
            self.assertEqual(rc, 1)
            self.assertIn(25, json.loads(out)["unanswered"])
            (folder / "call_25.out").write_text("SMOKE-25\n")  # undo
            rc, _ = self.run_tool(folder)
            self.assertEqual(rc, 0)


class RealEvidence(unittest.TestCase):
    """When a real smoke run exists on this machine, the recount must agree with its files."""

    def test_real_sandbox_run_when_present(self):
        folder = Path("/tmp/wazi-smoke")
        if not (folder / "summary.txt").exists():
            self.skipTest("no real smoke run on this machine")
        v = verdict_of(folder)
        print(f"\n  real run: {v.status} unanswered={v.unanswered}")
        self.assertIn(v.status, {"PASS", "FAIL"})


if __name__ == "__main__":
    unittest.main(verbosity=2)

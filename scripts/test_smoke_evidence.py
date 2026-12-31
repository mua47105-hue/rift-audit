#!/usr/bin/env python3
"""Tests for scripts/smoke_evidence.py — the independent recount of a smoke run.

Three shapes, as BRIEF.md's proof rules ask:
  control       clean evidence            -> PASS
  planted case  a known flaw in a copy    -> FAIL naming the call
  honest limit  evidence missing or stale -> UNVERIFIED (never PASS)

Plus the invariant that makes the recount worth having: the verifier is at
least as strict as the smoke script's own substring check, and strictly
stricter on two named traps (a padded reply, a cross-sequence marker).

Round-1 review added three hostile shapes, each kept as a test:
  a stale summary beside newer call files (an aborted run)   -> UNVERIFIED
  a summary whose counts do not add up                       -> FAIL
  a summary naming an absurd number of calls                 -> UNVERIFIED, fast

Run:  python3 -I scripts/test_smoke_evidence.py -v
"""
from __future__ import annotations

import json
import os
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
RECEIPTS = HERE.parent / "receipts" / "phase-0" / "sandbox"


def write_run(folder: Path, calls: int, *, answered: dict[int, bool] | None = None,
              summary_ok: int | None = None, summary_healed: int = 0,
              summary_failed: int = 0, summary_verdict: str = "PASS",
              extra: str = "") -> Path:
    """Lay down a synthetic smoke run: call_<seq>.out for 1..calls, then summary.txt.

    The summary is written last so its mtime is never older than a call file (live mode)."""
    answered = answered or {}
    folder.mkdir(parents=True, exist_ok=True)
    for seq in range(1, calls + 1):
        ok = answered.get(seq, True)
        (folder / f"call_{seq}.out").write_text(f"SMOKE-{seq}\n" if ok else "I cannot help with that.\n")
        (folder / f"call_{seq}.err").write_text("")
    if summary_ok is None:
        summary_ok = calls - summary_failed - summary_healed
    (folder / "summary.txt").write_text(
        "=== Wazi quota smoke summary ===\n"
        f"{se.KEY_OK}: {summary_ok}/{calls}\n"
        f"{se.KEY_HEALED}: {summary_healed}\n"
        f"{se.KEY_FAILED}: {summary_failed}\n"
        "app_rotations_during_run: 0 -> 0\n"
        "exit_ips_seen: direct\n"
        "elapsed_s: 12\n"
        + extra +
        f"VERDICT: {summary_verdict} — synthetic.\n"
    )
    return folder


def verdict_of(folder: Path, archived: bool = False) -> se.Verdict:
    verdict, problems = se.recount(folder, archived)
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

    def test_real_healed_run_passes_when_counts_add_up(self):
        # run-1 shape: 22 ok + 2 healed + 1 failed = 25, 24 answered files
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, answered={18: False},
                                    summary_ok=22, summary_healed=2, summary_failed=1,
                                    summary_verdict="FAIL"))
        self.assertEqual(v.status, "FAIL")
        self.assertEqual(v.unanswered, [18])
        self.assertFalse(any("adds up" in r or "answered (" in r for r in v.reasons))

    def test_ansi_coloured_marker_still_answers(self):
        self.assertTrue(se.call_answered("\x1b[32mSMOKE-4\x1b[0m\n", 4))

    def test_trailing_spaces_and_crlf_answer(self):
        self.assertTrue(se.call_answered("SMOKE-4  \r\n", 4))


class PlantedCase(unittest.TestCase):
    def test_one_call_without_marker_fails_and_names_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, answered={7: False}, summary_failed=0))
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

    def test_summary_failed_count_disagrees_with_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 5, summary_failed=1, summary_ok=4, summary_verdict="FAIL")
            v = verdict_of(folder)
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("summary counts 1 failed" in r for r in v.reasons))


class HostileSummary(unittest.TestCase):
    """The summary is data about the run, not the verdict. It must add up or fail."""

    def test_ok_count_too_low_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, summary_ok=3, summary_failed=0))
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("adds up to 3 calls" in r for r in v.reasons))

    def test_ok_count_zero_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, summary_ok=0, summary_failed=0))
        self.assertEqual(v.status, "FAIL")

    def test_healed_count_absurd_fails(self):
        # the judge's exact case: 25 ok AND 40 healed cannot both be true of 25 calls
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, summary_ok=25, summary_healed=40))
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("adds up to 65 calls" in r for r in v.reasons))

    def test_negative_count_fails(self):
        # -15 ok + 40 healed sums to 25, but a negative count is nonsense on its own
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 25, summary_ok=-15, summary_healed=40))
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("negative count" in r for r in v.reasons))

    def test_answered_total_disagreeing_with_files_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            # 24 answered files, but the summary claims 25 ok + 0 healed with 1 failed
            v = verdict_of(write_run(Path(tmp), 25, answered={9: False},
                                    summary_ok=25, summary_healed=0, summary_failed=1,
                                    summary_verdict="FAIL"))
        self.assertEqual(v.status, "FAIL")
        self.assertTrue(any("summary says 25 call(s) answered" in r for r in v.reasons))

    def test_missing_counts_are_reported_not_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 4)
            (folder / "summary.txt").write_text("calls_ok: 4/4\nVERDICT: PASS\n")
            v = verdict_of(folder)
        self.assertEqual(v.status, "PASS")
        self.assertTrue(any("lacks ok/healed/failed" in r for r in v.reasons))

    def test_elapsed_s_is_documented_as_unchecked(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(write_run(Path(tmp), 4, extra="elapsed_s: notanumber\n"))
        self.assertEqual(v.status, "PASS")  # said plainly in the docstring, not audited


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

    def test_absurd_call_count_is_unverified_and_fast(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / "summary.txt").write_text("calls_ok: 0/100000000\ncalls_failed: 0\nVERDICT: PASS\n")
            start = time.monotonic()
            v = verdict_of(folder)
            elapsed = time.monotonic() - start
        self.assertEqual(v.status, "UNVERIFIED")
        self.assertTrue(any("above the cap" in p for p in v.reasons))
        self.assertLess(elapsed, 2.0)

    def test_cap_boundary_is_accepted(self):
        self.assertEqual(se.MAX_CALLS, 1000)


class HostileSummaryShape(unittest.TestCase):
    """Round-2 edges: a summary that does not say PASS or FAIL is not a PASS."""

    def _with_summary(self, tmp: str, body: str) -> se.Verdict:
        folder = write_run(Path(tmp), 5)
        (folder / "summary.txt").write_text(body)
        return verdict_of(folder)

    def test_no_verdict_line_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = self._with_summary(tmp, "calls_ok: 5/5\ncalls_healed_after_rotation: 0\ncalls_failed: 0\n")
        self.assertEqual(v.status, "UNVERIFIED")

    def test_unknown_verdict_word_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = self._with_summary(tmp, "calls_ok: 5/5\ncalls_healed_after_rotation: 0\ncalls_failed: 0\nVERDICT: MAYBE\n")
        self.assertEqual(v.status, "UNVERIFIED")

    def test_unparsable_ok_count_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = self._with_summary(tmp, "calls_ok: x/5\ncalls_healed_after_rotation: 0\ncalls_failed: 0\nVERDICT: PASS\n")
        self.assertEqual(v.status, "UNVERIFIED")

    def test_unreadable_call_file_is_unverified_not_a_traceback(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 5)
            os.chmod(folder / "call_3.out", 0)
            try:
                v = verdict_of(folder)
            finally:
                os.chmod(folder / "call_3.out", 0o644)
        self.assertEqual(v.status, "UNVERIFIED")
        self.assertTrue(any("no readable output file" in r for r in v.reasons))

    def test_directory_in_place_of_a_call_file_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 3)
            (folder / "call_2.out").unlink()
            (folder / "call_2.out").mkdir()
            v = verdict_of(folder)
        self.assertEqual(v.status, "UNVERIFIED")


class StaleSummary(unittest.TestCase):
    """An aborted run leaves the previous run's summary beside newer call files."""

    def _stale(self, tmp: str) -> Path:
        folder = write_run(Path(tmp), 25)
        old = time.time() - 420  # seven minutes
        os.utime(folder / "summary.txt", (old, old))
        for seq in range(1, 7):
            path = folder / f"call_{seq}.out"
            now = time.time()
            os.utime(path, (now, now))
        return folder

    def test_live_mode_refuses_a_summary_older_than_call_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(self._stale(tmp))
        self.assertEqual(v.status, "UNVERIFIED")
        self.assertTrue(any("newer than summary.txt" in p for p in v.reasons))

    def test_archived_mode_skips_the_age_check_and_says_so(self):
        with tempfile.TemporaryDirectory() as tmp:
            v = verdict_of(self._stale(tmp), archived=True)
        self.assertEqual(v.status, "PASS")

    def test_cli_reports_archived_flag_in_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = subprocess.run([sys.executable, "-I", str(TOOL), tmp, "--json", "--archived"],
                                  capture_output=True, text=True, timeout=60)
            self.assertTrue(json.loads(proc.stdout)["archived"])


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
    def run_tool(self, folder: Path, *flags: str) -> tuple[int, str]:
        proc = subprocess.run([sys.executable, "-I", str(TOOL), str(folder), "--json", *flags],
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
        """The one thing that must not break, in one place: plant, see red, undo, see green.

        Archived mode, because editing a call file after the summary is, in live mode,
        exactly the aborted-run shape the stale guard exists to refuse (see StaleSummary)."""
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 25)
            rc, _ = self.run_tool(folder, "--archived")
            self.assertEqual(rc, 0)
            (folder / "call_25.out").write_text("SMOKE-2\n")   # wrong marker, right prefix
            rc, out = self.run_tool(folder, "--archived")
            self.assertEqual(rc, 1)
            self.assertIn(25, json.loads(out)["unanswered"])
            (folder / "call_25.out").write_text("SMOKE-25\n")  # undo
            rc, _ = self.run_tool(folder, "--archived")
            self.assertEqual(rc, 0)

    def test_live_mode_the_same_edit_is_unverified_as_stale(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 25)
            later = time.time() + 5
            os.utime(folder / "call_25.out", (later, later))
            rc, out = self.run_tool(folder)
            self.assertEqual(rc, 2)
            self.assertEqual(json.loads(out)["status"], "UNVERIFIED")


class RealEvidence(unittest.TestCase):
    """The committed receipts, recounted in archived mode (their mtimes are copy times)."""

    def test_run_3_pass_receipt(self):
        folder = RECEIPTS / "run-3"
        if not (folder / "summary.txt").exists():
            self.skipTest("receipt not present")
        v = verdict_of(folder, archived=True)
        self.assertEqual(v.status, "PASS")

    def test_run_1_fail_receipt_names_call_18(self):
        folder = RECEIPTS / "run-1"
        if not (folder / "summary.txt").exists():
            self.skipTest("receipt not present")
        v = verdict_of(folder, archived=True)
        self.assertEqual(v.status, "FAIL")
        self.assertEqual(v.unanswered, [18])

    def test_equal_mtimes_are_not_stale(self):
        # A fresh checkout gives every file the same mtime. Equal is not "newer", so the
        # stale guard must not fire and the verdict is the content verdict.
        with tempfile.TemporaryDirectory() as tmp:
            folder = write_run(Path(tmp), 3, answered={2: False})
            same = 1_700_000_000.0
            for path in folder.iterdir():
                os.utime(path, (same, same))
            v = verdict_of(folder)
        self.assertEqual(v.status, "FAIL")
        self.assertEqual(v.unanswered, [2])


if __name__ == "__main__":
    unittest.main(verbosity=2)

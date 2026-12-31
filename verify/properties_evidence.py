#!/usr/bin/env python3
"""Exhaustive property check for scripts/smoke_evidence.py (the evidence verifier).

Runs the project's own functions — judge(), call_answered(), strip_ansi(),
load_evidence() — over EVERY state of a small model of a smoke run and checks
the six kinds of property named in .100x/project.md:

  state          what can exist
  transition     judge(evidence) -> verdict
  precondition   load_evidence refuses an unreadable summary (-> UNVERIFIED)
  postcondition  what each verdict status guarantees
  invariant      unanswered is a sorted subset of 1..N; answered + unanswered == N;
                 verifier-pass implies the script's substring check would pass
  liveness       judge() returns for every modelled state; call_answered() is
                 bounded on inputs up to the 2 MB cap

Model bounds (enumerated exhaustively):
  calls N in {1, 2, 3}
  each call's output in {own marker, padded reply, cross-sequence marker,
                         marker plus wall text, empty, file missing}
  script verdict in {PASS, FAIL, absent}; script failed count in {0, 1, 2, absent}
  = (6 + 36 + 216) * 12 = 3,096 states

A pass is a proof for this model, these values and this size. It says nothing
about a shape of output nobody listed here; the sampled check below widens the
invariant over random text and is reported at level `sampled`.

Usage:  python3 -I verify/properties_evidence.py [--seed N] [--samples N]
Exit 0 = every property holds, 1 = a violation (printed), 2 = the model is miscounted.
"""
from __future__ import annotations

import argparse
import itertools
import random
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import smoke_evidence as se  # noqa: E402

OUTPUT_SHAPES = ("own", "padded", "cross", "wall", "empty", "missing")
SCRIPT_VERDICTS = ("PASS", "FAIL", None)
SCRIPT_FAILED = (0, 1, 2, None)
CALLS = (1, 2, 3)


def output_for(shape: str, seq: int) -> str | None:
    if shape == "own":
        return f"SMOKE-{seq}\n"
    if shape == "padded":
        return f"SMOKE-{seq} is my answer\n"
    if shape == "cross":
        return f"SMOKE-{seq + 1}\n"
    if shape == "wall":
        return f"SMOKE-{seq}\nFree usage limit reached\n"
    if shape == "empty":
        return ""
    return None


def expected_states() -> int:
    return sum(len(OUTPUT_SHAPES) ** n for n in CALLS) * len(SCRIPT_VERDICTS) * len(SCRIPT_FAILED)


def model_states():
    """Yield every Evidence in the model, exhaustively."""
    for n in CALLS:
        for shapes in itertools.product(OUTPUT_SHAPES, repeat=n):
            outputs = {seq: output_for(shape, seq) for seq, shape in enumerate(shapes, start=1)}
            for verdict in SCRIPT_VERDICTS:
                for failed in SCRIPT_FAILED:
                    yield se.Evidence(n, failed, verdict, outputs)


def script_would_count(text: str | None, seq: int) -> bool:
    """The smoke script's own rule, restated: substring present and no wall text."""
    if text is None:
        return False
    plain = se.strip_ansi(text)
    return se.MARKER_PREFIX + str(seq) in plain and not se.WALL_RE.search(plain)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--seed", type=int, default=20261231)
    parser.add_argument("--samples", type=int, default=20000)
    args = parser.parse_args()

    failures: list[str] = []
    counts = {k: 0 for k in ("state", "transition", "precondition", "postcondition", "invariant", "liveness")}
    states = 0

    def fail(kind: str, message: str) -> None:
        failures.append(f"{kind}: {message}")

    # --- state, transition, postcondition, invariant, liveness over the whole model
    for ev in model_states():
        states += 1
        counts["state"] += 1
        # state: field domains
        if ev.calls < 1:
            fail("state", f"calls={ev.calls} below 1")
        if ev.script_verdict not in SCRIPT_VERDICTS:
            fail("state", f"script_verdict={ev.script_verdict!r} outside the model")
        if set(ev.outputs) != set(range(1, ev.calls + 1)):
            fail("state", f"outputs keyed {sorted(ev.outputs)} for calls={ev.calls}")

        # transition + liveness: judge returns a well-formed verdict for every state
        counts["transition"] += 1
        counts["liveness"] += 1
        try:
            v = se.judge(ev)
        except Exception as error:  # liveness: a step that raises never reaches a verdict
            fail("liveness", f"judge raised {type(error).__name__} on calls={ev.calls} "
                             f"outputs={ev.outputs} verdict={ev.script_verdict} failed={ev.script_failed}")
            continue
        if v.status not in ("PASS", "FAIL", "UNVERIFIED"):
            fail("transition", f"status {v.status!r} not a verdict")
        if not v.reasons:
            fail("transition", f"no reasons for {v.status}")

        # postconditions per status
        counts["postcondition"] += 1
        unanswered = v.unanswered
        if v.status == "PASS" and (unanswered or any(r.startswith("summary") for r in v.reasons)):
            fail("postcondition", f"PASS with unanswered={unanswered} reasons={v.reasons}")
        if v.status == "FAIL" and not unanswered and not any(r.startswith("summary") for r in v.reasons):
            fail("postcondition", "FAIL with nothing unanswered and no summary disagreement")
        if v.status == "UNVERIFIED" and not any(ev.outputs.get(s) is None for s in unanswered):
            fail("postcondition", "UNVERIFIED without a missing output file")

        # invariants
        counts["invariant"] += 1
        if unanswered != sorted(s for s in range(1, ev.calls + 1) if s in unanswered):
            fail("invariant", f"unanswered {unanswered} not a sorted subset of 1..{ev.calls}")
        answered = [s for s in range(1, ev.calls + 1) if s not in unanswered]
        if len(answered) + len(unanswered) != ev.calls:
            fail("invariant", f"answered {len(answered)} + unanswered {len(unanswered)} != {ev.calls}")
        for seq in answered:
            text = ev.outputs.get(seq)
            if se.call_answered(text, seq) and not script_would_count(text, seq):
                fail("invariant", f"verifier accepted call {seq} ({text!r}) that the script's substring rule rejects")
            if text is not None and se.call_answered(text, seq) != (
                    any(line.strip() == se.marker_for(seq) for line in se.strip_ansi(text).splitlines())
                    and not se.WALL_RE.search(se.strip_ansi(text))):
                fail("invariant", f"call_answered disagrees with its own definition on {text!r}")

    if states != expected_states():
        print(f"model miscounted: visited {states}, expected {expected_states()}")
        return 2

    # --- precondition: load_evidence refuses what it cannot read, and says why
    counts["precondition"] += 3
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        if se.load_evidence(base)[0] is not None:
            fail("precondition", "an empty folder must be refused (no summary)")
        (base / "summary.txt").write_text("VERDICT: PASS\n")
        if se.load_evidence(base)[0] is not None:
            fail("precondition", "a summary with no whole call count must be refused")
        (base / "summary.txt").write_text("calls_ok: 0/0\ncalls_failed: 0\nVERDICT: PASS\n")
        if se.load_evidence(base)[0] is not None:
            fail("precondition", "calls=0 must be refused")

    # --- sampled supplement to the invariant: random text over a hostile alphabet
    rng = random.Random(args.seed)
    alphabet = list("SMOKE-0123456789 \n\x1b[31;0m.") + ["SMOKE-"]
    sampled = 0
    for _ in range(args.samples):
        seq = rng.randint(1, 3)
        text = "".join(rng.choice(alphabet) for _ in range(rng.randint(0, 24)))
        sampled += 1
        if se.call_answered(text, seq) and not script_would_count(text, seq):
            fail("invariant", f"sampled: verifier accepted {text!r} for call {seq}, script would not")
        if not se.call_answered(text, seq) and any(
                line.strip() == se.marker_for(seq) for line in se.strip_ansi(text).splitlines()) \
                and not se.WALL_RE.search(se.strip_ansi(text)):
            fail("invariant", f"sampled: verifier rejected a whole-line marker in {text!r}")

    # --- liveness at the cap: a 2 MB input answers promptly
    counts["liveness"] += 1
    if not se.call_answered("SMOKE-1\n" + "x" * se.MAX_OUTPUT_BYTES, 1):
        fail("liveness", "a marker inside the cap was not matched")

    print(f"model states visited: {states} (expected {expected_states()})")
    for kind, n in counts.items():
        print(f"  {kind:13} {n:>6} checks")
    print(f"  sampled text   {sampled:>6} cases (level sampled, seed {args.seed})")
    print(f"properties: {len(counts)} kinds, exhaustive over {states} states, {sampled} sampled texts")
    if failures:
        print(f"FAIL ({len(failures)}):")
        for line in failures[:20]:
            print("  " + line)
        return 1
    print("PASS: every property holds on the model")
    return 0


if __name__ == "__main__":
    sys.exit(main())

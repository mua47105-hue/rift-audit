# Findings — RIFT phase 0 (baseline fork and smoke), round 2

Lens: ready to ship.

Assumptions I made instead of asking:
- "Ship" means the exit gate holds (PASS plus kept artifacts in both environments), the ten asks are done where they say, the README sequence gives a stranger the same result, and the default branch is phase 0.
- The app the builder left running is the one instance. `start_wazi_app.sh start` detected it and did not launch a second.
- The product's cold install was run into an empty scratch home (`HOME=/tmp/judge-r2/home`); no second app was started.
- GitHub was read only (`gh run list`, `gh run view`, `gh workflow list`). Nothing was dispatched, pushed or written.
- My probes used scratch under `/tmp/judge-r2`; the project tree is unchanged (`git status` clean).

## F1 [major] The result phase 0 was told to reproduce did not reproduce, and no document says so in one line
Where: `docs/baseline.md` (row `52991386476`, "Heal timing", "What this baseline does not cover"); `README.md` lines 12–21; `docs/02-QUOTA-MODEL.md` lines 59–64; `BRIEF.md` §2.4.
Evidence:
- Upstream claims "PASS — 150/150, 0 failed (147 direct + 3 post-heal) … each heal ≈ 50s" and "quota stops nobody; it only costs ~50s per rotation" (`docs/02` lines 59, 64). `BRIEF.md` §2.4 says "your Phase 0 must reproduce this".
- RIFT's 150-call GitHub run `52991386476`, kept in the repo: `calls_ok: 147/150`, `calls_healed_after_rotation: 1`, `calls_failed: 2`, `VERDICT: FAIL`, `elapsed_s: 885`. One of three wall hits healed.
- The baseline lists the row as FAIL, and the README says "a heal completed inside a 150-call GitHub run". Neither says that upstream's headline ended 148/150 here.
- The kept `github-smoke.log` has per-line timestamps, so the GitHub heal seconds are known. The baseline says "Exact per-heal wall time is **not known** in phase 0" and covers the sandbox only:
  - call 48, healed: 15:36:52.69 to 15:37:48.08, 55 s (lines 66–71).
  - call 93, failed: 15:41:00.90 to 15:42:54.65, 114 s (lines 116–122).
  - call 139, failed: 15:45:56.58 to 15:47:53.01, 116 s (lines 168–174).
Fix: Add a short "Upstream claim vs. this fork" section to `docs/baseline.md` with those three numbers and line refs. Add one clause to the README status and the run pitch: "upstream's 150/150 hammer ended 148/150 FAIL here, one of three heals".

## F2 [major] The README's failure paragraph is wrong for the state a burned sandbox enters: after one failed heal, every later call fails and the run drags on
Where: `README.md` lines 63–69 ("FAIL with one or two calls unanswered while the rest answer"); `docs/baseline.md` F3 row ("manual bounce in the sandbox at 23:02") and "Cost of a failed call under exhaustion" (about 440 s).
Evidence: I ran the README sequence as written (defaults, 25 calls, started 23:59:47).
- Calls 1–5 answered (about 4 s each). Call 6 hit the wall at 00:00:21.
- The heal printed `no new egress rotation observed within 240s`, bounced, then `probe failed (exit 124)`. Call 6 FAILED (verdict=2) at 00:06:31.
- Calls 7, 8, 9, 10 and 12 each FAILED (verdict=3) with `ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway`, at 90–98 s each.
- Call 11 hit the wall again; its heal failed the same way at 00:21.
- The app log shows every candidate `rotate` or `unverified`, and `rotation finished { healthy: false }`.
- I stopped the run at 00:22:52 after 7 failures, with 13 calls left. The folder has no `summary.txt`, and the verifier returns UNVERIFIED (exit 2).
- The F4-then-F3 cascade happened inside the documented command, not at a manual bounce. Default-setting sandbox runs are now 0 of 4 green (builder runs 1 and 2, round-1 run 4, mine).
- My run's files are in `/tmp/judge-r2/run-5-partial/` and its log is `/tmp/judge-r2/README-run.log`.
Fix: Replace the sentence with what happens: one failed heal can leave the gateway refusing tunnels, every later call then fails at 90–180 s each, and Ctrl-C is the only stop. Add my run as `receipts/phase-0/sandbox/run-5-judge/` with a findings-table row "F4 then F3 inside the smoke". State the real worst case.

## F3 [major] `main` is still the bare import, and there is no tag
Where: `git branch -a -vv` (`main` and `origin/main` at `16f98c9`); `git tag -l` (empty); `gh run list`; `BRIEF.md` §5 step 8.
Evidence:
- CI is green on the phase-0 head `5e7e20a` (run 52995022887) and the branch is pushed (0 ahead, 0 behind).
- `main` holds only the import: no `LICENSE`, no RIFT `README.md`, no baseline.
- Both Wazi Quota Smoke runs and the Wazi Agent Task run were dispatched on `main` at `16f98c9`, not on the phase-0 tree. The runtime files are byte-identical between the two, so the evidence transfers.
- Ask 1's evidence (the import commit names the missing license) still depends on the merge commit.
Fix: After F1 and F2, merge `phase-0` into `main`, let CI run on `main`, and tag `phase-0` with a merge message that names the missing upstream license.

## F4 [minor] `app_rotations_during_run` counts a rolling window, so it can fall during a run
Where: `docs/baseline.md`, column "Rotations during run"; `README.md` "How the heal works" ("egress.json (ground truth)").
Evidence:
- `start_wazi_app.sh status` printed `rotations=10` at 23:58.
- At 00:00:35 the app rewrote `egress.json` with `rotations` holding only 23:14:24 and 23:27:18. The eight older entries (22:45:54 to 22:59:59) were dropped; `history` kept all 10.
- At 00:22 the count was 1. My run began at 10 with no successful rotation, so its summary line would have read "10 -> 1".
Fix: Add one sentence to the baseline: the column counts about the last hour, and a drop is not a missed rotation. In phase 1, count `history[]` instead.

## F5 [minor] Verifier: a summary with no verdict, or an unknown verdict word, still gets PASS; an unreadable call file exits 1
Where: `scripts/smoke_evidence.py` `judge()` lines 203–208, `read_output()` line 118, docstring lines 29–34.
Evidence (my scratch folders, five answered calls each):
- Summary with no `VERDICT:` line: `EVIDENCE VERDICT: PASS`, exit 0.
- `VERDICT: MAYBE`: PASS, exit 0.
- `calls_ok: x/5`: PASS, exit 0, with "its arithmetic was not checked".
- `call_3.out` with mode 000: a Python traceback, exit 1, no verdict line. Exit 1 is the FAIL code.
- Controls: `VERDICT: FAIL` with all answered gives FAIL; a stale summary in live mode gives UNVERIFIED; the same folder with `--archived` gives PASS.
Fix: Treat a missing or unknown verdict word, and an unparsable ok count, as UNVERIFIED. Catch `OSError` in `read_output()` and return UNVERIFIED with a reason.

## F6 [minor] The baseline marks numbers [O] ("read from a file kept in this repository") whose files are not kept
Where: `docs/baseline.md` lines 3–4 (the definition), 26–28, 32, 38, 68–70.
Evidence:
- `receipts/phase-0/github/run-52984100967/` holds 52 files: 25 `.out`, 25 `.err`, `summary.txt`, `evidence-verdict.json`. No step timings.
- `gh run view 52984100967 --json jobs` gives install 14.0 s, start 14.0 s and hammer 74.0 s today. GitHub keeps run logs for 90 days.
- The 150-call `github-smoke.log` starts at the app-start step, so the 3.0 s warm install and the 14 s cache restore are not in it.
- Line 32 says "du, not kept as a file" and line 70 says "mtimes in the live folder, not kept", both under [O].
Fix: Save `gh run view <id> --json jobs` as `steps.json` in both GitHub receipts, or relabel those numbers "[G] read from the GitHub run page on 2027-01-01, not kept".

## F7 [minor] The MIT grant covers the template files "as a whole", which the owner has no right to grant
Where: `LICENSE` lines 32–36; `README.md` lines 98–100.
Evidence: The `LICENSE` file says the owner, "a different party from the upstream author", authorized the use, then applies MIT "to the RIFT repository as a whole". Someone who is not the author cannot license the author's unlicensed files to the world. The caveat says so and grants anyway.
Fix: Scope the grant to files authored by RIFT contributors. State that the files listed in `docs/runtime-provenance.md` carry no license from this repository and remain their author's work. Keep "ask upstream".

## F8 [nit] README gaps for a first-time reader
Where: `README.md` lines 23–38 and 84–94.
Evidence:
- `docs/runtime-README.md`, the template's own README, is not in the "What is here" table; only the provenance file names it.
- "Honest limits" does not say that every prompt, including the smoke's, leaves through a Cloudflare WARP exit to a third-party free-tier provider.
- It does not say where the app lands (about 780 MB under `~/wazi`, plus `~/.config/ai.wazicode.desktop` and `~/.local/share/opencode`) or how to remove it.
- The status still says "in review".
Fix: Add three short lines and update the status.

## Earlier findings check
- Round 1 F1 - fixed (wording). README lines 12–21 and the run pitch now say no PASS run contains a heal. The gap itself remains; F1 above covers what is still unsaid.
- Round 1 F2 - not fixed. The paragraph exists, but "the rest answer" is false in the state my run reached (F2 above).
- Round 1 F3 - fixed on the branch (pushed, CI green on `5e7e20a`); `main` and the tag are still pending (F3 above).
- Round 1 F4 - fixed. The GitHub receipt holds 52 files, and my recount gives PASS, exit 0.
- Round 1 F5 - fixed. A summary older than its call files gives UNVERIFIED in live mode; the README empties the folder first.
- Round 1 F6 - fixed for the sums (36 tests pass; my contradicting summaries all failed); the edges left are in F5 above.
- Round 1 F7 - fixed. `calls_ok: 0/100000000` gives UNVERIFIED at once.
- Round 1 F8 - fixed for sandbox numbers (install logs, run logs, `egress.json.redacted` all match); GitHub timings are in F6 above.
- Round 1 F9 - fixed as planned. The provenance change log names it; the merge commit is pending.
- Round 1 F10 - fixed. My `diff -r` against upstream `c909c57e` prints only `Only in .github/workflows: ci.yml`.
- Round 1 F11 - fixed. The ledger names `receipts/phase-0/sandbox/run-3/summary.txt`.
- Round 1 F12 - fixed. `f8a0f97` holds the checked file, which is unchanged since.
- Round 1 F13 - fixed. Warm install is recorded (0.40 s sandbox, 3.0 s GitHub).
- Round 1 F14 - fixed (wording). The legal exposure remains (F7 above).
- Round 1 F15 - fixed. `git`, `verify/`, `seed_red.py`, `.githooks/` and the hook line are in the README.
- Round 1 F16 - fixed. `ci.yml` actions are pinned to commit SHAs.
- Round 1 F17 - fixed. Run 52994357511 is kept with a baseline row.

## What is good
- The fork is byte-exact. Every template file's blob hash equals upstream `c909c57e`.
- Both gates are real and kept. GitHub run 52984100967 and sandbox run 3 recount PASS; the 150-call FAIL receipt is kept too (303 files), not hidden.
- The verifier is stricter than the script and proven red. 36 tests pass; 7 of 7 seeded defects turn the property check red after a passing control; it agrees with the script on 6 real runs. No hostile summary I built got PASS while a call was unanswered.
- CI is green on the pushed head, pins its actions by SHA, and plants a false PASS on every run.
- Cold install from an empty home works: 24.3 s, SHA gate OK, 10 patches, 780 MB, `opencode v3.0.0`. Warm install is 0.43 s.
- No credentials anywhere: tracked files, full history, remote URL and receipts. `egress.json` is redacted to `***`, and the pre-commit guard refuses a planted token and passes a clean commit.

## Verdict
Ready to ship: no
Would the owner keep going: Yes. The fork is exact, both gates passed with kept evidence and the verifier is solid; two documentation corrections and the merge separate this from done.
Single most valuable change: Say in one line, in the README and the baseline, that upstream's 150/150 "quota stops nobody" result ended 148/150 FAIL here (one of three heals), with the 55 s, 114 s and 116 s heal times from the kept log.
What I would cut first: The derived sandbox heal-timing table, which borrows a start time; replace it with the timestamped GitHub heal rows.

## Answers to the six questions
1. Would I use it or recommend it: Yes, as the private base for phase 1. Not yet to a stranger: `main` is the bare import, and the README misstates the failure I hit on my first run.
2. Best alternative: The upstream template used directly, or the Wazi Code app by hand. This fork loses on freshness (no way to track upstream fixes beyond the provenance table). It wins on evidence (verifier, receipts, CI, baseline), which upstream has none of.
3. First real user: Install works from clean in 24 s. On a fresh IP the 25 calls pass in about 75 s. On a long-lived machine the run fails as in F2 and has no stop.
4. Asks, moment, must-not-break: All ten asks hold except ask 1's merge-commit evidence. The moment is still unproven and now says so. Both must-not-break entries reproduce (36 tests, 27,864 states, 7 red).
5. Five changes, in order: F1, F2, F3, F5, then F6 with the F4 note and F7 wording.
6. Keep: the six items under "What is good".

## Skipped, with the reason
- Screens, contact sheet, phone, landscape and desktop screenshots, `100x shots`, `100x text lint`: phase 0 has no screen.
- Sound: nothing plays audio, and nothing was played.
- Sign-up, payments, support, mobile and resolution: not part of this product.
- Refresh, two tabs, stored user data: there is no stored user data.
- From-clean app start: not run, because it needs a second app instance and the builder's was live. My run's heal bounce did exercise the launch path.

## What I ran
- `python3 -I scripts/test_smoke_evidence.py -v`: 36 of 36 pass.
- `python3 -I verify/properties_evidence.py`: PASS over 27,864 states.
- `python3 -I .github/scripts/test_wazi_patch_cli.py -v`: 3 of 3 pass.
- `scripts/seed_red.py` in a throwaway clone: 7 of 7 red after a passing control.
- `bash -n` on every script, and YAML validation of the three workflows: clean.
- Blob-hash diff against upstream `c909c57e`: identical.
- The verifier with `--archived` on all six kept runs: 2 PASS, 4 FAIL, matching the scripts.
- The README sequence once with defaults: 5 ok, 7 failed, stopped with 13 calls left.
- The cold install in an empty scratch home.
- 21 hostile or edge-case evidence folders against the verifier.
- The pre-commit guard with a planted token and with a clean change.
- Credential scans of tracked files, full history, remote URL and receipts.
- Read-only `gh run list`, `gh run view` (including the failed CI run 52994593324) and `gh workflow list`.

---
(Recorded verbatim by the builder from the judge's reply; the harness declined the judge's own file write.)

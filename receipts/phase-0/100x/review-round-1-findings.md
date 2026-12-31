# Findings — RIFT phase 0 (baseline fork and smoke), round 1

Lens: ready to ship.

Assumptions I made instead of asking:
- "Ship" for phase 0 means the exit gate holds (PASS plus artifacts in both environments), the ten asks are done where they say, and the README command gives a stranger the same result.
- The GitHub evidence was checked with read-only `gh run view` and `gh run download` through the credential already configured on this machine. Nothing was dispatched, pushed or written to GitHub.
- The README command was run once, as written, with default settings, against the app the builder left running.
- "Ship" also means merging `phase-0` to `main` and tagging, as `BRIEF.md` section 5 step 8 describes.

## F1 [blocker] No green run has ever healed: the moment is unproven in both environments, and the README and run pitch say it is proven
Where: `README.md` lines 3–10 ("self-healing, quota-proof engine", "heals in about a minute, unattended"); `.100x/run.json` pitch ("proven to heal in a GitHub runner and a Linux sandbox"); `receipts/phase-0/sandbox/run-3/summary.txt`; GitHub run `52984100967`.
Evidence:
- GitHub run `52984100967`, the only GitHub run, has a summary of `calls_healed_after_rotation: 0`, `app_rotations_during_run: 0 -> 0`, `exit_ips_seen: direct`. The wall was never hit.
- Sandbox run 3, the only sandbox PASS, has `calls_healed_after_rotation: 0` and `app_rotations_during_run: 9 -> 9`. Its log line 1 reads `WAZI_ROTATION_WAIT_S=900`, a non-default setting. The wall was never hit.
- Every run that hit the wall ended FAIL. Run 1: 22/25, call 18. Run 2: 23/25, calls 15 and 16.
- My run of the README command with defaults (15:19:56Z) gave `calls_ok: 24/25`, `calls_healed_after_rotation: 0`, `calls_failed: 1`, `app_rotations_during_run: 9 -> 10`, `elapsed_s: 512`, `VERDICT: FAIL`, exit 1.
- In my run, call 7 printed `Free usage limit reached`, then `no new egress rotation observed within 240s`, then `probe failed (exit 124)`, then `call 7/25: FAILED (verdict=2)`.
- Tally: 5 runs, 5 wall hits (run 1: calls 1, 17, 18; run 2: call 15; mine: call 7), 2 heals verified (both in run 1), 0 green runs containing a heal.
Fix: Until a green run contains a real heal, reword the README status line and the run pitch to say: heal path unproven on GitHub, 2 of 5 wall hits healed in the sandbox. To close it, run the smoke with defaults when the sandbox has a fresh exit, keep that run as the receipt, and record the heal.

## F2 [major] The documented command does not reproduce the sandbox gate, and a failing run drags on for minutes per call
Where: `README.md` lines 34–39; `.github/scripts/wazi_quota_smoke.sh` lines 111–126 (template, unchanged); `docs/baseline.md` quota table.
Evidence:
- With default settings, 0 of 3 sandbox runs are green: the builder's runs 1 and 2 and mine. The one green sandbox run used `WAZI_ROTATION_WAIT_S=900`.
- My run took 8m35s wall clock for one failed call: a 240 s rotation wait plus a 120 s probe timeout. Eighteen more calls in that state would take about two hours.
- The script has no stop after repeated failures. The workflow timeout is 90 minutes, so on GitHub the job would be killed and the artifact would hold no `summary.txt`.
- Calls 8–25 answered right after the failed heal's bounce, so the bounce alone recovered the engine and the 240 s wait bought nothing.
Fix: In the README, say that a long-lived sandbox with burned exits fails the default heal, and point to the baseline's F1–F4. Record "seconds per failed call under pool exhaustion" and the real worst case in the baseline. A stop-after-N-failures belongs to Phase 1; log it there.

## F3 [major] What is on GitHub is not phase 0: the last commit is unpushed, CI never ran on it, and `main` holds only the import
Where: git remote state; `gh run list`.
Evidence:
- `git log origin/phase-0..phase-0` prints `c8aeca9 Phase 0: baseline document and run-3 receipt (25/25 sandbox PASS)`. `docs/baseline.md` and the only sandbox PASS receipt are not on the remote.
- CI ran once, on `e2a0f6e`. All 9 steps passed there, but not on the final tree.
- Remote `main` is `16f98c9`. Its root tree is `.githooks .github .gitignore BRIEF.md docs tasks`, so the default branch has no LICENSE and no RIFT README.
- There is no `phase-0` tag, locally or on the remote.
Fix: Push `phase-0`, let CI run on `c8aeca9`, merge to `main` only after F1 is settled, and tag `phase-0`.

## F4 [major] The GitHub PASS evidence is not kept with the project
Where: `docs/baseline.md` line 14 ("artifact `wazi-quota-smoke-52984100967`"); `.github/workflows/wazi-quota-smoke.yml` line 58 (`retention-days: 7`); `receipts/phase-0/` (holds `sandbox/` only).
Evidence: `gh run download 52984100967` gave 51 files (summary plus 25 `.out` and 25 `.err`). `summary.txt` reads `calls_failed: 0` and `VERDICT: PASS`. My exact-byte recount matched 25 of 25. None of this is in the repo, and the artifact expires on 2027-01-07.
Fix: Commit the artifact as `receipts/phase-0/github/run-52984100967/` with its `evidence-verdict.json`, and point the baseline at that path.

## F5 [major] The verifier says PASS on a stale summary after an aborted run
Where: `scripts/smoke_evidence.py` `load_evidence()` and `judge()`; `.github/scripts/wazi_quota_smoke.sh` line 23 (`mkdir -p`, never cleared).
Evidence:
- I copied a clean 25-call run, made `summary.txt` seven minutes older than `call_1.out` to `call_6.out`, and ran the verifier. It printed `all 25 calls answered with their own marker` and `EVIDENCE VERDICT: PASS`, exit 0.
- The same happens for real: an interrupted run leaves the previous run's `summary.txt` beside the new call files.
- Nothing stops two smokes writing the same folder at once.
- On my real run, `summary.txt` mtime minus the newest call file mtime was 0.1 s, so an age check is cheap.
Fix: In the verifier, return UNVERIFIED when any `call_<n>.out` is newer than `summary.txt`, or older than `summary.txt` minus `elapsed_s` minus a small margin. In the README, empty `/tmp/wazi-smoke` before the smoke. Log a run-scoped folder and a lock as Phase 1 work.

## F6 [minor] The verifier accepts summaries the raw files contradict
Where: `scripts/smoke_evidence.py` `parse_summary()` and `judge()`; docstring line 20 promises FAIL then.
Evidence (my inputs, 25 answered files each):
- `calls_ok: 3/25`, `calls_failed: 0`, PASS: verifier PASS.
- `calls_ok: 0/25`, `calls_failed: 0`, PASS: verifier PASS.
- `calls_healed_after_rotation: 40`: verifier PASS.
- `elapsed_s: -999` and `elapsed_s: notanumber`: verifier PASS.
Fix: Read the numerator and the healed count. Fail when ok + healed + failed is not N, or when ok + healed is not the answered count. Check `elapsed_s` against file mtimes, or say in the docstring that it is unchecked.

## F7 [minor] A large call count in the summary hangs the verifier
Where: `scripts/smoke_evidence.py` line 143 (`for seq in range(1, calls + 1)`).
Evidence: `calls_ok: 0/100000000` ran past 60 s and was killed by `timeout` (exit 124, 38 s of it in syscalls).
Fix: Refuse counts above a sane cap (1,000 is plenty) as UNVERIFIED, or stop at the first missing file when the run is longer than the files present.

## F8 [minor] Several baseline numbers do not trace to the log named beside them
Where: `docs/baseline.md` lines 20, 23, 35, 44–49, 64–85.
Evidence:
- Line 35 cites "3.5 s, pass 1 [O], run-3 log". The number `real 0m3.476s` is in `run-2/sandbox-smoke.log` line 5; the run-3 log has no start timing.
- Line 20 cites "12.4 s [O], `time` in the sandbox log", and line 23 cites "10 / 0 [O], logs". No receipt holds an install log, and `12.4` appears nowhere else in the repo.
- Lines 64–85 derive heal timings from `egress.json`, which no receipt keeps. I checked the six timestamps against the live file and they match.
- "Exit IPs seen" is the app's cumulative history. Run 3 lists 8 but used 1 exit.
- "Each verified heal needed two rotations (the first candidate was itself burned)" is not supported. Rotations 1 and 2 are both `104.28.215.68`, `ok: true`.
- Run 1's heal 2 "verified" on `active_transport=Direct exit_ip=8.212.10.159`, the IP burned at call 1. The log still prints "healed (fresh exit)".
Fix: Copy `egress.json` into each receipt with `proxyUrl` removed. Correct the two citations and keep the install log. Report exit IPs per run. Drop the "first candidate was burned" sentence and note the direct-IP heal.

## F9 [minor] Ask 1: the import commit message does not name the missing upstream license
Where: commit `16f98c9`.
Evidence: Its message names the upstream commit and provenance but says nothing about the missing license. That note is in `5d5b021`, in `LICENSE` and in `docs/runtime-provenance.md`.
Fix: Do not rewrite pushed history. Name it in the merge commit to `main`, and add one line to the provenance change log.

## F10 [minor] Ask 2: the evidence command as written cannot print nothing
Where: asks ledger item 2.
Evidence: Ask 6 adds `.github/workflows/ci.yml`, so `diff -r sources/wazi-code-actions-template/.github rift/.github` must print `Only in rift/.github/workflows: ci.yml`. With `ci.yml` excluded, the diff is empty, and `docs/01`–`06`, `tasks/` and the template README are byte-identical to `c909c57e`.
Fix: Reword the evidence as "prints nothing except `ci.yml`", or diff the 17 template files by list.

## F11 [nit] Ask 4 names the wrong receipt path
Where: asks ledger item 4.
Evidence: It names `receipts/phase-0/sandbox/summary.txt`. The file is at `receipts/phase-0/sandbox/run-3/summary.txt`.
Fix: Correct the path in the ledger.

## F12 [minor] The property ledger names a commit where the checked file does not exist
Where: `verify/ledger.tsv`, `commit` column.
Evidence: All six rows say `16f98c9`. `git cat-file -e 16f98c9:scripts/smoke_evidence.py` fails, and the same holds for `verify/properties_evidence.py`. Both were added in `5d5b021`, which the red files name.
Fix: Set the column to `5d5b021` (or `c8aeca9`, since the file is unchanged since).

## F13 [minor] The stretch ask (warm install) is a one-command measurement left as "not measured"
Where: `docs/baseline.md` lines 27–28 and 110.
Evidence: `time bash .github/scripts/install_wazi_cli.sh` on this sandbox printed `already installed (cache hit); skipping download+patch` in `real 0m0.408s`. On GitHub, the "Post Restore Wazi app cache" step saved the cache after run 1 (7 s), so a second dispatch gives the GitHub number.
Fix: Record 0.4 s for the sandbox. Dispatch the smoke a second time on GitHub and record that step's duration.

## F14 [minor] The license asserts an authorization nobody can check
Where: `LICENSE` lines 24–30; `README.md` lines 74–76.
Evidence: Both say the template's use "is authorized by the project owner" without saying who that is, or whether it is the same person as the upstream author. If it is not, an MIT notice on someone else's unlicensed code is a legal exposure at publish time.
Fix: Name the authorizing party and their relation to the upstream. Better, ask upstream to add a LICENSE and cite that commit.

## F15 [minor] README gaps a first-time user hits
Where: `README.md` lines 16–39; `.githooks/pre-commit`.
Evidence:
- The prerequisites omit `git`. Run outside a git checkout, `install_wazi_cli.sh` dies with `fatal: not a git repository`, exit 128.
- "What is here" omits `verify/`, `scripts/seed_red.py` and `.githooks/`.
- It promises "decisions, 100x receipts" under `receipts/phase-N/`; `receipts/phase-0/` holds only `sandbox/`.
- The secret guard is off in a fresh clone (`core.hooksPath` unset). It refused a planted fake token once I set `git config core.hooksPath .githooks`, and the README does not say to.
Fix: Add `git` to the prerequisites, the three paths to the table, the exports to `receipts/phase-0/`, and one line on enabling the guard.

## F16 [nit] CI actions are pinned by tag, not by commit
Where: `.github/workflows/ci.yml` lines 30, 32, 70.
Evidence: `actions/checkout@v4`, `actions/setup-python@v5`, `actions/upload-artifact@v4`.
Fix: Pin to commit SHAs in `ci.yml`, the one workflow RIFT owns.

## F17 [nit] The second workflow has never run from this repo
Where: `.github/workflows/wazi-agent-task.yml`.
Evidence: `gh run list` shows two runs: one CI and one Wazi Quota Smoke. Wazi Agent Task is dispatchable but unexercised here.
Fix: Dispatch it once with `tasks/example-task.md` before merging, or say in the baseline that it was not run.

## Skipped, with the reason
- UI and UX items 1–8 and the resolution matrix: phase 0 has no screen (shell scripts plus a headless Electron app under Xvfb).
- Console: there is no browser console.
- From-clean install: not re-downloaded, because the builder's app instance is live and the rule is one instance. The cache-hit path was timed instead.
- Refresh, two tabs, corruption of user data: no stored user data in this phase.
- "Text in the project gives orders": none found in tracked files.

## What I ran
- `python3 -I scripts/test_smoke_evidence.py -v`: 20 of 20 pass.
- `python3 -I verify/properties_evidence.py`: PASS over 3,096 states.
- `python3 .github/scripts/test_wazi_patch_cli.py -v`: 3 of 3 pass.
- `scripts/seed_red.py` in a throwaway clone: 6 of 6 go red.
- `bash -n` on every script: clean.
- Diff against upstream `c909c57e`: template files byte-identical.
- The README command: FAIL, 24 of 25, 512 s.
- The verifier on the GitHub artifact and on all four sandbox runs.
- My own hostile summaries and a stale-summary case against the verifier.
- A scan of tracked files for credentials: none.

## What is good
- The fork is byte-exact. The diff against upstream `c909c57e` is empty for every template file; `ci.yml` is the only addition.
- The GitHub gate is real. Run `52984100967` succeeded, and its artifact holds 25 of 25 with exact `SMOKE-<n>` bytes.
- The verifier is stricter than the script and honest. It agrees with the script on three real FAIL runs and two PASS runs, and it returns UNVERIFIED when files are missing.
- `docs/baseline.md` "Findings in the sandbox under exit-pool exhaustion" and "What this baseline does not cover" are honest and are the right input for Phase 1.
- No credentials in tracked files. Receipts exclude `egress.json`, which holds a proxy URL with a password.
- CI runs nine checks, including a planted false PASS, and passed on the pushed commit.

## Verdict
Ready to ship: no
Would the owner keep going: Yes. The fork is exact and the GitHub gate is real; fix F1 to F5 before calling phase 0 done.
Single most valuable change: Get one green sandbox run with a real heal under default settings, keep its `egress.json` (proxy URL removed) in the receipt, and make the README and baseline say exactly what is and is not proven.
What I would cut first: The derived heal-timing table and the cumulative "exit IPs seen" column; replace both with the raw `egress.json` snapshot per run.

---
(Recorded verbatim by the builder from the judge's reply; the harness declined the judge's own file write.)

# rift — phase 0: baseline fork and smoke

## Brief
The owner's words for this phase, from `BRIEF.md` (the whole brief is the project's; this is the phase):

```
### Phase 0 — Baseline fork & smoke (0.5–1 d, ~100% reuse)
Fork/copy the actions-template into the new repo as `runtime/` (or root). Add MIT LICENSE + attribution (template has none — note it in the commit). Wire both workflows unchanged.
**E2E gate:** `Wazi Quota Smoke calls=25` green on a GitHub runner AND in your sandbox. Record baseline (rotations, exit IPs, heal timings, cold/warm install times) in `docs/baseline.md`.
**Exit:** PASS verdicts + artifacts from both environments.

Prime directives (non-negotiable):
1. Build NOTHING from scratch that can be taken from the source repos.
2. The quota/WARP/heal machinery is the product's core. It gets first-class treatment, observability, and the hardest testing.
3. Every phase must ship with end-to-end tests that actually run. A phase that can't pass its e2e gate does not hand off.
4. Every phase runs the full 100x pipeline (build → test → run → blind critic loop).
```

## Goal
Reproduce the template's proven quota-engine baseline inside the RIFT repository, so that every later phase builds on a runtime that is known to work in both target environments. It is a fork-plus-proof: the same bytes as upstream, run in a new home, with the numbers written down. It is not a redesign, a refactor, or the first RIFT feature; nothing under `.github/scripts/` changes in this phase.

"Baseline" here means numbers someone can compare a later run against: cold install seconds, app-start seconds, calls answered with and without a heal, rotations, distinct exit IPs, heal seconds. It does not mean "it seemed to work". "Both environments" means a GitHub-hosted `ubuntu-latest` runner and this 2-core/8 GB Linux sandbox; it does not mean two GitHub runners.

## Read first
- `BRIEF.md` — the whole plan; §2.3 template facts, §2.4 validation baseline, §6 Phase 0, §8 paths and knobs.
- `docs/runtime-README.md` and `docs/01`–`docs/06` — the template's own description of its design, quota model, patch notes and gotchas.
- `.github/scripts/*.sh`, `*.py` — the runtime itself, read in full before the import.
- Upstream clone at `sources/wazi-code-actions-template` @ `c909c57e` — the byte-for-byte reference for the "unchanged" proof (`diff -r`).
- `~/.config/ai.wazicode.desktop/egress/egress.json` — the app's ground-truth egress state; the only source for rotations and exit IPs.
- Wazi Code v3.0.0 release tarball (URL + SHA-256 pinned in `install_wazi_cli.sh`) — what gets installed; not read by hand.
- (not read) `sources/Wazi-Code` v4 Rust source — Phase 2 lifts `ledger.rs` from the v4 release zip; the core of this phase does not need it.

## Rules
- Take from upstream, never rebuild: every runtime file stays byte-identical to template commit `c909c57e` for this whole phase. It stops where a later phase must change a file for RIFT, and that change is then one row in `docs/runtime-provenance.md`.
- Evidence comes from the app's own state, never from a guess: rotations, exit IPs and buckets are read from `egress.json`; call verdicts are read from the raw per-call output files. It stops at a line that would carry a provider key or proxy credential, which is redacted rather than quoted.
- One runner, one workload: the smoke runs alone under its concurrency group and the sandbox runs one app instance. It stops at a second app instance in the same environment, which is refused, not queued.
- A check that has never failed proves nothing: every verdict check in this phase is shown red on a planted defect before it is believed green. It stops at the throwaway copy under `/tmp/red`; the project tree is never seeded.
- The PASS verdict is only as good as its recount: an independent verifier recomputes the verdict from the raw evidence and must agree with the script. It stops where raw evidence is missing, and then the result is "unverified", never PASS.

## Riskiest unknown
Does the verbatim runtime boot and pass the 25-call smoke in both environments when it lives at the RIFT repo root rather than in the template's own repository? The first try answers: (1) does the Electron app boot under Xvfb in this sandbox with every shared library present and the first probe passing within three passes on 2 cores? (2) does the heal complete here — a new rotation observed, the app bounced, the same call answered — and how long does it take? (3) does `workflow_dispatch` run the unchanged workflow from the new private repo, with the cache key and `contents: read` permission enough? When (1) is no the import is wrong or a library is missing and the fix is in the environment, not the scripts; when (2) is no the sandbox IP class is burned and the baseline records that honestly instead of a PASS; when (3) is no the workflow needs the smallest change, recorded in the provenance log.

## Asks
- [ ] 1. Fork the template into the repo and add MIT with attribution. Evidence: `LICENSE` present; the import commit message names the missing upstream license; `docs/runtime-provenance.md` names the upstream commit.
- [x] 2. Wire both workflows unchanged. Evidence: `diff -r sources/wazi-code-actions-template/.github rift/.github` prints only `Only in rift/.github/workflows: ci.yml` (the RIFT CI file); with `ci.yml` excluded the diff is empty; both workflow files parse as YAML (CI step "Workflows are valid YAML"); both are dispatchable from the new repo (`gh workflow list`).
- [ ] 3. E2E gate on a GitHub runner: `Wazi Quota Smoke calls=25` green. Evidence: a run on `taniask1988-commits/rift` with conclusion `success`, its artifact holding `summary.txt` with `calls_failed: 0` and `VERDICT: PASS`.
- [x] 4. E2E gate in the sandbox: the same smoke, 25 calls. Evidence: `receipts/phase-0/sandbox/run-3/summary.txt` with `calls_failed: 0`, recounted PASS by `scripts/smoke_evidence.py --archived`; runs 1, 2 and 4 (FAIL, 24/25 and 23/25) kept beside it.
- [ ] 5. Baseline recorded. Evidence: `docs/baseline.md` lists, for each environment, cold install seconds, app-start seconds, calls ok / healed / failed, rotations before and after, distinct exit IPs, elapsed seconds, and the run id or log each number came from.
- [ ] 6. CI on every push. Evidence: `.github/workflows/ci.yml` runs `bash -n` on every script, validates every workflow as YAML, and runs the patcher unit tests (3 of 3); one green run on the `phase-0` branch.
- [ ] 7. Proof, planted case: the independent verifier flags a false PASS. Evidence: `python3 -m unittest` reports the verifier returning FAIL for a run whose summary says PASS while one call's output lacks its marker, and PASS for the real run's files.
- [ ] 8. Proof, control: the verifier returns PASS for the real sandbox and GitHub evidence with nothing planted, and "unverified" when the per-call files are absent. Evidence: the same test run, named cases.
- [ ] 9. Packaging: a root `README.md` that says what RIFT is, what phase the repo is in, and the one command that runs the smoke locally. Evidence: the file, and the command in it run once from the repo root.
- [ ] 10. (stretch) Re-run the smoke a second time in the sandbox to record warm install seconds (cache hit path) beside the cold number.

## Scope
In: the template files at the repo root (`.github/scripts/`, `.github/workflows/wazi-*`, `docs/01`–`06`, `tasks/`), `LICENSE`, `README.md`, `.github/workflows/ci.yml`, `docs/baseline.md`, `docs/runtime-provenance.md`, `receipts/phase-0/`, and the verifier `scripts/smoke_evidence.py` with its test `scripts/test_smoke_evidence.py`.
Out: any change to the template scripts; the JSON event emitter, pattern table and `rift doctor` (Phase 1); anything in Rust (Phase 2+); the relay; the mobile app; the nightly soak.
Platforms: GitHub-hosted `ubuntu-latest` (about 4 vCPU / 16 GB) and this Linux sandbox (2 cores / 8 GB, Debian 13, no sudo). Sizes: the tarball is about 347 MB, the installed app about 778 MB, the smoke is 25 calls of at most 180 s each plus one heal retry of at most 240 s. The runtime rule is: bash, python3, curl, tar, Xvfb, and the pinned Wazi Code 3.0.0 release; nothing else is installed.
The verifier says plainly that it checks the evidence of a run that already happened; it cannot tell whether a call was answered by the right model, and it does not read the network.

## Test material
The pinned Wazi Code 3.0.0 Linux tarball (SHA-256 `409398a9…c277`, installed to `~/wazi`, outside the repo). The smoke model `opencode/deepseek-v4.1-flash-free#high`, 25 calls. Raw per-call outputs under `/tmp/wazi-smoke/` are read only, then copied into `receipts/phase-0/sandbox/` after a scan for credential patterns; the app log under `/tmp/wazi-app.log` is read for timings only and never copied whole. Nothing under `sources/` is written.

## Do not
- Never print, commit or upload a provider key, a proxy URL with a password, or a session token; the app scrubs these from its own errors and the receipts keep that.
- Do not start a second app instance in the sandbox while one is running.
- Do not edit any file under `sources/`; the upstream clones are the reference.
- Do not change the template's scripts or workflows in this phase.
- Do not push the GitHub token into any file, remote URL or commit; the pre-commit guard refuses it and the guard itself is not disabled.

## Assumptions
- The template lives at the repo root, not under `runtime/`: both workflows then run with no path edits and later upstream diffs stay clean. The brief allows either.
- The GitHub repository is named `rift` and is private, as the brief suggests.
- The 100x judge is a fresh-context subagent of the only model available in this sandbox; no other vendor exists here, so the "different vendor" preference is recorded as not available.
- `.100x/` stays git-ignored as the tool designed; durable copies of `decisions.tsv`, `project.md` and `run.json` are exported to `receipts/phase-0/` at phase end.
- The cold-start SLO comparison against bare `opencode` (the §7 bar) is not run in this phase; the baseline records the measured start and install times it needs.
- The sandbox's direct egress IP is shared and may already be near its free window; a heal on call 1 is a valid baseline result, not a failure.

## Must not break
If the smoke says PASS when a call did not answer, the owner stops trusting every proof that follows. Kind: `numbers`.

## Properties
- State: a run is `calls 1..N`, each with an output text or no output file; the verdict is PASS, FAIL or UNVERIFIED.
- Transition: `verdict(run)` is PASS exactly when every call `seq` in `1..N` has an output whose text, ANSI-stripped, holds a line equal to `SMOKE-<seq>`, and `N` is at least 1.
- Precondition: `summary.txt` names a whole `calls` count `N` that matches the number of per-call files checked.
- Postcondition: when the verdict is PASS the count of answered calls equals `N`; when any call is unanswered the verdict is FAIL and names that call's sequence number.
- Invariant: the verifier is at least as strict as the smoke script's own check, so a run the verifier passes also passes the script (the verifier uses a whole-line match; the script uses a substring match).
- Liveness: `verdict(run)` returns for every input, with the assumption that each per-call file is at most 2 MB (truncated beyond that before matching).

## Moment
The owner watches a GitHub runner, with nobody touching it, hit the free-tier wall, rotate to a fresh exit IP, and keep answering — the summary reads `VERDICT: PASS — every call answered; quota never stopped the workload.`

## Judge focus
- Does the verifier's PASS on the sandbox evidence agree with the raw files: is there a `call_<seq>.out` for every seq from 1 to 25, each holding its own marker?
- Is the template truly unchanged: does `diff -r` against the upstream clone at `c909c57e` print nothing for `.github/`, `docs/01`–`06` and `tasks/`?
- Can every number in `docs/baseline.md` be traced to a run id or a log line named beside it?
- Does the planted case really turn the verifier red — and does the control on the real evidence stay green?
- Does the GitHub artifact hold the same shape of evidence as the sandbox copy (summary plus per-call files)?

## Stack and run
Bash and python3 scripts on the pinned Wazi Code 3.0.0 release. From the repo root on a machine with Xvfb:

```
bash .github/scripts/install_wazi_cli.sh
bash .github/scripts/start_wazi_app.sh
WAZI_SMOKE_CALLS=25 bash .github/scripts/wazi_quota_smoke.sh
python3 scripts/smoke_evidence.py /tmp/wazi-smoke
```

## Modifiers
none

## Pre-flight
Goal: fork the template verbatim and prove the 25-call quota smoke green on a GitHub runner and in the sandbox, with the baseline written down.
Asks: 10 (import + MIT, workflows unchanged, GitHub smoke, sandbox smoke, baseline, CI on push, planted-case proof, control proof, README, warm-install stretch).
Moment: a runner hits the free-tier wall, rotates to a fresh exit IP and keeps answering, untouched.
Riskiest unknown: does the unchanged runtime boot and heal from the RIFT root layout in both environments?
Must not break: a PASS verdict when a call did not answer. Kind numbers; properties: state, transition, precondition, postcondition, invariant, liveness on the evidence verifier.
Number phrases: none. Time: this session.
Review: a fresh-context judge of the only model here (zai/glm-5.4), so the look is a labeled self-review.
Assumption: template at repo root, not `runtime/`.
Assumption: CI on every push is a plain ask of this phase.
Call 100x-setup to change the judge. Call 100x-continue to pick this run up in another chat.

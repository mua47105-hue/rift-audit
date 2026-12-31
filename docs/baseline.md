# Baseline — phase 0

Every number names the run or the receipt it came from. **[O]** means read from a file kept
in this repository; **[D]** means computed from observed values, with the method stated;
**[N]** means read on the machine at the time and not kept as a file. Nothing here is a guess. The runtime is the upstream template byte for byte (`c909c57e`);
the only non-default setting in any run is named in its row.

Receipts live under `receipts/phase-0/`: `github/run-<id>/` for GitHub runs,
`sandbox/run-<n>/` for sandbox runs, plus `sandbox/install.log`, `sandbox/install-warm.log`
and `sandbox/egress.json.redacted` (a snapshot taken after run 4, with the gateway URL
removed; `egress.json` holds a loopback proxy URL with a password and is never copied
whole).

## Environments

| | GitHub runner | Sandbox |
|---|---|---|
| Machine | GitHub-hosted `ubuntu-latest` | 2 vCPU, 8 GB, Debian 13, no sudo |
| Egress | runner IP, direct until rotation | shared IP `8.212.10.159` (HK) direct, then WARP exits |
| Runs | `52984100967` (25 calls), `52991386476` (150 calls), `52994357511` (agent task) | runs 1, 2, 3 (builder), 4 (round-1 judge) and 5 (round-2 judge, stopped) |

## Install (`install_wazi_cli.sh`)

| Measure | GitHub | Sandbox | Source |
|---|---|---|---|
| Cold install, wall time | 14 s [O] | 12.4 s [O] | run `52984100967` step; `sandbox/install.log` |
| Warm install (cache hit), wall time | 3.0 s [O] | 0.40 s [O] | run `52991386476` step; `sandbox/install-warm.log` |
| Cache restore step before a warm install | 14 s [O] | n/a | run `52991386476` steps |
| SHA-256 gate | OK [O] | OK [O] | logs |
| Patches applied / Windows paths remaining | 10 / 0 [O] | 10 / 0 [O] | `sandbox/install.log` |
| Version gate | `opencode v3.0.0` [O] | `opencode v3.0.0` [O] | `sandbox/install.log` |
| Installed size | not measured | 778 MB [N] | `du -sh ~/wazi/app`, run once; the round-2 judge's `cold-install.log` in `run-5-judge/` records 780 MB from a clean install |

## App start (`start_wazi_app.sh start`)

| Measure | GitHub | Sandbox | Source |
|---|---|---|---|
| Cold start, 25-call run: launch → probe passed | 14 s, pass 1 [O] | 12.9 s, pass 1 [O] | run step; `sandbox/run-1/sandbox-smoke.log` |
| Cold start, 150-call run | 76 s: pass 1 hit the free-tier wall, the app rotated, the script bounced, pass 2 passed [O] | not repeated | `github/run-52991386476-calls150/github-smoke.log` |
| Warm start (app already running) → probe passed | not measured | 3.5 s, pass 1 [O] | `sandbox/run-2/sandbox-smoke.log` line 5 (`real 0m3.476s`) |
| Egress at start | `routing=True autoRotate=True` [O] | same [O] | logs |

The brief's "first probe may need the built-in bounce" happened once, on GitHub in the
150-call run, and `do_start`'s three-pass design recovered it on pass 2.

## Quota smoke (`wazi_quota_smoke.sh`, `deepseek-v4.1-flash-free#high`)

"Wall hits" counts calls that printed the free-tier message. "Healed" is the script's own
count: the wall hit, the heal verified, the same call answered.

| Run | Environment | Calls | ok | healed | failed | Wall hits | Rotations during run | Exit used for most calls | Elapsed | Script | Recount |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `52984100967` | GitHub, 25 calls | 25 | 25 | 0 | 0 | 0 | 0 → 0 | direct | 74 s [O] | PASS | PASS [O] |
| run 3 | sandbox, 25 calls, `WAZI_ROTATION_WAIT_S=900` | 25 | 25 | 0 | 0 | 0 | 9 → 9 | one WARP exit | 83 s [O] | PASS | PASS [O] |
| `52991386476` | GitHub, 150 calls | 150 | 147 | 1 | 2 | 3 | 2 → 8 | see below | 885 s [O] | FAIL | FAIL, calls 93 and 139 [O] |
| run 1 | sandbox, 25 calls, defaults | 25 | 22 | 2 | 1 | 3 | 0 → 6 | see below | 462 s [O] | FAIL | FAIL, call 18 [O] |
| run 2 | sandbox, 25 calls, defaults | 25 | 23 | 0 | 2 | 1 | 6 → 8 | — | 483 s [O] | FAIL | FAIL, calls 15 and 16 [O] |
| run 4 (judge, round 1) | sandbox, 25 calls, defaults | 25 | 24 | 0 | 1 | 1 | 9 → 10 | — | 512 s [O] | FAIL | FAIL, call 7 [O] |
| run 5 (judge, round 2) | sandbox, 25 calls, defaults, stopped by hand after 12 calls | 12 | 5 | 0 | 7 | 2 | 10 → 1 (rolling window) | — | about 22 min [O] | no summary (stopped) | UNVERIFIED (no summary); 8 of 13 call files lack their marker (call 13 was cut off mid-call) [O] |

Each recount is `python3 scripts/smoke_evidence.py <receipt> --archived`; the receipt's
`evidence-verdict.json` holds the result. The "Rotations during run" column is the script's
own reading of `rotations[]` in `egress.json`, which the app keeps as a rolling window of
roughly the last hour; a count that falls during a run (sandbox run 5 would have read
"10 -> 1") means old entries expired, not that a rotation was undone. `history[]` keeps
every exit and is the better count; the phase-1 event stream will use it.

**Window size on a fresh IP [D].** GitHub run `52991386476` answered calls 1–47 on the
runner's own IP, then call 48 hit the wall [O]. That is ~47 calls for the `#high` variant,
below the ~100 the brief quotes for lighter calls. After the heal, calls 49–92 answered on
one WARP exit (44 calls) before call 93 hit the wall again [O].

**Per-call cadence [D].** GitHub, 25 calls: 74 s / 25 = 3.0 s per call. Sandbox, warm and
direct: run 2's calls 1–14 finished between 22:52:31 and 22:53:09 [N] (output-file mtimes
in the live folder, read once and not kept) = 38 s / 13 intervals = 2.9 s per call.

**Exit IPs per run [O].** The script's `exit_ips_seen` line is the app's cumulative
history, not the run's own exits, so it is not used here. Per run, from the `[wazi-app]`
log lines: run 3 used one exit (`2a09:bac5:3981:2e1e::498:40`, WARP WireGuard) for all 25
calls. Run 1's heals landed on `104.28.215.68` (MASQUE) for calls 2–16 and on
`8.212.10.159` (Direct, the sandbox's own IP) for call 17; its third heal ended on
`2a09:bac5:3982:2e1e::498:23` (WireGuard). The 150-call GitHub run rotated through six
exits: two IPv4 MASQUE and four IPv6 WireGuard or MASQUE addresses
(`github/run-52991386476-calls150/summary.txt`, `exit_ips_seen`).

## Heal timing

**GitHub, measured [O].** The kept log `github/run-52991386476-calls150/github-smoke.log`
carries a timestamp on every line:

| Call | Wall hit | Heal ended | Seconds | Outcome |
|---|---|---|---|---|
| 48 | 15:36:52.69Z (line 66) | 15:37:48.08Z (line 71) | 55 | healed: rotation, bounce, probe passed, same call answered |
| 93 | 15:41:00.90Z (line 116) | 15:42:54.65Z (line 122) | 114 | failed: probe exit 1 with empty output after the bounce (F1) |
| 139 | 15:45:56.58Z (line 168) | 15:47:53.01Z (line 174) | 116 | failed: same signature (F1) |

**Sandbox, derived [D].** The sandbox logs carry no per-line timestamps. For run 1 the
app's rotation timestamps are in `sandbox/egress.json.redacted` (`rotations[]`, epoch ms)
[O] and the smoke started at 22:44:06 +08:00 [O] (`run-1/sandbox-smoke.log`): rotations
at +108, +151, +257, +285, +333 and +438 s. Heal 1 (call 1) was verified after the
rotation at +151 s; heal 2 (call 17) 28 s after the rotation at +257 s. Rotations 1 and 2
both landed on `104.28.215.68` with `ok: true` [O]; why the app rotated twice to the same
exit is not known. Exact per-heal wall time in the sandbox is **not known**; the phase-1
event stream exists to make it an observation.

## Upstream claim versus this fork

The template's own documentation reports a 150-call hammer that ended `PASS — 150/150, 0
failed (147 direct + 3 post-heal)` with heals of about 50 s each (`docs/02-QUOTA-MODEL.md`,
lines 59 and 64), and `BRIEF.md` section 2.4 asks phase 0 to reproduce it. It did not
reproduce on 2026-12-31:

| | Upstream report | This fork, run `52991386476` |
|---|---|---|
| Calls answered | 150 of 150 | 148 of 150 (147 on first try, 1 healed) |
| Wall hits healed | 3 of 3 | 1 of 3 |
| Verdict | PASS | FAIL |
| Heal time | about 50 s each | 55 s for the heal that worked; 114 s and 116 s for the two that failed |

The two failed heals both show finding F1 below. Whether upstream's run met a friendlier
exit pool or an earlier app build is not known from the files here; the run is kept in full
under `github/run-52991386476-calls150/` for anyone who wants to look.

## Findings about the template under load

Each has the signature that identifies it. None is fixed in phase 0, which changes no
template file; all are phase-1 work items (`.100x/decisions.tsv`, the `pivot` row).

| # | Finding | Signature | Seen in |
|---|---|---|---|
| F1 | `do_heal` bounces once and probes once. When the post-bounce probe fails for a non-quota reason, the heal returns failure and the call is marked FAILED; there is no second probe, unlike `do_start`'s three passes. | `[wazi-app] probe failed (exit 1); last lines:` followed by nothing, then `heal completed but the probe did not pass (verdict=3)` | GitHub `52991386476` calls 93 and 139; sandbox run 1 call 18; run 2 call 15. Four of the seven post-bounce heal probes across both environments failed with this signature (the eighth heal, sandbox run 4, failed differently: F4). |
| F2 | A non-quota transient on the call right after a rotation is not retried: only the free-limit verdict triggers a heal. | `ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway` → `FAILED (verdict=3)` | sandbox run 2 call 16 |
| F3 | After a bounce with every candidate burned, the loopback gateway (`:13430`) resets connections (`http_code 000` in 2 ms [O]) while the engine's own port still answers, so `wait_for_service` passes and every engine request then fails. The app logs `egress health rotation fell back to usage reset without starting { status: 'missing' }`. | gateway `000`; engine probes timing out at 120 s [O] | manual bounce in the sandbox at 23:02; recovered by itself at 23:14:18 (about 12 min) |
| F4 | The default rotation wait (`WAZI_ROTATION_WAIT_S=240`) can be shorter than the app's time to a fresh exit under heavy burn, so `do_heal` gives up waiting and bounces into F3. | `no new egress rotation observed within 240s`, then a probe that times out (`exit 124`) | sandbox run 4 call 7 |
| F6 | F4 then F3 inside the smoke itself: one heal that times out waiting for a rotation bounces the app into a state where the gateway refuses tunnels, and every later call then fails at 90–180 s each. Nothing stops the run; Ctrl-C is the only stop. | `no new egress rotation observed within 240s`, `probe failed (exit 124)`, then call after call with `ERR_PROXY_TUNNEL … 502 Bad Gateway` | sandbox run 5: calls 7, 8, 9, 10 and 12 after call 6's failed heal (runs 1, 2 and 4 did not reach it: each had one or two failed calls and the rest answered) |
| F5 | Nothing stops two smokes from writing the same evidence folder, and an interrupted run leaves the previous run's `summary.txt` beside new call files. | a summary older than the call files beside it | found by the round-1 judge; the verifier now refuses it (`--archived` opts out for copies) |

**Cost of a failed call under exhaustion [D].** Sandbox run 4 spent 512 s on 25 calls of
which 24 answered at about 2.9 s each, so its one failed call cost about 440 s: a 240 s
rotation wait, a 120 s probe timeout and a bounce. In run 5 the cascade set in: after the
first failed heal, each later call took 90–98 s to fail [O] (`run-5-judge/README-run.log`).
Had that run continued, its 25 calls would have taken about 45 minutes; a 150-call run in
that state would run for hours, past the smoke workflow's 90-minute timeout, and the script
has no stop after repeated failures. Default-setting sandbox runs: 0 of 4 green.

**What the engine did right, in the same runs.** On GitHub the heal completed once inside
the 150-call run (call 48: rotation, bounce, probe passed, same call answered) and 44 more
calls followed on the new exit. In sandbox run 1 two heals completed (calls 1 and 17).
`do_start` recovered a wall hit on its second pass (GitHub, 150-call run). After the
broken-gateway state the app's own watchdog found a fresh exit with no intervention (F3).
On a fresh runner IP and on a fresh WARP exit, every call answered (the two PASS runs).

## Agent task workflow (`wazi-agent-task.yml`)

Dispatched once from this repository so that the second template workflow is exercised,
with `task_file=tasks/example-task.md`, `turns=1`, `budget_minutes=5` (run `52994357511`):
1 of 1 turn answered in 129 s, 18 tool uses, no wall hit, verdict PASS [O]
(`github/run-52994357511-agent-task/summary.txt`). The default six-turn configuration was
not run.

## What this baseline does not cover

- A run that ends PASS **and** contains a heal. The two PASS runs never hit the wall;
  every run with two or more wall hits ended FAIL because of F1.
- Exact per-heal wall time in the sandbox (the GitHub heal times above are measured from
  the kept log; the sandbox ones are derived).
- Any RIFT code of its own beyond the evidence verifier: the bridge, relay and mobile app
  are later phases.

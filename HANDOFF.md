# Handoff: read this first

You are building `taniask1988-commits/rift`. This repository is an independent audit of your work and the fixes that came out of it, already merged onto your own `phase-1` branch. Everything here can be merged or cherry-picked; nothing was pushed into your repository.

**One command to take everything:**

```bash
git remote add audit https://github.com/mua47105-hue/rift-audit.git
git fetch audit
git merge audit/main          # or: git cherry-pick <the commits listed below>
```

## The branches here

| Branch | What it is |
|---|---|
| `main` | **The integrated result.** Your `phase-1` head (`af66300`) plus the fixes described below. Start here. |
| `upstream-phase-1` | Your `phase-1` exactly as you pushed it, for comparison |
| `upstream-main` | Your `main` at `33b3d5c` (tag `phase-0`) |
| `audit/heal-before-merge` | The audit's heal fixes before they were merged with yours |
| `audit/phone-link` | The phone link before it was merged |

## What was wrong

### In `main` as pushed (Phase 0 only)

The repository contained Phase 0 of the seven in `BRIEF.md`. There was no relay, bridge, protocol, daemon or phone-side code. Phase 0 itself is sound: its checks reproduce (patcher 3/3, verifier 41/41, property model over 27,864 states) and it found six real defects in the template's heal. The full audit is [docs/audit-2027-01-01.md](docs/audit-2027-01-01.md).

### In your `phase-1` branch

An independent agent verified it without either verifier's help. The good parts are real: the 150/150 hammer receipt holds up (150 outputs each with their own marker, four heals of 43–169 s), the pattern table is well designed, and the event schema and its verifier are a good idea.

| # | Problem | Evidence |
|---|---|---|
| 1 | **A heal gives up when the new exit is also out of quota.** After the bounce, a probe that reports the wall ends the heal with `heal.failed verdict=2`, and the caller marks the call failed. | `start_wazi_app.sh` on `upstream-phase-1:367` breaks on any verdict other than 3. A real heal on 2027-01-01 needed a **second** rotation: the first WARP exit was itself burned. See `docs/audit/heal-live-events.jsonl`. |
| 2 | **A dead gateway can be reported as healthy.** `wait_for_gateway \|\| true` continues after a timeout; success then depends only on the probe. `wait_for_service` is satisfied by the engine port alone. | `start_wazi_app.sh:334,354` on `upstream-phase-1`. After every real bounce the gateway refuses tunnels for 20–55 s. |
| 3 | **Rotation wait is 240 s and cannot recognise a rotation that already happened.** | `start_wazi_app.sh:33,160-175`. A rotation by the app's own watchdog during the wait is missed. |
| 4 | **The stop rule counts total failures, not consecutive ones,** though its comment and its `consecutive_fails` field say "in a row". Three scattered failures in a 150-call run stop the run. The counter is never reset on success. | `wazi_quota_smoke.sh:170-209` on `upstream-phase-1`. |
| 5 | **`verify/test_heal.sh` does not run as shipped** (it needs a path that is not in the repository) and **is flaky when it does**: one pass in three. Its fake app leaves watcher processes behind that its own cleanup never matches, and each leftover appends a rotation the next time the trigger fires. | Three runs on `upstream-phase-1`: exit 1, 0, 1, with `rotation.observed to: got '2', want '1'`. |
| 6 | **The event writer has no redaction.** About twenty call sites are fed from `egress.json` or `service.json`. The receipt happens to contain no credential. | `rift_events.sh:21-39` on `upstream-phase-1`. |
| 7 | **The agent runner has no stop rule,** and the heal probe uses a different model variant from the workload it verifies. | `run_agent_task.sh` on `upstream-phase-1`; probe model without `#high`. |
| 8 | **Nothing under load had been tried.** Two runners that hit the wall together each ran a full heal, bouncing the one shared engine twice. | Shown with a failing harness case, then fixed (below). |

### Found by running it for real (this repository)

Eight real coding tasks at once through the quota runtime, for 39 minutes ([docs/soak](docs/soak/README.md)). Everything below was reproduced with a failing harness case before it was fixed.

| # | Problem | Evidence |
|---|---|---|
| 9 | **A turn ran out of attempts while every heal succeeded.** Each wall hit used one of four attempts. Three turns were marked failed at the instant a heal verified. | `docs/soak/run2-before-load-fixes/events.jsonl` at 323–338 s; worker 6's log: four attempts, four walls, four "heal verified". |
| 10 | **A one-call probe was believed where a twenty-call turn fails.** A healer that waited for another's heal probed, passed, and called it healed — on the exit the caller had just burned. | Same events: `heal.coalesced` then `heal.verified coalesced=true` on `104.28.247.70`, the exit that had just failed the turn. |
| 11 | **After a failed probe, the next wait compared against a stale exit**, said the rotation had already happened, and bounced back onto the burned exit. One of three passes wasted. | Same events, heal 1 (171 s, three passes). |
| 12 | **A transient retry went out 5 s after a failure, into the 20–55 s window in which the gateway refuses tunnels after a bounce.** It failed again and cost an attempt. Each bounce killed every turn in flight (137 s of work lost in one worker). | Same events at 609–676 s; worker 4's log. |
| 13 | **A failure caused by another runner's bounce was answered with another bounce.** | Harness case "a second transient failure that overlapped another runner's bounce". |
| 14 | **The free tier is a window of about an hour per exit, and the runtime did not know.** The engine's failure event carries `retryAfterMs` of 61–74 minutes. The app can reach a small pool of exits; with eight workers every candidate was spent within the hour. The heal then waited the full 600 s for a rotation that was never coming (the app's own search had ended `healthy: false`), bounced, and found every candidate burned. | `docs/soak/run2-before-load-fixes/retryAfterMs.txt`; `docs/soak/run3-pool-empty/` (the app's log and the run's events). |
| 15 | **Eight turns resuming together spend a whole window on eight half-finished turns.** | Reasoned from 14 and the run-2 trace (many turns in flight at each wall); the fix is measured in run 4. |

## What `main` here does about it

The merge kept **your conventions** and put the audit's logic behind them:

- **Your event schema is the only one.** Every script writes through your `rift_emit`, with your names. Every new event is in [docs/events.md](docs/events.md) and in the verifier's schema, and the harness proves the verifier accepts what the scripts write.
- **Your pattern table is the only one.** A 429 is the wall only with quota wording near it, as you designed.
- **Your transient retry is the rule.** Any non-quota failure gets one retry after a settle.
- **From the first audit, each with a harness case:** the heal continues past a failed probe and past a wall verdict (up to three passes); "healthy" requires the egress gateway to accept a tunnel; the rotation wait is 600 s and is skipped at once when the exit already changed; the stop rule counts consecutive failures; the event writer understands typed fields and redacts credential-shaped values.
- **Under load:**
  - A heal holds a cross-process lock. A second healer waits and then only probes (`heal.coalesced`), so the engine is bounced once per wall. A heal that failed is not repeated by those who waited (`heal.not_repeated`).
  - A coalesced heal on the exit the caller burned is not trusted: the healer waits for a rotation itself (`heal.coalesced_declined`).
  - After a failed probe, "new rotation" means newer than that probe.
  - An attempt that hit the wall does not count against `TASK_HEAL_RETRIES` when its heal brought an exit the turn had not used (`turn.fresh_exit`), within `TASK_HEAL_TIME_BUDGET_S`.
  - A transient retry waits for a heal in progress first (`call.retry.heal_wait_s`). An attempt that died under another runner's bounce is retried once per turn instead of bounced (`collateral=true`).
  - **Turn slots:** at most `RIFT_MAX_ACTIVE_TURNS` (3) turns use the engine at once, per machine. A runner killed while it holds a slot frees it at once; a slot file that cannot be opened is reported once and the limit is dropped.
  - **A turn's verdict comes from the engine's last error event** of that attempt. A tool's output that happens to contain a word like "moderation" no longer turns a real wall into a final "content-filter refusal". An attempt that ends with tool calls but no final text counts as work done.
  - **A pause needs evidence from the turn's own heal.** A `heal.failed` from an earlier run or an earlier window in the shared events file does not put a turn to sleep. The heal's failure counts when its probes said the wall; or when it failed for another reason while the app's own exit search had found nothing *and* the engine's host cannot be reached through the gateway at that moment (seen live: after a bounce the proxy refused every tunnel for the model's host for eight minutes, the probes printed nothing, and bouncing again could not help). A tunnel that is open means: retry.
  - **The gateway check asks the engine's own host too.** The generic tunnel probe (a CDN trace) answered 200 while every request to the model's host was refused with 502. With an `opencode/…` model, `opencode.ai` must answer through the proxy before the service is called ready; with another provider, set `RIFT_GATEWAY_ENGINE_URL` to its host.
  - **A healer waiting for the lock waits for a whole heal** (3420 s by default, derived from the knobs) instead of giving up at 900 s and retrying into the middle of the bounces it was waiting out.
  - **When no exit has quota:** the heal's wait stops as soon as the app's own search has ended without a healthy exit (`rotation.stalled`), and the runner pauses the turn until the window resets (`run.quota_pause`, from the engine's `retryAfterMs`), then continues for free.
- **The phone link** (relay, bridge, phone simulator) lives under `rift/`; see [rift/README.md](rift/README.md).
- `verify/test_heal.sh` runs as shipped (CI clones the template), passes three runs out of three, and its fake app's watcher is cleaned up. Two of its expectations changed on purpose: the wall-after-rotation scenario now expects a second pass, and the first-probe scenario no longer demands byte-identical output with the template.

## Evidence

| Claim | How it was checked |
|---|---|
| Heal and load fixes | `scripts/test_quota_heal.sh`: 59 cases, real scripts on a fake runtime, no network; the strict verifier runs on every case's events. Each fix has a case that failed before it, and a case for what must *not* happen (the circuit breaker still trips; nothing pauses without a reset time, or after a heal that failed for another reason; an app that alternates between two burned exits does not make attempts free). |
| Your tests still pass | `verify/test_heal.sh` against the upstream template (3 of 3 runs here; a reviewer who used a different reference script saw one failure in three, in scenario S2), `verify/test_patterns.sh` 26 cases, `scripts/test_events_evidence.py` 19, the Phase 0 checks unchanged |
| Your receipt still verifies | `scripts/events_evidence.py` and `scripts/smoke_evidence.py` both PASS on `receipts/phase-1/sandbox/hammer` |
| A real wall, healed | `docs/audit/heal-live-events.jsonl`: the first WARP exit burned too, second pass recovered, 70 s |
| Lock on the real app | A real heal through the lock: taken, real bounce, gateway waited out, verified in 47 s, lock released |
| Eight workers on one engine | `scripts/soak_concurrent.sh 8 6`, real coding tasks with tools. Run 1 (no wall): 8/8. Run 2 (before the load fixes): 3 turns lost, 9 bounces for 33 wall hits, 0 of 8 finished in 39 minutes. Run 4 (after): 46 of 48 turns answered and none lost in 4 h 09 min; 5 heals (none overlapping) for 6 wall hits, 5 pauses for the hourly window; see [docs/soak/README.md](docs/soak/README.md), including what it showed that the code did not yet handle |
| Phone link, live | A phone prompt answered by the real model through relay and bridge; a duplicate send, a dropped connection and a relay restart each produced exactly one run |
| Independent comparison | A separate agent, given the two branches unlabelled, preferred the integrated branch on the heal, readiness, rotation wait and stop rule, and your branch on the event stream — which is why the event stream was fixed |
| Second independent review | A separate agent reviewed the load fixes with no access to the author's reasoning and reproduced nine defects on a private copy (a killed runner holding its turn slot; a pause taken when quota existed and ending before the reset; "fresh exit" satisfied by two alternating exits; a failed heal over-generalised to every waiter; the stall detector reading only the log's tail; events the strict verifier rejects; and more). All are fixed in the commits after "Under load", each with a case. Its report is summarised in `docs/soak/README.md` and the commit messages. |
| Third and fourth independent reviews | Two further agents reviewed the later fixes with no access to the author's reasoning. Defects they reproduced (a pause from another run's old `heal.failed`; a tool's output turning the wall into a refusal; a "not repeated" rule defeated by a rotation; a harness case that killed a live soak's worker) are each fixed with a case. Summarised in `docs/soak/README.md`. |
| On GitHub runners | This repository's CI runs every suite on GitHub's own runners at each push. Five runs failed there for reasons that never or hardly appeared here: two runners not asking at the same moment on a two-core machine, a negative duration from a clock step, a duration disagreeing with its own timestamps, a time bound too tight for a slow runner, and a case that read a setting an earlier case had left behind. Each is fixed; the run for the published commit is green. See the Actions tab of `mua47105-hue/rift-audit`. |

### Not proven

- No live quota run has happened on a GitHub runner. The Wazi app itself has only run in one Linux sandbox; on GitHub's runners only the test suites have run (see above).
- The bridge's own heal trigger (it starts the heal when a run hits the wall) is unit-tested only.
- `docs/audit/heal-live-events.jsonl` is evidence from the first audit, recorded before your event schema existed; the strict verifier rejects it for that reason, not because the heal failed.
- Quota walls are unpredictable: one exit served more than 300 model calls without one, another was exhausted on arrival. The hour-long window was measured on one model (`deepseek-v4.1-flash-free`) on one day.
- The turn-slot limit of 3 is a judgement, not a measurement.

## Next, in order

1. Merge or cherry-pick `audit/main` into your `phase-1`. If your branch has moved since `af66300`, expect conflicts only in `start_wazi_app.sh`, `wazi_quota_smoke.sh` and `run_agent_task.sh`.
2. Run the full CI; it now includes every suite.
3. Run a quota smoke and the relay workflow on a real runner.
4. Keep the event schema and `docs/events.md` in step: the verifier rejects what the documentation does not list, on purpose.

## Commands

```bash
bash scripts/test_quota_heal.sh                            # 59 cases, about 10 minutes, no network
# (not on a machine where a live heal may run at the same time: a live bounce
#  stops every process named like the app, the harness's fake app included)
RIFT_CASE_ONLY="<words of a title>" bash scripts/test_quota_heal.sh   # one case in seconds
UPSTREAM_START_SCRIPT=<template>/.github/scripts/start_wazi_app.sh bash verify/test_heal.sh
python3 -m unittest discover -s rift/tests -t .            # phone link, 60 tests
python3 -I scripts/events_evidence.py <events.jsonl>        # verify a run's events
WAZI_HOME=<app dir> bash scripts/soak_concurrent.sh 8 6 /tmp/soak   # real work, needs the app running
python3 scripts/soak_report.py /tmp/soak/events.jsonl
```

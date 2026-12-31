# Baseline — phase 0

Every number names the run or log it came from. **[O]** means read from a file the run
wrote; **[D]** means computed from observed values, with the method stated. Nothing here
is a guess. The runtime is the upstream template byte for byte (`c909c57e`); the only
non-default setting in any run is named in its row.

## Environments

| | GitHub runner | Sandbox |
|---|---|---|
| Machine | GitHub-hosted `ubuntu-latest` (run `52984100967`) | 2 vCPU, 8 GB, Debian 13, no sudo |
| Egress | fresh runner IP, direct | shared IP `8.212.10.159` (HK) direct, plus WARP exits once rotation starts |
| Evidence | artifact `wazi-quota-smoke-52984100967` | `receipts/phase-0/sandbox/run-{1,2,3}/` |

## Install (`install_wazi_cli.sh`)

| Measure | GitHub | Sandbox | Source |
|---|---|---|---|
| Cold install wall time | 14 s [O] | 12.4 s [O] | step duration; `time` in the sandbox log |
| Cache state before install | miss (restore step 0.0 s, download ran) [O] | n/a (first install) | run steps |
| SHA-256 gate | OK [O] | OK [O] | logs |
| Patches applied / Windows paths remaining | 10 / 0 [O] | 10 / 0 [O] | logs |
| Version gate | `opencode v3.0.0` [O] | `opencode v3.0.0` [O] | logs |
| Installed size | not measured | 778 MB [O] | `du` |

Warm install (cache hit path) was not measured in either environment; the GitHub cache
was a miss on this first run. It stays open as the phase's stretch ask.

## App start (`start_wazi_app.sh start`)

| Measure | GitHub | Sandbox | Source |
|---|---|---|---|
| Cold start: launch → `FC_OK` probe passed | 14 s, pass 1 [O] | 12.9 s, pass 1 [O] | step duration; sandbox log |
| Warm start: app already running → probe passed | not measured | 3.5 s, pass 1 [O] | run-3 log |
| Egress at start | `routing=True autoRotate=True`, direct [O] | same [O] | logs |
| Service | live on `service.json` URL [O] | `127.0.0.1:49374` [O] | status |

The brief's "first probe may need the built-in bounce on a 2-core box" did not occur
in either environment: every start passed on pass 1.

## Quota smoke (`wazi_quota_smoke.sh`, 25 calls, `deepseek-v4.1-flash-free#high`)

| Run | Environment | ok | healed | failed | rotations | exit IPs seen | elapsed | Script verdict | Recount (`scripts/smoke_evidence.py`) |
|---|---|---|---|---|---|---|---|---|---|
| `52984100967` | GitHub | 25 | 0 | 0 | 0 → 0 | 1 (direct) | 74 s [O] | PASS | PASS, 25 markers [O] |
| sandbox run 1 | sandbox, defaults | 22 | 2 | 1 | 0 → 6 | 5 | 462 s [O] | FAIL | FAIL, call 18 [O] |
| sandbox run 2 | sandbox, defaults | 23 | 0 | 2 | 6 → 8 | 7 (cumulative) | 483 s [O] | FAIL | FAIL, calls 15, 16 [O] |
| sandbox run 3 | sandbox, `WAZI_ROTATION_WAIT_S=900` | 25 | 0 | 0 | 9 → 9 | 8 (cumulative) | 83 s [O] | PASS | PASS, 25 markers [O] |

Run 3 hit the wall zero times, so its longer rotation wait was never used; the setting
is recorded because it was set, not because it changed the outcome.

**Per-call cadence [D].** GitHub: 74 s / 25 calls = 3.0 s per call. Sandbox, warm and
direct: run 2's calls 1–14 finished between 22:52:31 and 22:53:09 [O] (output-file
mtimes) = 38 s / 13 intervals = 2.9 s per call.

**Exit IPs [O]** (from each run's `summary.txt`, `exit_ips_seen`): run 3 saw
`104.28.215.68`, `2a09:bac5:3983:263c::3cf:c`, `8.212.10.159`, `2a09:bac5:3982:2e1e::498:23`,
`2a09:bac1:31e0::3cf:51`, `2a09:bac5:3981:2e1e::498:6f`, `2a09:bac5:3981:2646::3d0:2e`,
`2a09:bac5:3981:2e1e::498:40` — three IPv4 and five IPv6 exits across MASQUE, WireGuard
and direct transports.

## Heal timing (sandbox run 1) [D]

The smoke log has no per-line timestamps, so heal durations are derived from the
rotation timestamps the app wrote to `egress.json` [O], relative to the smoke start at
22:44:06 [O]:

| Rotation | At | Seconds since smoke start | Seconds since previous rotation |
|---|---|---|---|
| 1 | 22:45:54 | 108 | 108 |
| 2 | 22:46:37 | 151 | 43 |
| 3 | 22:48:23 | 257 | 106 |
| 4 | 22:48:50 | 285 | 27 |
| 5 | 22:49:38 | 333 | 48 |
| 6 | 22:51:23 | 438 | 105 |

Each verified heal needed two rotations (the first candidate was itself burned): heal 1
completed after rotation 2 (≥ 151 s after the wall hit on call 1), heal 2 after rotation 4
(285 − 257 = 28 s between its two rotations). The brief's "~50 s per heal" was measured
on fresh runner IPs; on this shared sandbox the time between rotations ranged from 27 s to
108 s because most candidates were rejected before one passed the strict probe. Exact
per-heal wall time is **not known** for phase 0; phase 1's event stream exists to make it
an observation rather than a derivation.

## Findings in the sandbox under exit-pool exhaustion

These occurred only in the sandbox, where the direct IP and most nearby WARP exits were
already burned (18 quota buckets by 23:14). They are facts about the template's behaviour
under load, each with the signature that identifies it; none is fixed in phase 0, which
changes no template file.

| # | Finding | Signature | Seen in |
|---|---|---|---|
| F1 | `do_heal` bounces once and probes once. When the post-bounce probe fails for a non-quota reason, the heal returns failure and the call is marked FAILED; there is no second probe, unlike `do_start`'s three passes. | `[wazi-app] probe failed (exit 1); last lines:` followed by nothing, then `heal completed but the probe did not pass (verdict=3)` | run 1 call 18; run 2 call 15 |
| F2 | A non-quota transient on the call right after a rotation is not retried: only the free-limit verdict triggers a heal. | `ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway` → `FAILED (verdict=3)` | run 2 call 16 |
| F3 | After a bounce with every candidate burned, the loopback gateway (`:13430`) resets connections (`http_code 000` in 2 ms [O]) while the engine's own port still answers, so `wait_for_service` passes and every engine request then fails. The app logs `egress health rotation fell back to usage reset without starting { status: 'missing' }`. | gateway `000`; engine probes timing out at 120 s [O] | manual bounce at 23:02; recovered by itself at 23:14:18 (≈ 12 min) |
| F4 | The default rotation wait (`WAZI_ROTATION_WAIT_S=240`) is shorter than the app's time to a fresh exit under heavy burn, so `do_heal` gives up waiting and bounces into F3. | `no rotation observed` or a rotation that arrives too late to help | run 2 call 15 (rotation 7 at 22:51:23 preceded the wall hit at ≈ 22:53:12) |

What the engine did right, in the same runs: two heals rotated to fresh, probe-verified
exits and the same call then answered (run 1, calls 1 and 17); after the broken-gateway
state the app's own watchdog found a fresh exit with no intervention (F3, 23:14:18); and
on that exit the next 25 calls all answered (run 3).

## What this baseline does not cover

- A heal that completes inside the smoke on the GitHub runner: the fresh runner IP never
  hit the wall, so the GitHub heal path is unproven by this phase.
- Warm install time in either environment.
- Any RIFT code of its own beyond the evidence verifier: the bridge, relay and mobile
  app are later phases.

# RIFT

**The Wazi Code desktop app runs headless inside GitHub runners and Linux sandboxes as a
self-healing, quota-proof engine — and your phone is the remote control for the agents
running in CI.**

RIFT's heart is the **quota engine**: when the free-tier per-IP window trips, the app
rotates to a fresh, probe-verified exit IP and heals in about a minute, unattended.
RIFT does not rebuild that engine. It runs the real Wazi Code 3.0.0 app under Xvfb, lets
it own the engine and the egress, and orchestrates around it.

> **Status: phase 0 of 7 — baseline fork and smoke.** The runtime is the upstream
> template, byte for byte. The bridge daemon, relay server and mobile app come in later
> phases. See [`BRIEF.md`](BRIEF.md) for the complete plan.

## What is here

| Path | What it is |
|---|---|
| [`BRIEF.md`](BRIEF.md) | The complete, self-contained build brief: architecture, reuse inventory, phases, bars. |
| `.github/scripts/` | The quota-engine runtime: install, patch, start/bounce/heal, the attached engine call, the multi-turn runner, the quota smoke. |
| `.github/workflows/wazi-*.yml` | `Wazi Quota Smoke` (the e2e proof) and `Wazi Agent Task` (autonomous multi-turn runs). |
| `.github/workflows/ci.yml` | Fast checks on every push: shell syntax, workflow YAML, patcher tests, evidence-verifier tests. |
| `scripts/smoke_evidence.py` | Independent recount of a smoke run from its raw evidence. Never trusts the script's own verdict. |
| [`docs/baseline.md`](docs/baseline.md) | Measured baseline numbers, per environment, each traceable to a run. |
| [`docs/runtime-provenance.md`](docs/runtime-provenance.md) | Exactly what was taken from upstream, at which commit, and every change since. |
| `docs/01`–`docs/06` | The template's own architecture, quota model, usage, patch notes, troubleshooting and factory patterns. |
| `receipts/phase-N/` | Durable evidence per phase: decisions, 100x receipts, smoke artifacts. |

## Run the smoke locally

On a Linux machine with `Xvfb`, `curl`, `python3` and about 1 GB of disk:

```bash
bash .github/scripts/install_wazi_cli.sh        # download 3.0.0, verify SHA-256, patch, stage
bash .github/scripts/start_wazi_app.sh          # Xvfb + Electron + background service + egress
WAZI_SMOKE_CALLS=25 bash .github/scripts/wazi_quota_smoke.sh
python3 scripts/smoke_evidence.py /tmp/wazi-smoke   # independent recount; exit 0 = PASS
```

The smoke answers `SMOKE-<n>` 25 times through the app's background service. Whenever a
call hits the free-tier wall, the app rotates to a fresh exit, the script bounces the app
so the engine re-binds, and the **same** call is retried. `PASS` means every call
eventually answered. Raw evidence lands in `/tmp/wazi-smoke/` (`summary.txt` and
`call_<n>.out`).

On GitHub, dispatch **Wazi Quota Smoke** from the Actions tab; it uploads the same
evidence as an artifact.

## How the heal works

```
opencode run ──attach──► background service ──► loopback egress gateway ──► verified WARP exit
                                   ▲                        ▲
                        service.json              egress.json (ground truth)
```

The engine's traffic always goes to one loopback address. A rotation is an upstream swap
behind that address; the script then bounces the app so long-lived connections re-bind
through the new exit. The app's own 2-second watchdog and ledger decide which exits are
burned (`egress.json`); the scripts only read that state and never guess.

## Honest limits

- The runtime needs Linux with Xvfb. There is no native desktop GUI in RIFT.
- Free-tier windows are keyed to the egress IP and shared with strangers on the same
  exit, so heal counts vary a lot between a fresh GitHub runner and a busy sandbox; see
  the baseline for both.
- The evidence verifier checks that each call answered with its own marker. It cannot
  tell whether the model's answer was clever, only that it arrived.

## License

MIT. The runtime is copied from `ranigain2-web/wazi-code-actions-template` (which ships
no license; its use is authorized by the project owner) — see the attribution in
[`LICENSE`](LICENSE).

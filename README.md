# RIFT

**RIFT runs the Wazi Code desktop app headless inside GitHub runners and Linux sandboxes
as a quota engine for AI coding agents, with the plan to make a phone the remote control
for agents running in CI.**

The heart is the **quota engine**: when the free-tier per-IP window trips, the app rotates
to a fresh, probe-verified exit IP and the workload continues, unattended. RIFT does not
rebuild that engine. It runs the real Wazi Code 3.0.0 app under Xvfb, lets it own the
engine and the egress, and orchestrates around it.

> **Start here: [HANDOFF.md](HANDOFF.md)** — what the independent audit found in this
> repository and in the builder's `phase-1` branch, what `main` does about it, and the
> evidence. Eight real coding tasks were run at once through the quota engine to find the
> problems that only appear under load; the story and the events are in
> [docs/soak](docs/soak/README.md).

> **Status: phase 0 of 7 complete (tag `phase-0`) — baseline fork and smoke.** The runtime is the
> upstream template, byte for byte. What is **proven**, each recounted from raw evidence:
> a 25-call smoke passes on a fresh GitHub runner IP and in a shared-IP sandbox, and a heal
> completed inside a 150-call GitHub run (the wall hit at call 48, the app rotated, the same
> call answered, 44 more calls followed). What is **not yet proven**: a run that ends PASS
> *and* contains a heal. Upstream's 150/150 hammer ended **148/150, FAIL** here (one of three
> wall hits healed): the template's heal probes once after a bounce and gives up if that
> probe fails (finding F1, seen on GitHub and in the sandbox). The exact tally and the other findings are in
> [docs/baseline.md](docs/baseline.md); the fix is the first phase-1 change. Later phases
> add the bridge daemon, relay server and mobile app; the plan is [BRIEF.md](BRIEF.md).

> **Phase 1 (branch `audit/integration`): the heal is multi-pass and observable.** Two lines of
> work were brought together here: the builder's (events in [docs/events.md](docs/events.md), one
> pattern table, an events verifier, a doctor) and an independent audit's (the heal fixes below).
> **Fixed, each with a harness case:** F1 (the heal continues past a failed probe *and* past a
> wall verdict: wait for the next rotation, bounce again, up to 3 passes), F2 (any non-quota
> failure is retried once), F3 ("healthy" requires the egress gateway to accept a tunnel, not
> just the engine port), F4 (a 600 s rotation wait, skipped at once when the exit already
> changed), F6 (a run stops after 3 *consecutive* failures; a success resets the count). F5 is
> not addressed. **Proven:** the harness in `scripts/test_quota_heal.sh` (52 cases) against a
> fake runtime, here and in this repository's CI on GitHub runners; the builder's 150/150
> hammer receipt (4 heals); and on 2027-01-01 a real quota wall healed live in 70 s, where the
> first WARP exit was itself out of quota and only a second pass recovered.
> **Not proven:** a live quota run on a GitHub runner. The app itself has only run in one Linux
> sandbox; see [docs/soak](docs/soak/README.md) for what eight concurrent tasks did to it.
>
> **Phase 2 (same branch): the phone link exists and was verified live.** A relay, a bridge
> attached to the engine, and a phone simulator under `rift/` — see [rift/README.md](rift/README.md).
> A phone prompt was answered by the real model through relay and bridge; a duplicate send, a
> dropped connection and a relay restart each produced exactly one run. **Not built:** a mobile
> app, device pairing, a hosted relay. The audit behind both phases is
> [docs/audit-2027-01-01.md](docs/audit-2027-01-01.md).

## What is here

| Path | What it is |
|---|---|
| [`BRIEF.md`](BRIEF.md) | The complete, self-contained build brief: architecture, reuse inventory, phases, quality bars. |
| `.github/scripts/` | The quota-engine runtime, verbatim from upstream: install, patch, start/bounce/heal, the attached engine call, the multi-turn runner, the quota smoke. |
| `.github/workflows/wazi-*.yml` | `Wazi Quota Smoke` (the e2e proof) and `Wazi Agent Task` (autonomous multi-turn runs), verbatim from upstream. |
| `.github/workflows/ci.yml` | RIFT's own CI on every push: shell syntax, workflow YAML, patcher tests, verifier tests, the property check, and a planted false PASS the verifier must refuse. |
| `scripts/smoke_evidence.py` | Independent recount of a smoke run from its raw evidence. Never trusts the script's own verdict. |
| `scripts/test_smoke_evidence.py`, `scripts/seed_red.py` | Its tests, and the tool that plants one defect per property to prove the checks can fail. |
| `verify/` | The property ledger, the exhaustive model check, and the kept red runs. |
| [`docs/baseline.md`](docs/baseline.md) | Measured baseline numbers per environment, each traceable to a run or receipt. |
| [`docs/runtime-provenance.md`](docs/runtime-provenance.md) | What was taken from upstream, at which commit, and every change since. |
| `docs/01`–`docs/06` | The template's own architecture, quota model, usage, patch notes, troubleshooting and factory patterns. |
| [`docs/runtime-README.md`](docs/runtime-README.md) | The template's own README, unchanged, describing the runtime as its authors ship it. |
| `.githooks/pre-commit` | A credential guard for commits. Enable it once per clone (see below). |
| `receipts/phase-0/` | Evidence: the decisions log, the 100x run record, and every smoke run's raw files. |

## Run the smoke locally

You need Linux with `git`, `Xvfb`, `curl`, `python3` and about 1 GB of disk, inside a git
checkout of this repository (the install script locates itself with `git rev-parse`).

```bash
git config core.hooksPath .githooks                   # once per clone: enable the credential guard
bash .github/scripts/install_wazi_cli.sh              # download 3.0.0, verify SHA-256, patch, stage
bash .github/scripts/start_wazi_app.sh                # Xvfb + Electron + background service + egress
rm -rf /tmp/wazi-smoke                                # start from an empty evidence folder
WAZI_SMOKE_CALLS=25 bash .github/scripts/wazi_quota_smoke.sh
python3 scripts/smoke_evidence.py /tmp/wazi-smoke     # independent recount; exit 0 = PASS
```

The smoke answers `SMOKE-<n>` 25 times through the app's background service. When a call
hits the free-tier wall, the script waits for the app's rotation, bounces the app so the
engine re-binds, and retries the **same** call. `PASS` means every call eventually
answered. Raw evidence lands in `/tmp/wazi-smoke/` (`summary.txt` and `call_<n>.out`).

On GitHub, dispatch **Wazi Quota Smoke** from the Actions tab; it uploads the same
evidence as an artifact. Recount a downloaded artifact with `--archived` (its mtimes are
download times, not the run's).

**If a run fails here.** On a long-lived machine whose IP and nearby WARP exits are already
burned (a shared sandbox after a few dozen calls), the default run fails, and it fails
badly: the 240 s rotation wait is shorter than the app needs, the heal gives up, and the
bounce that follows can leave the gateway refusing tunnels. After that every later call
fails at 90–180 s each, nothing stops the run, and Ctrl-C is the only way out (findings F4
then F6 in [docs/baseline.md](docs/baseline.md); four of four default sandbox runs ended
FAIL, and one of them reached this cascade). Run the smoke on a fresh IP, or stop the run as soon as two calls in a
row fail. These are the template's behaviour under exit-pool exhaustion, queued as the
first phase-1 changes; they are not a sign that the install is broken.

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
- Free-tier windows are keyed to the egress IP and shared with strangers on the same exit,
  so heal counts vary a lot between a fresh GitHub runner and a busy sandbox; the baseline
  records both.
- The free tier is a window of about an hour per exit (the engine's failure event says
  when it resets: `retryAfterMs`, measured at 61–74 minutes), and the app reaches a small
  pool of exits. Under heavy use every exit can be spent at once. Then no amount of
  bouncing helps: the agent runner pauses the turn until a window resets
  (`run.quota_pause`), and at most `RIFT_MAX_ACTIVE_TURNS` (3) turns use the engine at
  the same time so quota becomes finished turns rather than half-finished ones.
- The evidence verifier checks that each call answered with its own marker and that the
  script's summary adds up. It cannot tell whether the model's answer was clever, only that
  it arrived, and it does not audit the summary's elapsed time.
- Every prompt, including the smoke's, leaves this machine through a Cloudflare WARP exit
  to a third-party free-tier provider. Nothing in RIFT changes where the model traffic goes.
- The install puts about 780 MB under `~/wazi`, plus state under
  `~/.config/ai.wazicode.desktop`, `~/.local/share/opencode` and `~/.local/state/opencode`,
  and a binary at `~/.local/bin/opencode`. To remove it, stop the app
  (`bash .github/scripts/start_wazi_app.sh` has no stop mode; `pkill -f ai.wazicode` and
  `pkill -f "opencode-cli serve"`), then delete those paths.
- The secret guard is a local git hook, not a server-side check; it only runs in clones
  that enable it.

## License

MIT for the files RIFT authored. The runtime is copied from
`ranigain2-web/wazi-code-actions-template`, which ships no license; its use here is
authorized by the RIFT project owner, who is not the upstream author, and the MIT grant
does not extend to those files. See the attribution and the caveat in [`LICENSE`](LICENSE).

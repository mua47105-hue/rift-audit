# Events — `events.jsonl`

Every run of the RIFT lifecycle writes one JSON object per line to
`events.jsonl`, beside the smoke's call files (`/tmp/wazi-smoke/events.jsonl`
by default; `RIFT_EVENTS_FILE` overrides it, and `start_wazi_app.sh` writes to
the same file so a run's events are in one place). The file is uploaded by the
upstream workflow unchanged because it sits in the folder the workflow already
uploads.

The writer is `.github/scripts/rift_events.sh` (`rift_emit`). It prints
nothing, so the scripts' text output is unchanged. Values that look like
numbers are written unquoted; everything else is a string with quotes,
backslashes, tabs and newlines escaped. No event carries a gateway URL, a
password or a token: the active exit is reported as `transport` and `exit_ip`
only.

## Fields every event has

| Field | Type | Meaning |
|---|---|---|
| `ts` | integer | Unix time in milliseconds, read when the event is written |
| `event` | string | One of the names below |

## Events

| `event` | Written by | Fields |
|---|---|---|
| `start.begin` | `start_wazi_app.sh start` | `passes` |
| `app.launch` | every launch | `display` |
| `service.alive` | when the engine's HTTP port answers | `url`, `waited_s` |
| `egress.routing` | when `egress.json` reports routing on | `waited_s`, `transport`, `exit_ip` |
| `gateway.ready` | when the loopback gateway carries traffic | `port`, `waited_s` |
| `gateway.timeout` | when it does not within `WAZI_SERVICE_WAIT_S` | `port`, `waited_s`, `last_code` (a number when the code is numeric) |
| `probe` | every probe, in start and in heal | `phase` (`start` or `heal`), `verdict` (`ok`, `wall`, `other`), `rc`, `seconds`, `pass`, and on a failure `out_bytes` |
| `start.ready` | start passed its probe | `pass`, `seconds`, `rotations`, `transport`, `exit_ip` |
| `start.failed` | start used all its passes | `passes`, `seconds`, `transport`, `exit_ip` |
| `rotation.observed` | `rotations[]` grew | `from`, `to`, `waited_s`, `transport`, `exit_ip` |
| `rotation.timeout` | it did not within `WAZI_ROTATION_WAIT_S` | `waited_s`, `transport`, `exit_ip` |
| `bounce.begin` | before the app is stopped | — |
| `bounce.done` | after service and egress are back | `seconds` |
| `heal.begin` | `heal` mode starts, once the heal lock is held | `rotations`, `transport`, `exit_ip`, `pid` |
| `heal.verified` | a probe answered | `probes`, `seconds`, `rotations`, `transport`, `exit_ip`, `pid`; `coalesced=true` when another process did the bounce |
| `heal.failed` | every pass was used without a probe answering | `probes`, `verdict` (`ok`, `wall`, `other`), `passes`, `seconds`, `rotations`, `transport`, `exit_ip`, `pid` |
| `run.begin` | the smoke or the agent runner starts | `calls`, `model`, `rotations`, `transport`, `exit_ip`; the runner adds `unit=turn` |
| `call` | every call, in the smoke and in the agent runner | `seq`, `attempt`, `verdict` (`ok`, `wall`, `other`), `rc`, `seconds`, `rotations`; the runner adds `unit=turn` |
| `call.retry` | a non-quota failure is retried once | `seq`, `reason`, `settle_s`; `heal_wait_s` (how long the retry waited for a heal in progress), `collateral=true` (the attempt died under another runner's bounce) |
| `turn.fresh_exit` | a wall hit was healed onto an exit this turn had not used: the next attempt does not count against `TASK_HEAL_RETRIES` | `seq`, `attempt`, `exit_ip`, `heal_s`, `budget_s` |
| `call.fresh_exit` | the quota smoke's form of the same: a call that hit the wall again after its heal is healed again because that heal brought a new exit | `seq`, `attempt`, `exit_ip`, `heal_s`, `budget_s` |
| `call.failed` | a call is given up | `seq`, `verdict`, `consecutive_fails`, `attempts` |
| `wall.hit` | a call met the free-tier wall | `seq`, `rotations`, `transport`, `exit_ip` |
| `run.stopped` | the stop rule fired | `reason`, `at_call`, `consecutive_fails` |
| `run.summary` | the smoke's summary was written | `ok`, `healed`, `failed`, `attempted`, `calls`, `rotations_start`, `rotations_end`, `elapsed_s`, `stopped` |
| `doctor.begin` | `rift_doctor.sh` starts | `repair`, `probe` |
| `doctor.check` | each doctor check | `check`, `status` (`ok`, `fail`, `skip`), `detail`, `repair` |
| `doctor.repair` | the doctor re-staged the CLI | `what`, `from` |
| `doctor.rechecked` | checks re-run after a repair | `checks` |
| `doctor.summary` | the doctor is done | `failed`, `checks` |
| `app.stop` | before the app is stopped | — |
| `service.ready` | the engine port answers **and** the gateway has been dealt with | `waited_s`; `source=already_running` when no launch was needed |
| `service.unhealthy` | the service did not become ready within `WAZI_SERVICE_WAIT_S` | `waited_s`, `reason` |
| `gateway.unhealthy` | the engine port answers but the gateway refuses a tunnel | `http_code` (`000` = connection reset), `waited_s` |
| `gateway.skipped` | the gateway probe was switched off, or routing is off | `reason` |
| `bounce.failed` | a bounce did not bring the service back | `seconds`, `reason` (`launch` or `service`) |
| `heal.pass` | one pass of the multi-pass heal begins | `pass`, `passes`, `rotations`, `exit_ip` |
| `heal.bounce_failed` | the pass's bounce failed | `pass` |
| `heal.probe_failed` | the pass's probe did not answer and was not the wall | `pass`, `verdict` |
| `heal.lock_taken` | this healer holds the heal lock | `waited_s` (0 when nobody else was healing) |
| `heal.lock_timeout` | another heal ran longer than `WAZI_HEAL_LOCK_WAIT_S`; this one gave up without bouncing | `waited_s` |
| `heal.coalesced` | a heal started by another process finished after this one was asked for: probe only, no second bounce | `waited_ms` |
| `heal.coalesced_probe_failed` | that probe did not pass; the healer continues with its own passes | `verdict` |
| `heal.not_repeated` | a heal started by another process failed on the wall while this one waited for the lock, and the exit is still the one that heal's last probe burned: the same exits would give the same result, so this healer fails too without bouncing | `waited_ms`, `verdict` (the failed heal's) |
| `heal.coalesced_declined` | that other heal ended on the exit this caller burned, so its one-call probe is not believed; this healer waits for a new rotation instead | `exit_ip`, `burned_ip` |
| `rotation.wait.begin` | the heal starts waiting for a new rotation | `baseline_count`, `wait_s`, and when known `baseline_last`, `burned_ip`, `exit_ip` |
| `rotation.already_done` | the exit already differs from the burned one: no wait | `baseline_count`, `burned_ip`, `exit_ip` |
| `rotation.detected` | the app's own watchdog rotated while a call or turn was running | `source`, `seq`, `attempt`, `count_before`, `count_after`, `exit_ip`, `transport` |
| `rotation.stalled` | the wait for a rotation ended early because the app's own exit search finished without a healthy exit; the pass bounces instead (a restart runs the search again) | `waited_s`, `reason` (`app_search_unhealthy`), `exit_ip` |
| `run.quota_pause` | no exit has free quota left and the provider said when the window resets: the run waits for that | `unit`, `seq`, `attempt`, `retry_after_ms`, `pause_s` |
| `run.quota_resume` | the pause is over (and the app's own exit search has had time to find an exit with quota: `search_wait_s`) ; the call or turn is retried | `unit`, `seq`, `paused_s`, `search_wait_s` (optional) |
| `turn.slot_taken` | the turn took one of the machine's turn slots before its request went out (`RIFT_MAX_ACTIVE_TURNS`) | `slot`, `waited_s` |

## Reading a heal back

A heal starts at `heal.begin` and ends at `heal.verified` or `heal.failed`;
`seconds` on the ending event is the heal's wall time. Between them, the
`probe` events with `phase=heal` show each try: a first probe with
`verdict=other` and `out_bytes=0` followed by one with `verdict=ok` is the
phase-0 finding F1, healed by the retry.

## When there is no quota at all

The free tier is a window of about an hour per exit. The engine's error
event for the wall carries `retryAfterMs` (measured live on 2027-01-01:
61 to 74 minutes). The app can reach a small pool of exits; with eight
workers on one engine, every candidate was spent within the hour and
rotation could not help until a window reset.

The runtime reads the app's own log (`WAZI_APP_LOG`) for this: after a
search that ends `rotation finished { healthy: false }` no rotation is
coming, so the heal's wait stops at once (`rotation.stalled`) and the
pass bounces, since a restart runs the search again. A heal that then
still finds only burned exits fails after its passes instead of waiting
ten minutes per pass.

The agent runner then pauses the turn until the window resets
(`run.quota_pause`, at most `TASK_QUOTA_PAUSES_PER_TURN` times, each
pause capped by `WAZI_QUOTA_PAUSE_MAX_S`, 5400 s), and retries the turn for free
afterwards. Without a `retryAfterMs` there is no pause and the turn
fails as before.

## Validation

`scripts/events_evidence.py <events.jsonl>` checks that every line is a JSON
object with an integer `ts` and a known `event`, that the fields of each event
match this table, that no event carries a credential-like value, and that each
heal's ending event agrees with the probes between its bounds. It exits 0 when
the file is complete and 1 otherwise, and prints the heal durations it found.

## Heal in detail

A heal is up to `WAZI_HEAL_PASSES` (3) passes. Each pass waits for a new
rotation (skipped at once when the exit already differs from the burned one,
`rotation.already_done`), bounces the app (`bounce.begin`, `app.stop`,
`app.launch`, `service.alive`, `gateway.ready` or `gateway.unhealthy` until
the gateway accepts a tunnel, `service.ready`, `bounce.done`) and probes once
(`probe` with `phase=heal`). A probe that answers ends the heal
(`heal.verified`). A probe that reports the wall (`verdict=wall`) means the
new exit is burned too: the next pass waits for the next rotation. A probe
that fails for any other reason goes to the next pass after a short settle.

Which rotation counts as "new" for the next pass: the rotation state as the
failed probe went out. The exit the probe used is the burned one, and a
rotation is new only when it came after the probe was sent. (The pass's own
starting state is too old: a rotation that landed during the pass has already
been tried by the probe that failed.)

`heal.verified.probes` counts the probes; on the first WARP exit being burned
too, a real heal on 2027-01-01 needed 2 probes and 2 bounces (70 s).

## Several runners on one machine

Every runner shares the one engine, so a bounce affects all of them. A heal
therefore holds a cross-process lock (`RIFT_HEAL_LOCK`, default
`/tmp/rift-heal.lock`) from before `heal.begin` until the script exits. A
second healer that asks while the lock is taken waits for it
(`heal.lock_taken.waited_s` says how long) and then checks whether a
`heal.verified` was written after it asked. If so it probes instead of
bouncing again (`heal.coalesced`, then `heal.verified` with
`coalesced=true`); the shared engine is bounced once per wall, not once per
runner. A healer that waits longer than `WAZI_HEAL_LOCK_WAIT_S` (by default a whole heal at its slowest, about 3420 s with the standard knobs) gives
up with `heal.lock_timeout` and bounces nothing.

A probe is one call. A turn is many. So a heal that ended on the same exit
the caller burned is not trusted on that caller's behalf: the healer records
`heal.coalesced_declined` and waits for a new rotation itself instead of
adding its probe to the evidence.

A bounce also kills every turn in flight, and the engine refuses tunnels for
20–55 s afterwards. The agent runner therefore:

- waits, before it retries a non-quota failure, for a heal in progress to
  finish (`call.retry.heal_wait_s`; at most `WAZI_RETRY_HEAL_WAIT_S`, 300 s);
- retries again, without bouncing, an attempt that died under another
  runner's bounce (`call.retry` with `collateral=true`);
- does not let a turn run out of attempts while each wall hit is healed onto
  an exit the turn has not used yet (`turn.fresh_exit`). This lasts while the
  turn has spent less than `TASK_HEAL_TIME_BUDGET_S` (900 s) on heals; a heal
  that lands on the same exit does not extend anything.

When several runners write to one events file, their events interleave;
the events of two heals never do, because of the lock (`heal.lock_timeout`
is the exception: a healer that gave up waiting writes it while the lock
holder is still healing). `pid` on the heal events says
which process each heal was.

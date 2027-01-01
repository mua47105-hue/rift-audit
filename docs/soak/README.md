# Running the quota runtime for real

`scripts/soak_concurrent.sh <workers> <turns> <outdir>` starts that many
`run_agent_task.sh` runners at once, two seconds apart. Each has its own
small, real coding task (a CSV cleaner, a unit converter, a Roman numeral
parser...) with tools, in its own directory; each turn is one agent run.
All write to one events file, which `scripts/soak_report.py` reads back as
one timeline. The owner's scenario: "five to ten sub-agents at the same
time, so the quota is exhausted fast".

All four runs below used the real Wazi app and the real free model
(`opencode/deepseek-v4.1-flash-free#high`) in one Linux sandbox on
2027-01-01. Every run's events are in its directory. The strict verifier
(`scripts/events_evidence.py`) accepts run 1; it rejects run 2 for the
two defects that run exposed (a coalesced heal's probe not counted in
`heal.verified.probes`; a heal still open when the run was stopped) and
run 3 because the run was stopped in the middle of a heal. It rejects run 4
for one accounting error by the 15:00 code (below). The fixes are in the code; the
recorded events are left as recorded.

| Run | Code | Workers × turns | Result | What it showed |
|---|---|---|---|---|
| [1](run1-first-contact/) | before the load fixes | 8 × 3 | **8/8 passed**, 24 turns, 623 s | No wall at all: the exits had quota. Nothing to learn about healing. |
| [2](run2-before-load-fixes/) | before the load fixes | 8 × 6 | stopped after 39 min; **0/8 finished**; 5–6 turns done per worker; **3 turns lost** | The load fixes below, one after another. |
| [3](run3-pool-empty/) | healer fixes only | 8 × 6 | stopped after 13 min | The free tier is an hourly window; every exit was spent. |
| [4](run4-after/) | the fixes of 15:00 | 8 × 6 | **46 of 48 answered, none lost** (4 h 09 min) | The load fixes hold; a dead tunnel after a bounce, and a lock wait shorter than a heal. |

## Run 2: what eight workers did to the runtime

33 wall hits, 36 heals, 9 bounces, 478 events over 39 minutes.

- **The lock worked.** Seven workers hit the wall within 15 s (the
  eighth's turn died under the first bounce). One healed; the others
  waited (the longest 317 s) and then each only probed: `heal.coalesced`
  33 times, zero pairs of heals overlapping in time.
- **The multi-pass heal earned its keep.** The first heal took three
  passes and 171 s: the first new exit was burned too, and so was the
  second.
- **Three turns were lost while every heal succeeded.** Each wall hit used
  one of four attempts. At 323.6 s a heal verified; in the same tenth of a
  second the turn that had asked for it was marked `call.failed`. Two of
  the heals in between were coalesced probes on the exit that turn had
  just burned (`heal.verified coalesced=true` on `104.28.247.70`, three
  times in a row).
- **The second pass bounced back onto a burned exit** (heal 1): the wait
  after a failed probe compared against the exit the pass had started on.
- **Every bounce killed the turns in flight.** A worker lost 137 s of a
  turn at 609 s. Its retry went out 5 s later, into the 55 s in which the
  gateway refused tunnels, and died too.

Each of these became a harness case that failed first
(`scripts/test_quota_heal.sh`), then a fix.

## Run 3: the hour

The engine's failure event for the wall carries `retryAfterMs`. In run 2
it said 3,664,000 to 4,441,000 ms — **61 to 74 minutes**
([the numbers](run2-before-load-fixes/retryAfterMs.txt)). The free tier
is a window of about an hour per exit, and the app can reach a small pool
of exits (in its own log: `104.28.215.68`, `.69`, `104.28.247.68`, `.69`,
`.70`, two WireGuard IPv6 exits, and the sandbox's direct address). With
eight workers on them, every exit was spent within the hour.

The app writes its own exit searches to its log. Each candidate gets a
verdict (`rotate` = burned, `ok` = healthy); a search ends with
`rotation finished { healthy: true | false }`. During run 3 a search
ended `healthy: false` (read in the app's log at 14:39; that log file was
overwritten by the next restart before it was saved, so it is not in
this directory), and no rotation came for the next eleven minutes,
although seven wall-hitting probes were sent through the engine. The
detector that reads this log is exercised live in run 4: its events
record two `rotation.stalled` events with
`reason=app_search_unhealthy`.

The runtime then did the wrong things, twice: the heal waited the full
600 s for a rotation that was not coming, and after its bounce every
candidate was burned again. The right response to "no exit has quota" is
to wait for a window to reset, not to bounce.

## What changed after runs 2 and 3

| Behaviour | Before | After |
|---|---|---|
| A turn hits the wall again and again, each heal onto a new exit | the fourth wall failed the turn | the attempt does not count while the turn has spent under `TASK_HEAL_TIME_BUDGET_S` (900 s) on heals |
| Another runner's heal ended on the exit this runner burned | its one-call probe was believed | declined; the healer waits for a rotation of its own |
| The wait after a failed probe | compared with the pass's first exit | compared with the state as the probe went out |
| A non-quota failure during someone else's bounce | retried after 5 s into the bounce, then bounced again | waits for the heal to finish, then retries; retried once per turn instead of bouncing |
| The app's own search has ended `healthy: false` | 600 s wait per pass | the wait stops at once and the pass bounces (a restart is a new search) |
| No exit has quota and the provider says when the window resets | bounce, fail, count the attempt | the turn pauses until the reset (`run.quota_pause`) and continues |
| Eight turns resume onto a fresh window together | eight half-finished turns | at most `RIFT_MAX_ACTIVE_TURNS` (3) turns use the engine at once |
| A heal fails while others wait for the lock | each waiter ran its own three bounces | the waiters fail at once (`heal.not_repeated`) |

## Run 4: the same eight workers, with the fixes of 15:00

Eight workers, six turns each, `RIFT_MAX_ACTIVE_TURNS=3`, started at 15:00.
The runners were the scripts as they stood at 15:00 (the fairness sleep, the
strict pause rule and everything in the fourth review came later, and a soak
now runs a snapshot of the committed scripts, see below).

| | Run 2 (before the load fixes) | Run 4 (after) |
|---|---|---|
| Turns answered | 44 of 48 when stopped (39 min) | **46 of 48**, none marked failed (4 h 09 min) |
| Turns lost (marked failed) | 3 | 0 |
| Wall hits | 33 | 6 |
| Bounces of the shared engine | 9 | 13 (3 of the first cycle, then 10 while the tunnel was dead) |
| Heals | 36 (33 of them probe-only) | 5, none overlapping |
| Pauses for a window reset | not a thing the runtime could do | 5; four resumed on time, the fifth belonged to the worker killed at 18:20 |
| Workers that finished | 0 of 8 | 6 with a pass verdict, 1 more with all six turns answered |

The evidence is in [run4-after/](run4-after/): the events, the report
`soak_report.py` prints for them, six workers' summaries, and how each
worker's runner ended. The strict verifier rejects the events for one
reason: worker 6's `run.summary`, written by the code of 15:00, counts its
healed turn twice. The committed code counts it once, and a case checks it.

What the timeline shows, in order:

- **The slots worked.** A turn's call holds one of three slot locks while
  it runs, so at most three calls were in flight. (The events cannot show
  this directly, because a call's event is written after its release.) The
  first 37 calls produced no wall at all. They also showed a fault:
  the same three workers won every free slot (the longest wait for a first
  slot was 1526 s), because a runner that releases a slot asks for the next
  one milliseconds later. A runner now waits one poll interval before asking
  again.
- **The wall came at 1832 s.** The heal's rotation wait stopped after 227 s
  with `rotation.stalled`: the app's own search had ended without a healthy
  exit, and the wait did not sit out its ten minutes. The pass bounced.
- **That bounce killed a turn after 660 s of work.** The runner's retry
  waited for the heal to finish (`call.retry heal_wait_s=300`, the cap),
  then met the wall like everyone else.
- **The heal failed honestly** after three passes and 760 s: its first
  probe got no answer at all, the next two said the wall. The worker that
  had asked for it paused for the window
  (`run.quota_pause`, the provider said 61–72 minutes).
- **The two workers waiting on the lock did not repeat those three
  bounces** (`heal.not_repeated`); they paused too.
- **All three resumed on time**, about 70 minutes later, and the next six
  turns went through on the reset window. A fourth pause in the second
  cycle also ended when it said it would.

Then the run showed two things the code did not handle:

- **After the second bounce the gateway check said 200 and the engine could
  reach nothing.** The check asks a CDN; the engine asks `opencode.ai`'s
  hosts. For eight minutes the proxy refused every tunnel the engine asked
  for (`ERR_PROXY_TUNNEL`, 502;
  [the engine's log](run4-after/engine-log-refused-tunnels.txt)). The
  probes hung for 90–120 s each and printed nothing, so the heal failed
  with the verdict `other` after 1102 s. The gateway check now asks the
  engine's own host as well.
- **A healer waiting for the lock gave up after 900 s** while the other heal
  was still legitimately running (1102 s), and retried into the middle of
  its bounces. The default wait is now a whole heal.

The 15:00 code paused after any failed heal, which was right here by luck:
the app's own search had found nothing (each of its searches, about six
minutes apart, ended with `egress health rotation fell back to usage reset`
and not one `rotation finished` line,
[the log as the last bounce left it](run4-after/app-log-tail.txt); the stall
detector did not read that line then). When the window reset at about
18:20 the app still had no exit it considered healthy, and the last
worker's call died on the dead tunnel (`ERR_PROXY_TUNNEL`, 128 s). Its
runner, the 15:00 code, retried and bounced for 45 minutes; at 19:07 the
tunnel answered again and the turn went through on its third attempt, and
the sixth turn followed. The committed code pauses in this state on
evidence (the app's search found nothing and the engine's host is
unreachable), and gives the app's next search time after a pause before it
sends a call. Neither has been shown live.

Two workers' runners were damaged by the author, not by the runtime:
worker 8 answered all six turns and then exited before its summary (its
runner script was edited in place while it ran), and worker 4 was killed at
18:20 by a harness case that looked a runner up by its command line
([how each runner ended](run4-after/worker-endings.txt)). Both causes are
fixed: soaks run a snapshot, and the case kills only the runner it started.

## Independent reviews

**Blind comparison (before the load fixes).** A separate agent was given the
builder's `phase-1` and the integrated branch unlabelled and asked which it
would rather maintain. It preferred the integrated branch on the heal, the
readiness rule, the rotation wait and the stop rule, and the builder's on the
event stream — which is why the event stream was rebuilt on the builder's
schema.

**Harsh review (after the load fixes).** A second agent reviewed the load
fixes with the code and the evidence but none of the author's reasoning, and
reproduced nine defects on a private copy. The worst: the soak evidence had
never been committed (a local ignore pattern also matched `docs/soak/`), a
killed runner kept its turn slot until its orphaned engine call ended, the
pause for a window reset could be taken when quota existed and could end
before the reset, "a fresh exit" was satisfied by an app alternating between
two burned exits, a heal that failed for an unrelated reason made every
waiter give up, and the scripts wrote events their own verifier rejects. All
are fixed, each with a harness case that failed first.

**Third and fourth reviews (after the second).** Two more agents reviewed
the later fixes the same way. The third found that a pause could be
triggered by another run's old `heal.failed` in the shared events file and
that a tool's output containing a word like "moderation" could turn a real
wall into a final content-filter refusal; both are fixed with cases. The
fourth found that a new harness case killed whatever runner had the lowest
process number on the machine (it killed run 4's worker 4), that the
"not repeated" rule was defeated whenever the failed heal had rotated the
exit, that any answer other than 2xx or 3xx from the engine's host was read
as a refused tunnel, and that a transport error after the same tool output
was still read as a final refusal; all are fixed with cases.

**GitHub's runners.** The repository's CI runs every suite on GitHub's own
runners. Three runs failed there for reasons that never appeared in the
sandbox: two runners did not ask for a heal at the same moment on a two-core
machine (three heals, two bounces), a probe took −0.7 s when the host clock
stepped back, and a heal's recorded seconds disagreed with its own event
timestamps by 0.8 s on a slow machine. Each is fixed.

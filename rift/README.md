# rift: the phone link (relay, bridge, phone simulator)

This is the FocusCode-style remote: a phone talks to a relay over one
WebSocket; the relay routes to a bridge attached to the Wazi app's engine;
the bridge exposes the engine through the action set the FocusCode client
speaks. It was added after the Phase 0 audit found that none of it existed.

| File | Role |
|---|---|
| `rift/protocol.py` | Wire format and limits: envelope, actions, error codes, close codes, golden fixtures |
| `rift/relay.py` | `python3 -m rift.relay` — the durable fixed point; per-device tokens, owner-scoped routing |
| `rift/bridge.py` | `python3 -m rift.bridge` — role `desktop`; maps the action set onto the engine |
| `rift/sim_phone.py` | `python3 -m rift.sim_phone` — role `mobile`; the end-to-end driver and its checks |
| `rift/tests/` | 60 tests: protocol, relay over real sockets, bridge logic against a fake engine, the quota-heal hookup |
| `rift/e2e/relay_e2e.sh` | relay + bridge + phone against the real engine |

## Verified

Unit suite: `python3 -m unittest discover -s rift/tests -t .` — 60/60 on
Python 3.12 (`pip install "aiohttp>=3.9,<4" "websockets>=14,<17"`).

Live, on 2027-01-01 in a Linux sandbox against the engine the Wazi 3.0.0 app
ships (opencode v3.0.0, model `opencode/big-pickle`), with the phone, relay
and bridge as separate processes on loopback:

| Scenario | Result |
|---|---|
| prompt → real model answer through relay + bridge | marker echoed, 2.0 s send-to-done |
| same idempotency key sent twice | second answer `duplicate: true`, one user + one assistant message |
| connection dropped right after sending, reconnect, resend | recognised as duplicate, one run |
| relay killed and restarted mid-conversation | both peers reconnected with backoff, message delivered, one run |
| the free-tier wall hit for real, then healed | see "Quota" below |

Run it (needs the app running: `.github/scripts/install_wazi_cli.sh` then
`start_wazi_app.sh`):

```bash
bash rift/e2e/relay_e2e.sh --duplicate
RIFT_RELAY_BOUNCE=1 bash rift/e2e/relay_e2e.sh
```

Each run makes one real model call. Exit 0 means the reply echoed the run's
marker and exactly one engine run happened.

## Engine facts this was built on

Observed on the v3.0.0 engine (`GET /openapi.json` and a live capture), not
assumed from older opencode versions:

- Auth is `Authorization: Basic base64("opencode:" + password)` with the
  password from `~/.local/state/opencode/service.json`.
- Every JSON response is wrapped as `{"data": ...}`, sometimes with
  `location` or a pagination `cursor` beside it.
- The directory is not a header. Sessions carry `location.directory`;
  `GET /api/session?directory=` filters; `location[directory]=` is the query
  parameter where one is accepted.
- A prompt has `delivery: "queue" | "steer"`. The bridge queues unless the
  phone asks to steer.
- Revert is two steps: `POST .../revert/stage {messageID}` then `.../commit`.
- A permission reply is `{"decision": "once" | "always" | "reject"}`.
- The event stream is SSE at `/api/event`, envelope `{id, type, data}` with
  `: heartbeat` comment lines. A run ends with
  `session.execution.succeeded | failed | interrupted`.
- Messages are flat objects, listed newest-first, including bookkeeping
  records (`type: "idle"`).

## Guarantees

- **Resume exactly once.** `chat.send` carries an idempotency key. The bridge
  claims the key before asking the engine to run and persists the result; a
  retry after a reconnect gets the recorded answer back, never a second run.
- **Approvals are real.** `permission.asked` becomes `edit.requested` on the
  phone; the engine is answered only by `edit.apply`.
- **Scoped.** Only sessions under the bridge's directory are addressable;
  `workspace.read` is jailed to the configured roots and capped at 256 KiB;
  events for other directories are dropped.
- **Survives restarts.** Bridge and phone reconnect with the observed backoff
  (`min(30 s, 1.5 s * 2^n)`); the bridge waits for an engine that is bouncing
  instead of exiting. Retryable errors (`target_offline`, `rate_limited`,
  `timeout`, `internal`) are meant to be retried with the same request.
- **Secrets stay put.** Tokens are per-device and read from
  `RIFT_TOKENS`/`RIFT_TOKENS_FILE` (relay) and `RIFT_BRIDGE_TOKEN` (bridge);
  logs carry device ids and counts only; `quota.get` reports the egress
  state without the loopback proxy URL, which carries a password.

## Quota: what a wall looks like and what the bridge does

During the live runs the sandbox's exit IP really did run out of free quota.
The engine reported it as `session.execution.failed` with
`error.type = "provider.free-limit"`, HTTP 429, and a `retryAfterMs` of about
70 minutes. The phone link did the right thing by itself: it reported the
failed run to the phone and did **not** retry (a failed run is not a failed
delivery, so nothing was sent twice).

What happened next was observed, not assumed:

- The app's own watchdog noticed the wall and rotated from `direct` to WARP
  (MASQUE) within about 30 s. **That alone was not enough**: the engine
  process was still bound to the old exit and kept hitting the wall.
- The quota runtime's heal (`start_wazi_app.sh heal`) then bounced the engine.
  After each bounce the egress gateway refused tunnels for 20–25 s before it
  answered. The first WARP exit was itself out of quota; a second rotation and
  bounce produced a working exit. The heal took 70 s in total.
- Only then did the same phone message get a real answer.

So the bridge closes the loop itself when `RIFT_HEAL_CMD` is set (the e2e
runner sets it to the repo's heal script):

1. On a free-limit failure it releases the message's idempotency key, so the
   message may run again, and tells the phone with `quota.state` events.
2. It runs the heal **once at a time and at most three times per hour**, so a
   wall that no rotation clears cannot loop. It hands the heal the exit IP
   that was in use when the message was sent, so a rotation the watchdog
   already performed is recognised and not waited for again.
3. If the heal verified, the same message is run again. If it failed, the
   phone is told `halted` and nothing repeats.

This orchestration is covered by 8 unit tests against a fake engine and a
fake heal command. The heal script it calls was verified live as described
above; the two together were not exercised against a real wall, because
reaching the wall on demand would mean deliberately exhausting a quota.

## Not done

- No mobile app. The simulator is the only client.
- No device-code pairing or OAuth: tokens are static per device.
- The relay is one process with no persistence or TLS; it is built for a
  runner, not for public exposure.
- `session.snapshot`, `session.restore`, `terminal.attach` and
  `devices.revoke` are defined in the protocol and answered with
  `unsupported`.
- Dictation (the client's audio stream) is not implemented.

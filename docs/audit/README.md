# Evidence for RIFT-audit-2027-01-01.md

| File | What it is |
|---|---|
| `heal-live-events.jsonl` | JSON events of the real heal (§5.3): the rotation skip, two bounces, the gateway refusing tunnels after each, the wall on the first WARP exit, the passing probe on the second |
| `heal-live.log` | Console output of that heal |
| `bounce-live.log` | Console output of the real bounce with the new readiness check (§5) |
| `quota-heal-harness.log` | My independent re-run of the 21-case heal harness: 21 passed, 0 failed, 204 checks |
| `phone-link-e2e-last-run.json` | Summary of the last phone-link run: marker echoed, exactly one run |
| `engine-event-shapes.json` | Event types seen on the engine's stream during one prompt |

No file contains a credential. Device tokens were random per run and deleted; the
loopback proxy URL (which carries a password) is never written to events.

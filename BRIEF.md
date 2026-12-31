# RIFT — COMPLETE BUILD BRIEF (FULL HANDOFF, SELF-CONTAINED)

You are taking over a fully-planned project. Everything below is the complete context of months of analysis. **Read this entire document before doing anything.** Do not ask the owner questions that this document answers. Building starts after you finish reading and set up your skills.

---

## 0. YOUR MISSION

Build **RIFT** — an AI coding agent platform whose defining property is: **the Wazi Code desktop app itself runs headless inside GitHub Runners / Linux sandboxes as a self-healing, quota-proof engine, and your phone is the remote control for agents running in CI.**

The product's heart is the **quota engine**: Wazi Code's bundled WARP/MASQUE egress rotation that automatically detects free-tier exhaustion and rotates to a fresh verified exit IP, healing in ~50 seconds, unattended. **You must NOT rebuild this.** It is battle-tested (150/150 calls, 6 rotations, 5 IPs) and was re-validated live on 2026-12-31. You embed it and orchestrate around it.

**Prime directives from the owner (non-negotiable):**
1. **Build NOTHING from scratch that can be taken from the source repos.** The reuse inventory in §3 is the spine of the plan.
2. **The quota/WARP/heal machinery is the product's core.** It gets first-class treatment, observability, and the hardest testing.
3. **Every phase must ship with end-to-end tests that actually run.** A phase that can't pass its e2e gate does not hand off. "Building something that is not working is trash."
4. **Every phase runs the full 100x pipeline** (build → test → run → blind critic loop) — see §5 and §7.

---

## 1. FIRST ACTIONS — SKILL SETUP (before any code)

You have your own GitHub access. Do this first:

```bash
# Clone the three skill repos
git clone https://github.com/DeadInternetStudios/100x-engineer-skill.git
git clone https://github.com/robonuggets/gauntlet-loop.git
git clone https://github.com/morluto/rea.git

# Install the 100x skill suite + CLI (needs Node 22+ and git)
cd 100x-engineer-skill
node bin/100x.mjs version          # must print 0.2.1+
node bin/100x.mjs install          # links skills to ~/.agents/skills + puts 100x on PATH
100x doctor                        # should be mostly green
```

Also clone the two product source repos (public):

```bash
git clone https://github.com/ranigain2-web/wazi-code-actions-template.git   # THE RUNTIME — battle-tested
git clone https://github.com/DiyonGamage/Wazi-Code.git                      # quota machinery source (v4 reference)
```

**The skills and how you will use them:**
- **100x** (`/100x`, `/100x-setup`): staged builds with receipts. Every phase initializes `.100x/project.md` in the working repo, names its Riskiest-unknown and Must-not-break, runs stages (core → build → polish → must-not-break → finish), logs `decisions.tsv`, pushes receipts to `run.json`, and ends with `100x finish --check`. A check that has never failed proves nothing — **seed a defect, watch the check go red, keep the red file, then fix.**
- **gauntlet-loop** (`/gauntlet-loop`): quality bars. Every component's bar must be **named, fetchable, comparable** (a real reference you can screenshot/run, plus a measurable number). Builder + separate fresh-context **harsh critic**, labels stripped, blind A/B, "which is better, A or B" — never scores out of 10. Loop until ours wins. No fixed round counts.
- **rea** (`reverse-engineer-anything`): evidence discipline. Every claim labeled **[O] observed / [D] derived / [I] inference / [U] unknown**, with citations. Use it if you need to re-verify anything against the FocusCode APK or Wazi binaries (owner can provide the APK; REA Android provider needs the jadx-headless-mcp 0.8.0 JAR, SHA-256 `4b9a01c23845c123c217840182d2b5f2c26a7ca20dec3d08810b310fc80a2372`, plus Java 17+).

**Then: create a NEW GitHub repo** (suggest name `rift`), private, initialized with this brief as `BRIEF.md`. Work on `main`, one branch per phase (`phase-0`, `phase-1`, …), merged only when the phase's e2e gate passes. Every push runs CI.

---

## 2. COMPLETE BACKGROUND — EVERYTHING THAT WAS LEARNED

Three sources were analyzed exhaustively. Here is everything you need to know.

### 2.1 FocusCode.apk (reverse-engineered; the mobile-remote architecture)

A Tauri 2.0 Android app (package `dev.focuscode.mobile`, v0.1.1) that is a **phone remote for an AI coding agent running on a PC**. Critical finding: its desktop peer is the **same product family as Wazi Code** (the Wazi 3.0.0 Electron release was built from a source tree named `focuscode-main` — proven by embedded build paths in its bundled CLI).

**The relay protocol (observed, this is your protocol spec):**
- Connect: `wss://<host>/api/agent/relay?role=mobile&device_id=<uuid>&device_name=<name>&token=<jwt>`
- Envelope (JSON text frames):
  - RPC request: `{"type":"rpc","req_id":crypto.randomUUID(),"target_device_id":<id>,"action":<string>,"payload":<object>}`
  - RPC result: `{req_id, ok:true, data}` or `{req_id, ok:false, error:{code, retryable}}` (retryable is our addition)
  - Presence event: `{type:"presence", desktops:[{device_id, online, root, …}]}`
  - Delta event: `{type:"event", from_device_id, event:"chat.delta", payload:{chat_id, messages, busy}}`
  - ping/pong keepalive
- **Actions:** `state.get` → `{chats[], roots[], root, models[], active_chat_id, active_chat}`; `chat.new/select/send/stop/rewind {chat_id, message_index}`; `workspace.files {root}`; `workspace.read {root, file}`; `edit.apply {chat_id, message_id, edit_index, approve}` (approve/reject file edits from the phone)
- **Transport rules:** ping/pong every 30 s, ≥2 unanswered → reconnect; backoff `min(30 s, 1500 ms × 2^failures)`; 60 msg/s rolling window; 2 MB frame cap; 30 s RPC timeout; close codes `4001`=token_invalid, `4003`=access_expired/banned
- **Prompt queue:** per-(device, chat) FIFO, exactly-one-in-flight, failure requeues with the error surfaced, background dispatch when a chat goes idle; epoch counters discard stale async results; 12 s fallback resync after `chat.send`
- **Auth:** Discord OAuth → deep link `focuscode://auth/callback?token=…` (token regex `^fc_agt_\S+$`); device-code fallback (`POST /auth/device/start {hwid:"fc-"+uuid}` → `device_code` → poll `/auth/device/poll`); error taxonomy: 401/token_invalid → re-auth; 403/account_banned/access_expired → lock screen with reason + community link; 410 → code expired; ≥500 → unavailable; TypeError → offline
- **Token storage (Android):** AES-256-GCM via Android Keystore (alias `dev.focuscode.mobile.session`), `base64(iv‖ciphertext)` in `SharedPreferences("session")["token"]` — hardware-backed vault, commands `store`/`restore`
- **Voice dictation:** `wss://<host>/api/agent/v1/audio/stream?lang=<auto|en|ru|de|es>` with Bearer auth, streaming mic audio, interim events over a channel, final `{text, language, duration_sec}`
- Model catalog normalization: `{id, label, unlimited: !!(unlimited || is_local)}`
- UI stack: React 18 + Vite (lazy-loaded App chunk), remark markdown, highlight.js; screens: Auth → Devices → Chat list → Chat → Edit approvals (diff) → Files → Model picker → Settings

### 2.2 Wazi Code v4.0.0 (Rust source; the quota machinery mechanics)

The Rust-lineage desktop app (repo `main` is 0.9-era; **the shipping version is v4.0.0** — release asset `Wazi-Code-Rust-source.zip`, SHA-256 `6d9da1171c765f30e88361803b8b1421ac3eee98e8710da010d0aff4fd51b982`). It drives an **opencode engine sidecar** (official CLI, pinned, SHA-512-verified, adopt-or-spawn via `service.json`, isolated XDG profile). The quota subsystem (~15,770 LOC) works like this:

**Limit detection** (`free_limit.rs`): SSE step-failure `error.type == "provider.free-limit"` → hold with `reset_at = retryAfterMs` clamped to 45 days, else next 00:00 UTC; while active and no paid provider connected, a panel **replaces the composer** (countdown + actions).

**The oracle — strict probe** (`usage_probe.rs`): runs the bundled engine CLI itself: `run --standalone --model opencode/deepseek-v4.1-flash-free "Reply with exactly WC_<12-hex-random> and nothing else."` on a **throwaway XDG profile** (temp dir, `OPENCODE_CONFIG*`/`OPENCODE_DB`/`OPENCODE_API_KEY` scrubbed) so no saved state can influence the answer. Random per-call token means the echoed prompt can never satisfy the reply check (exact-line match after ANSI-strip). Up to 3 runs, **2 matching decisive replies** decide. **Taxonomy:** `Works` / `QuotaLimited` (FreeUsageLimitError, "free usage limit", 429-with-context — bare 429 is NOT enough) / `IpBlocked` (error 1020, ip-reputation, word-bounded `ip`+`blocked|banned|abuse` — plain 403 stays Unverified) / `NonIpRefusal` (FreeTierError, region, client-version, fingerprint — checked BEFORE IpBlocked) / `Unverified`. **v4 hardening:** a "Works" slower than 12 s is downgraded to Unverified (throttled exit); content-filter markers short-circuit to Unverified; probe routes through the candidate's loopback gateway with `NO_PROXY=127.0.0.1,localhost,::1`. `wants_rotation()` = QuotaLimited|IpBlocked only.

**Rotation decision** (`rotate.rs`): `current_action(verdict, route_alive)`: Works→AlreadyWorks; QuotaLimited|IpBlocked→Rotate; NonIpRefusal→**Stop** (never burn exits); Unverified+route-alive→Stop (our tooling is wrong); Unverified+route-dead→Rotate. Per candidate: short-lived **test gateway** (the main gateway never points at an unverified exit) → **stickiness check** (two `cloudflare.com/cdn-cgi/trace` probes must land in the same bucket, else the candidate is a per-request rotator → cool it, never promote) → ledger checks → strict probe → only `Works` promotes.

**The stable gateway** (`wazi-egress/gateway.rs` + `gateway_registry.rs`): the engine's `HTTP_PROXY` points at one loopback address for the process lifetime; every rotation is an upstream swap behind that address. `swap_gateway_upstream` **always bumps a generation counter, even when the URL is unchanged** (WARP re-registration and Tor NEWNYM keep the same local address) — connections are tagged with the generation at accept; a reaper closes old-generation connections idle ≥100 ms; `drain_gateway_after_rotation(2500 ms)` waits for busy ones. Credentials in memory only; error replies scrubbed of proxy URLs/passwords.

**The ledger** (`ledger.rs`, 387 LOC — YOU WILL LIFT THIS): buckets keyed by egress IP (IPv4 /32, IPv6 /64); quota-exhausted bucket rests until **next UTC midnight + 15 min grace**; IP-blocked bucket quarantined **24 h**; candidate (proxy URL) transport failures cool **1→2→4→8→10 min** doubling; candidate keys are FNV-1a-64 hashes (never raw credentials); caps 512 buckets / 256 candidates; atomic tmp+rename save; prune keeps active or works<7d.

**Global pacing** (`rotation_guard.rs`): Cloudflare rate-limits `warp-cli registration new`; on refusal ALL rotation paths pause for **45 minutes** (persisted `rotation-cooldown.json`, file+memory max-merge).

**Auto-rotation state machine** (`auto.rs`, v4): `Idle → Waiting → Rotating → Restarting → Quiet → (Halted)`, 250 ms tick; max 4 failures per hold episode; retries 60/120/240 s; halted 10 min; a hold returning within the 90 s quiet window counts as a relapse, not a fresh episode. Engine restarts get **monotonic generations** (`restart.rs`); the hold is cleared only after the fresh engine is actually serving; `continue` is armed only on `Published{ready}`.

**WARP rotation** (`worker.rs::warp_rotate`): refuses org-managed registrations; disables WARP trusted-network switches during rotation (restores after); 3 attempts with backoff `(4<<(n-2))+(n*7)%3` seconds; per attempt: `registration new` → re-apply proxy mode → connect → wait ≤30 s for a **changed** trace IP → bucket dedup/ledger → probe → promote (swap + drain + purge). On failure: restore route + force a gateway generation bump.

**Self-healing resume** (`usage_reset*.rs`): marker files `usage-reset-{pending,result,continue,auto}.json`; the app can quit, be repaired by its own binary in worker mode (supervisor in its own process group), relaunch, and resume the interrupted turn by **typing `continue` through the normal send path** — but only after **12 readiness gates**: live source with send+writes, right session routed, no opening page, no cold transcripts, page-sync live, not busy, no active free-limit hold, empty composer, no attachments/uploads/context, no quotes, no pending draft blobs, no dictation, no queued ops. 12 attempts within 3 min.

**Session auto-recovery** (`auto_recovery.rs`, v4): watches transcript tail for unresolved errors; overload-class (503/529/gateway/throttle, explicitly excluding quota/content/context-overflow) auto-resend after 2.5 s, max 4 per error-id; content-filter class strips prompt-packs and retries; failed compaction triggers rewind.

**Per-IP quota model (experimentally proven by the template's authors):** burned IP + fresh identity → still limited; same identity through a WARP exit with different IP → quota restored; back on burned IP → limited again. **The window is keyed to the egress IP. ~100 light calls per IP window for the flash-free model; each heal costs ~50 s.**

### 2.3 wazi-code-actions-template (THE RUNTIME — battle-tested 4–5×, and live-validated on 2026-12-31)

18 files. **The design: do not reconstruct the app's behavior — run the whole Wazi Code 3.0.0 app headless (Xvfb) inside the runner and let it own the engine and the egress.** The runner only orchestrates lifecycle.

**What's in it:**
- `install_wazi_cli.sh` — downloads the official 3.0.0 tarball (347 MB, URL+SHA-256 pinned; default SHA `409398a9e7f1cc0e2a54fb4e20248059a58bdc1a65954fb170d75297f049c277`), verifies SHA, extracts, lays out POSIX shims, runs the patcher, installs `~/.local/bin/opencode`, hard version-gate `v3.0.0`. Idempotent via marker + layout check; cached across runs (`actions/cache` key `wazi-app-3.0.0-v1`, paths `~/.local/bin/opencode` + `~/wazi`).
- `wazi_patch_cli.py` (+ unit tests, 3/3 pass) — the Linux tarball's Bun-compiled `opencode-cli` embeds 5 absolute **Windows build paths** (`C:\Users\diyon\Downloads\focuscode-main\...\node_modules\.bun\...`) in TWO storage forms (JS double-escaped literals + raw length-prefixed Bun module-table entries); `createRequire` rejects them on Linux (ERR_INVALID_ARG_VALUE) and the CLI dies at startup. The patcher rewrites both forms to POSIX shim paths **preserving exact byte length** (padding with `/` right after the shim base — POSIX collapses them), verifies `remaining focuscode-main: 0` before writing, idempotent. Shims: `npmcli/run-script/lib`, `npmcli/arborist/lib`, `wfa/index.js`, `effect/platform-node/http.js`, `photon-node/` (needs real `photon_rs_bg.wasm` from `npm pack @silvia-odwyer/photon-node@0.3.4`).
- `start_wazi_app.sh` — modes `start|bounce|heal|status`. Ensures Xvfb (`:99`, 1280x900x24), **stages the patched CLI to `~/.config/ai.wazicode.desktop/cli/3.0.0-x64/` BEFORE launching the app** (the single most important ordering rule — the app stages its own copy and would reuse an unpatched one), launches Electron `setsid -f … --no-sandbox --disable-gpu-sandbox`, waits for the background service (discovery via `~/.local/state/opencode/service.json`), waits for egress routing, then a live probe: `opencode run --auto --archived --model opencode/deepseek-v4.1-flash-free "Reply with exactly FC_OK and nothing else."` `</dev/null` with 120 s timeout; on free-limit verdict → wait for the app's own rotation (rotations-counter > baseline, `WAZI_ROTATION_WAIT_S=240`) → bounce → re-probe, up to `WAZI_START_PASSES=3`.
- `factory_common.sh` — `run_opencode_live`: attached `opencode run --auto --archived --format json --model provider/model#variant "$(cat prompt)"` under `timeout --signal=TERM --kill-after=60s <budget>m`, **`</dev/null` always** (the v3 CLI polls stdin forever with no TTY), **output captured to FILES not pipes** (the service is a grandchild; piped capture blocks on EOF after a budget-kill), then a filtered JSON tail to console. `factory_wazi_app_heal`: wait rotation → bounce → probe; returns 1 (never fatal) if unhealed. Model policy: `resolve_muse_amber_model` (dynamic catalog regex, never hardcoded) and `next_variant_fallback` (`#high → #xhigh → base`). Plus artifact prune/package/step-summary helpers.
- `run_agent_task.sh` — multi-turn autonomous runner: each turn is a fresh attached session; turn prompt = task text + "AUTONOMOUS RUN BOOK" framing (turn N of T, inspect before acting, one coherent chunk, maintain `PROGRESS.md`, keep final answer short) + tail of previous turn's output (`TASK_CONTEXT_TAIL_CHARS=1500`). **The filesystem is the only memory across turns.** On free-limit: heal → retry SAME turn (≤3 extra attempts); on last attempt, fall back to a lighter model variant. Env knobs: `TASK_TURNS=6`, `TASK_MODEL=opencode/deepseek-v4.1-flash-free#high`, `TASK_BUDGET_MINUTES=25`, `TASK_HEAL_RETRIES=3`. Summary: `VERDICT: PASS — every turn answered; quota never stopped the workload.`
- `wazi_quota_smoke.sh` — the e2e hammer: N calls each `Reply with exactly SMOKE-<n>`, verdict 0 ok / 2 free-limit / 3 other; on 2 → heal → retry SAME call; PASS only if every call eventually answered; summary reports rotations + exit IPs.
- Two workflows — `wazi-agent-task.yml` (240 min timeout) and `wazi-quota-smoke.yml` (90 min): checkout → cache restore → install → start → engine sanity → run → upload artifacts `if: always()`. **Concurrency groups, `cancel-in-progress: false`** (one app, one workload — this is also the fair-use enforcement).
- `docs/06-ADVANCED-FACTORY.md` — the production patterns this was extracted from: **lanes** (`lanes.json`: branch + `allowed_paths` allowlist + handoff file per lane; a boundary check refuses out-of-lane commits), **drain gates** (shared `count_open_drain_issues`/`factory_drain_decision` — stop only when all waves done AND open P0/P1/P2 issue count is a **verified zero**; **fails open**: a failed `gh` query yields sentinel `-1` = "keep running"; dedupe by issue number), **chain dispatch** (self-dispatch with `chain_depth+1`, `MAX_CHAIN`, a pause variable, and a **randomized cooldown trimmed to the remaining job window** so a long sleep is never killed by the job timeout mid-chain).
- **`egress.json`** (the app's ground-truth state file, at `~/.config/ai.wazicode.desktop/egress/egress.json`): `{routing, autoRotate, gatewayPort (default 13430), buckets{}, rotations[], history[] (exit IPs tried), active:{transport: "masque"|"wireproxy"|"psiphon"|"direct", ip}}` — this confirms the bundled transports and is the observability surface you read (never guess).
- **WARNING: the template ships NO LICENSE file.** The owner authorized its use; when you fork, add MIT + attribution and note this in the commit.
- Task-file convention: any `.md` under `tasks/`; entire text is the task; good ones state Objective / Deliverables / a filesystem convention / Definition of done.

**Known gotchas (each was a bug before it was a rule):** stdin must be `</dev/null`; output to files, not pipes; patched CLI must be staged before app launch; `mv` into an existing dir nests (app/app) and breaks the layout check; first probe on a slow (2-core) box may need the built-in bounce (that's the 3-pass design working); dbus errors in the Electron log are cosmetic; keep `turns × (budget + ~2 min heal slack)` under `timeout-minutes`.

### 2.4 Validation baseline (already proven — your Phase 0 must reproduce this)

On 2026-12-31, in a 2-core/8 GB Linux sandbox (the target environment class): all scripts `bash -n` clean; both workflows valid YAML; patcher unit tests 3/3; **full install PASS** (SHA gate, 10/10 patches, `remaining focuscode-main: 0`, version gate `opencode v3.0.0`); **full app start PASS on probe pass 2** (first probe timed out, script's own bounce recovered it; service live on `127.0.0.1:49374`; egress `routing=true autoRotate=true`, transport=direct). Template authors' field evidence on GitHub-hosted runners: 25/25 smoke in 62 s; **150/150 hammer, 6 rotations through 5 distinct WARP IPs, ~50 s per heal, 11 min continuous unattended work**.

---

## 3. REUSE INVENTORY — WHAT YOU TAKE, FROM WHERE (THE SPINE)

| # | Need | Source | Take | Adaptation |
|---|---|---|---|---|
| R1 | Quota-engine lifecycle (install/patch/stage/start/bounce/heal/status/Xvfb) | actions-template | `install_wazi_cli.sh`, `wazi_patch_cli.py` + tests, `start_wazi_app.sh` **verbatim** | None until Phase 1, then add a JSON-events emitter wrapper (byte-compatible) |
| R2 | Attached engine invocation (service.json discovery, `</dev/null`, file-capture, budget-kill) | actions-template `factory_common.sh` | `run_opencode_live` + invariants | Port to the bridge daemon's process module, semantics identical |
| R3 | Heal orchestration + free-limit regexes + model fallback ladder | actions-template | `factory_wazi_app_heal`, `turn_hit_free_limit`, `resolve_muse_amber_model`, `next_variant_fallback` | Wrap as heal module; centralize regexes into one pattern table |
| R4 | Multi-turn runner + filesystem-as-memory | actions-template `run_agent_task.sh`, `tasks/example-task.md` | Turn framing, `PROGRESS.md`, tail-carry | Verbatim for CLI; daemon reuses the frame |
| R5 | E2E quota proof (hammer pattern) | actions-template `wazi_quota_smoke.sh` | Marker-per-call, verdict 0/2/3, heal-retry-same-call, summary | Generalize into the e2e harness |
| R6 | Factory patterns (lanes, drain gates, chain dispatch) | actions-template docs/06 | The 5 pieces listed in §2.3 | Build to the documented spec |
| R7 | Ledger / probe taxonomy / rotation semantics in Rust | Wazi-Code v4 source (MIT) | **`crates/wazi-egress/src/ledger.rs` lifted nearly verbatim**; `usage_probe.rs`/`auto.rs`/`free_limit.rs` as reference | Ledger becomes the relay's shared route ledger |
| R8 | Engine HTTP/SSE client | Wazi-Code v4 `crates/opencode-kit/src/client.rs` (MIT) | Client structure (worker GETs, writes, `/api/event` SSE, auth-header discipline) | Trim to daemon needs |
| R9 | Relay protocol design | FocusCode RE (§2.1) | Envelope, actions, events, caps, close codes, queue semantics | Clean-room implementation as `rift-protocol` |
| R10 | Mobile architecture | FocusCode RE (§2.1) | Screen map, auth flows, Keystore vault pattern, voice-orb UX, dictation contract | Clean-room Tauri 2 + React rebuild |
| R11 | Binary-hygiene gate | v3.0.0 bug class | Absolute-path scanner concept | Small script + seeded-red test in release pipeline |

**Deliberately NOT built:** your own WARP/MASQUE client (the app owns it — "the runner never talks to the WARP transports directly"); your own agent engine (opencode v3 via the app); a native desktop GUI (dropped — web UI only); your own patcher (R1 verbatim). **Target for genuinely-new code: ~7.5k LOC total.**

---

## 4. TARGET ARCHITECTURE

```
┌────────────── GitHub runner / Linux sandbox ───────────────┐
│  Xvfb :99 ─► WAZI CODE APP  (quota engine: opencode CLI +  │
│              egress gateway + 2 s watchdog +               │
│              masque/wireproxy/psiphon transports)          │
│                    │ service.json (attached runs ride it)  │
│                    ▼                                       │
│  RIFT BRIDGE (thin Rust daemon): engine SSE→RPC pump,      │
│    heal module (rotate→bounce→probe), session snapshots    │
│    + resume-exactly-once, relay client (role=desktop)      │
│  RIFT RUNNER SCRIPTS (R1/R2/R4): rift run / rift smoke     │
└──────────────┬─────────────────────────────────────────────┘
               │ WSS rift-protocol (R9)
       ┌───────▼────────┐          ┌─────────────────────┐
       │  RIFT RELAY    │◄─────────│  MOBILE (Tauri 2)   │
       │ devices,       │ F1:      │ chat, approvals,    │
       │ sessions (enc),│ dispatch │ files, dictation,   │
       │ shared route   │ webhook  │ targets view        │
       │ ledger (R7)    │          │ (R10 architecture)  │
       └────────────────┘          └─────────────────────┘
```

Four run modes, one daemon: **Runner** (inside a workflow job, no local UI), **Sandbox** (instabox-class VM, web UI on localhost), **Desktop** (same daemon), **Mobile** (the phone). Killer flow F1: phone taps a target (repo+goal) → relay fires `repository_dispatch` → workflow boots the runtime → the runner enrolls as a desktop device → the phone drives the agent live (streams, approvals, dictation) → job ends, PR opened, session synced. The relay is the durable fixed point; runners are caches.

---

## 5. WORKFLOW DISCIPLINE (EVERY PHASE, NO EXCEPTIONS)

For **each phase**, in order:

1. **Branch** `phase-N` from `main`.
2. **100x setup**: in the working repo, initialize `.100x/project.md` — name the phase's Riskiest-unknown, the Must-not-break (one sentence: "If X is wrong, the owner stops using it"), and the Moment. Run `/100x-setup` choices.
3. **Build** the phase per §6, maximizing reuse per §3. Log every unattended decision to `decisions.tsv` (decide → infer → log; ask back only when you truly cannot tell, one short question, build nothing until answered).
4. **Test**: unit + property tests for new logic; the phase's e2e gate (§6) must run in **both** a Linux sandbox and a GitHub runner. E2e scripts follow the smoke pattern: unique marker per call/step, verdict codes, heal-retry-same-unit, summary with evidence (rotations, exit IPs, timings), artifacts uploaded `if: always()`.
5. **Must-not-break with seeded red**: implement the phase's check as code; run it green; then plant a real defect on a throwaway copy (`git archive HEAD | tar -x -C /tmp/red`), watch it fail, keep the red file, undo. `100x finish --check` for the stage.
6. **Blind critic (gauntlet)**: for the phase's bar (§7), run a builder/critic cycle — the critic is a fresh-context agent, it inspects the actual output next to the named, fetchable reference with labels stripped, picks A or B, names the single biggest remaining gap. Loop until ours wins. No fixed rounds, no scores out of 10.
7. **Receipts**: `100x log` + `100x run push` each check with counts ("0 broken of N across M viewports", not "looks good"). `100x proof show` must display real receipts.
8. **Merge to `main`** only when every gate is green; tag `phase-N`.

CI on every push: the two template workflows (adapted) + unit tests + lint. Nightly: the soak job. **Concurrency groups on every workflow that runs the app.**

---

## 6. THE PHASES

### Phase 0 — Baseline fork & smoke (0.5–1 d, ~100% reuse)
Fork/copy the actions-template into the new repo as `runtime/` (or root). Add MIT LICENSE + attribution (template has none — note it in the commit). Wire both workflows unchanged.
**E2E gate:** `Wazi Quota Smoke calls=25` green on a GitHub runner AND in your sandbox. Record baseline (rotations, exit IPs, heal timings, cold/warm install times) in `docs/baseline.md`.
**Exit:** PASS verdicts + artifacts from both environments.

### Phase 1 — Quota-engine harness & observability (2–3 d, ~90% reuse)
Structured JSON events around the existing lifecycle (app/service/egress/probe/heal transitions → `events.jsonl`, sourced from `egress.json` + service state + probe results). Centralize the free-limit regexes into one pattern table (upstream wording drift lands there — see template docs/05 symptom A8). Build `rift doctor`: status + live probe + patch-check + staged-copy hash check, CI-gateable exit codes.
**E2E gate:** the 150-call hammer (battle-tested number) — expect ≥1 mid-run rotation and full recovery, 150/150 with heals documented; plus seeded red: corrupt the staged CLI → doctor must catch and repair.
**Exit:** hammer green with events.jsonl complete; doctor red-test green.

### Phase 2 — `rift-protocol` crate (3–4 d)
The R9 envelope exactly as specified in §2.1 (+ `hello` with desktop capabilities `{roots, models, max_msg_bytes, features[], engine_version}`, `error:{code, retryable}`, actions `edit.list`, `devices.revoke`, `quota.get`, `session.snapshot/restore`, E2E envelope format: SAS-paired devices → NaCl secretbox blobs, relay routes ciphertext). TS bindings generated. `relay-sim` dual-role test binary (stdin-scripted, the Wazi `--snap/--tree/--script` headless-verification pattern). Property/fuzz suite: reconnect storms, out-of-order rpc_results, 2 MB/60 msg/s boundaries, resume-exactly-once. Lift `ledger.rs` from Wazi v4 (R7) for the relay's shared route-ledger types.
**E2E gate:** golden wire fixtures round-trip Rust↔TS 100%; every property seeded with a defect that trips it (red files kept); 10 min fuzz clean.
**Exit:** property suite green with proven reds; fixtures frozen.

### Phase 3 — Bridge daemon (4–5 d)
Thin Rust daemon: engine attach (R2 semantics verbatim: `</dev/null`, file-capture, budget-kill), SSE→relay pump, RPC dispatch (`chat.*`→engine API; `workspace.*`→path-jailed bounded reads; `edit.*`→approval gate that **pushes** `edit.requested` to phones — FocusCode polled, we push), heal module wired to Phase-1 events, session snapshots + resume-exactly-once (idempotency key `run_id + message_index`; the 12 readiness gates from §2.2 evaluated before auto-`continue`).
**E2E gate (both environments):** scripted `relay-sim` phone drives a live daemon end-to-end: `chat.send` → deltas stream → `edit.requested` → approve → applied. Then `kill -9` the engine mid-turn → heal recovers → the turn resumes **exactly once** (asserted by the harness counting applies).
**Exit:** full-flow green both environments; resume-once proven live.

### Phase 4 — Relay server (3–4 d)
axum + tungstenite; device registry/presence/caps; session store encrypted at rest; **shared route ledger** (every bridge reports bucket facts → one memory with R7 timers — this is the structural improvement over per-runner state); `repository_dispatch` webhook for F1 (fine-grained PAT or GitHub App, stored encrypted relay-side); rate caps enforced server-side too.
**E2E gate:** (a) the 150-call smoke **through the relay** (bridge→relay→sim-phone) — zero desyncs, p99 RPC ≤ direct+25 ms; (b) 1-hour soak, flat RSS; (c) kill-mid-turn across a **re-dispatched job** — session restores, continues exactly once.
**Exit:** all three green, artifacts attached. (Owner decision needed here: where the relay is hosted — VPS/container.)

### Phase 5 — Mobile companion (7–10 d, clean-room R10)
Tauri 2 + React: device-code auth first (OAuth deep-link optional), targets view (desktop / sandbox / **CI runs** — this screen is the product's face), streaming chat (markdown + highlight.js), edit-approval diff cards (approve in ≤2 taps, ≤5 s from push), files browser, one-in-flight prompt queue with failure requeue, voice orb + dictation (contract per §2.1; whisper.cpp on the daemon side if budget allows — else defer to 5b). Token vault per platform (Keystore AES-GCM pattern from §2.1; Keychain; libsecret).
**E2E gate:** a physical Android phone ↔ sandbox bridge ↔ relay: **the moment demo, recorded** — dispatch a runner job from the phone (F1), drive it live, approve an edit, PR opened. Screen-sizes matrix clean on the five main screens.
**Exit:** recorded demo + latency receipts.

### Phase 6 — Factory layer & release gates (3–5 d)
`lanes.json` + allowlist boundary check + severity-labeled issues + shared drain decision (**fail-open −1 sentinel**) + chain dispatch (window-aware cooldown). Release pipeline: multi-OS build matrix, **binary-hygiene scanner with seeded-red** (scan every artifact for absolute build-machine paths — `/home/runner`, `/Users/`, `C:\Users\`, build tmp dirs; the v3.0.0 bug class), staged-copy hash gate, per-OS smoke boot (`rift doctor` green on all three OSes before any tag), reproducible packaging.
**E2E gate:** two-lane sample task with tester verification and a **provable drain stop** (fail-open asserted by killing `gh` mid-query); tagged release passing every gate on every OS.
**Exit:** convergent-stop proof + release green.

**Ongoing gauntlet bars** (see §7): cold-start vs bare `opencode` in the same runner; relay soak vs nginx websocket proxy under the same script; mobile screens vs named references; dictation vs cloud Whisper on a fixed clip.

---

## 7. GAUNTLET BARS (BLIND-CRITIC RULES)

A bar must be **Named, Fetchable, Comparable** — a real reference the critic can open/run, never a description. The critic is a separate fresh-context agent; it sees both outputs with labels stripped, must pick "A or B", and must name the single biggest remaining gap. Praise is not useful. Loop until ours wins.

| Component | Bar | Measurable half |
|---|---|---|
| Runner cold start | bare `opencode` CLI in the same GitHub runner | warm total < 20 s; first token < 8 s; engine stage < 5 s warm — receipts per release |
| Relay reliability | nginx websocket proxy under the same soak script | 1 h: 0 desyncs, 0 drops @60 msg/s, RSS flat, p99 ≤ direct+25 ms |
| Resume-once | the exhaustive property model (no external ref) | 100% properties hold, each red on a seeded defect |
| Binary hygiene | the Wazi v3.0.0 release (the named negative bar) | scanner 0 findings on all artifacts; red test fires on a seeded `C:\Users\...` path |
| Mobile chat screen | ChatGPT's current Android chat at 360×800 + 412×915 | blind A/B win; 60 fps scroll (perfetto trace) |
| Edit-approval card | GitHub's PR diff card (mobile web), same viewport | blind A/B win; approve ≤2 taps ≤5 s from push |
| Auth/onboarding | Tailscale's device-login flow | fresh user → first chat ≤ 90 s, scripted |
| Dictation | cloud Whisper on a fixed 60 s multilingual clip (ground truth in repo) | WER ≤ +10% relative; time-to-final ≤ 2 s on LAN |

**Must-not-break (100x, the one thing):** "If a resumed turn continues twice — or not at all — the owner stops trusting it." → kind `properties`, exhaustive on an executable model running `rift-protocol`'s own codec + the resume machine. Secondary: `numbers` (cold-start SLOs), `fresh-data` (rehydration vs stale-session), `screen-sizes` (web UI + mobile).

---

## 8. TECHNICAL APPENDIX — CONSTANTS, PATHS, SCHEMAS, GOTCHAS

**Environment facts:** GitHub-hosted `ubuntu-latest` ≈ 4 vCPU / 16 GB / ~14 GB free disk / 6 h job ceiling (public 360 min max); Linux sandbox class: 2-core / 8 GB (first probe may need the built-in bounce — keep `WAZI_START_PASSES=3`). Xvfb required for the app; dbus errors in the Electron log are cosmetic.

**Key paths:** app `~/wazi/app/wazicode-linux-x64/`; patched CLI `…/resources/opencode-cli`; shims `~/wazi/shim/`; engine on PATH `~/.local/bin/opencode`; staged copy `~/.config/ai.wazicode.desktop/cli/3.0.0-x64/opencode-cli` (must be the patched binary, staged BEFORE app launch); egress state `~/.config/ai.wazicode.desktop/egress/egress.json`; service discovery `~/.local/state/opencode/service.json`; app log `/tmp/wazi-app.log`.

**`egress.json` observed schema** (treat as contract; snapshot fixtures in Phase-1 tests; fail loudly on drift, never silently): `{routing: bool, autoRotate: bool, gatewayPort: 13430, buckets: {}, rotations: [], history: [{ip}], active: {transport: "masque"|"wireproxy"|"psiphon"|"direct", ip}}`.

**Env knobs (defaults):** `WAZI_TARBALL_URL`, `WAZI_SHA256`, `WAZI_HOME=~/wazi`, `WAZI_DISPLAY=:99`, `WAZI_START_PASSES=3`, `WAZI_ROTATION_WAIT_S=240`, `WAZI_SERVICE_WAIT_S=240`, `WAZI_PROBE_MODEL=opencode/deepseek-v4.1-flash-free`, `TASK_TURNS=6`, `TASK_MODEL=opencode/deepseek-v4.1-flash-free#high`, `TASK_BUDGET_MINUTES=25`, `TASK_HEAL_RETRIES=3`, `TASK_CONTEXT_TAIL_CHARS=1500`, `WAZI_SMOKE_CALLS=25`, `WAZI_SMOKE_CALL_TIMEOUT=180`.

**Cache:** `actions/cache@v4`, key `wazi-app-3.0.0-v1` (bump on version change), paths `~/.local/bin/opencode` + `~/wazi`.

**Quota facts (proven):** window keyed to egress IP (not identity); ~100 light calls per IP for flash-free; heal ≈ 50 s; model chain `#high → #xhigh → base`, Muse-Ember fallback resolved dynamically from `opencode models`.

**Ledger timers (for the relay's shared ledger, R7):** quota → next UTC midnight + 15 min; IP-block → 24 h; candidate transport failure → 1→2→4→8→10 min doubling; caps 512 buckets / 256 candidates; candidate keys FNV-1a-64 of the URL (never raw credentials); atomic tmp+rename.

**The 12 continue-readiness gates** (all must hold before auto-`continue`): live source with send+writes; correct session routed; no opening page; no cold transcripts; page-sync live; not busy; no active quota hold; empty composer; no attachments/uploads/context; no quotes; no pending draft blobs; no dictation and no queued ops.

**Free-limit regex families to centralize:** `free usage limit | provider.free-limit | FreeUsageLimitError | free usage reached | usage limit reached | daily free limit | free limit reached | quota exhausted | 429-with-free/quota-context`. Bare 429 is NOT a quota signal. Content-filter markers (`content filter | safety | moderation | contentpolicy | responsibleai`) short-circuit to Unverified BEFORE quota checks. Wording drift lands in this one table.

**Relay protocol reference:** full spec is §2.1 — implement it exactly; add `hello`/caps, `error.retryable`, `edit.list`, `devices.revoke`, `quota.get`, `session.snapshot/restore`, E2E mode. Golden fixtures are the contract between Rust and TS.

---

## 9. RULES OF ENGAGEMENT

- **Reuse before build.** Consult §3 before writing any component. If a source repo has it, take it (all sources are MIT or owner-authorized; the FocusCode side is clean-room architecture only — their code never ships).
- **Exclusions (structural, not preferences):** no WARP-registration farming of your own (the app's built-in behavior stays inside the app); no jailbreak/prompt-evasion packs; no parallel free-capacity farming.
- **Fair use:** one runner, one workload, concurrency-serialized — same stance and enforcement as the template.
- **Honesty:** every claim receipted; a check that never failed proves nothing (seed reds); report failures with output, never promise later delivery; unknowns stay labeled [U], never silently dropped.
- **Security defaults:** provider keys only in the engine's isolated profile, redacted from all logs/receipts; on runners, job-scoped OIDC-derived credentials where possible, `GITHUB_TOKEN` never given to the agent's tool layer by default (PR writes via a separate restricted token through the approval gate); relay sessions encrypted at rest; E2E mode for paired devices.
- **Ask the owner only when this document genuinely doesn't answer** — one short question, then proceed with the cheapest reversible choice, logged to `decisions.tsv`.

---

## 10. DEFINITION OF DONE (PROJECT LEVEL)

Phases 0–6 all merged and tagged; every phase's e2e green in both environments with artifacts; the F1 moment demo recorded (phone → runner job → approve edit → PR); the 150-call hammer passing through the full stack (phone→relay→bridge→engine with rotations surviving); a tagged multi-OS release passing binary-hygiene, staged-hash, and per-OS smoke gates; `decisions.tsv` and receipts complete; `100x finish --check` green on the final run.

**Begin now with §1 (skills setup), then Phase 0.**
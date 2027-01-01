"""Bridge logic against a fake engine: no sockets, no model, no quota.

Run: python3 -m unittest rift.tests.test_bridge -v
"""

import json
import tempfile
import unittest
from pathlib import Path

from rift import bridge as b
from rift import protocol as p


class FakeEngine:
    """Records every call; answers like the v3 engine would."""

    def __init__(self) -> None:
        self.calls: list[tuple] = []
        self.session_list: list[dict] = []
        self.msg_store: dict[str, list[dict]] = {}
        self.perm_store: dict[str, list[dict]] = {}
        self.fail_prompt = False
        self.files: dict[str, str] = {}

    def _rec(self, name, *args, **kwargs):
        self.calls.append((name, args, kwargs))

    async def sessions(self, directory):
        self._rec("sessions", directory)
        return list(self.session_list)

    async def session(self, session_id):
        self._rec("session", session_id)
        return next((s for s in self.session_list if s["id"] == session_id), None)

    async def create_session(self, title, directory):
        self._rec("create_session", title, directory)
        session = {"id": f"ses_{len(self.session_list) + 1}", "title": title, "location": {"directory": directory}}
        self.session_list.append(session)
        self.msg_store[session["id"]] = []
        return session

    async def messages(self, session_id):
        self._rec("messages", session_id)
        return list(self.msg_store.get(session_id, []))

    async def prompt(self, session_id, text, delivery="queue"):
        self._rec("prompt", session_id, text, delivery)
        if self.fail_prompt:
            raise b.EngineError("engine_http_500", "boom")
        self.msg_store[session_id].append({"id": f"msg_{len(self.msg_store[session_id]) + 1}", "type": "user", "text": text})
        return {"id": "msg_x", "type": "user", "delivery": delivery}

    async def interrupt(self, session_id):
        self._rec("interrupt", session_id)
        return {"interrupted": True}

    async def revert(self, session_id, message_id, files=False):
        self._rec("revert", session_id, message_id, files)
        return {}

    async def permissions(self, session_id):
        self._rec("permissions", session_id)
        return list(self.perm_store.get(session_id, []))

    async def reply_permission(self, session_id, request_id, approve, always=False):
        self._rec("reply", session_id, request_id, approve, always)
        return {}

    async def fs_list(self, path):
        self._rec("fs_list", path)
        return [{"path": f"{path}/a.txt", "type": "file"}]

    async def fs_read(self, path):
        self._rec("fs_read", path)
        if path not in self.files:
            raise b.EngineError("engine_http_404", "no such file")
        return self.files[path]

    async def models(self, directory):
        return [{"providerID": "opencode", "id": "m1", "name": "Model One"}]

    async def usage_limits(self, directory):
        return None


# The bridge calls Engine.<name>; bind the fake's names onto it.
def make_bridge(tmp: Path, engine: FakeEngine | None = None, egress: Path | None = None) -> b.Bridge:
    engine = engine or FakeEngine()
    work = tmp / "work"
    work.mkdir(exist_ok=True)
    state = tmp / "state.json"
    idem = b.PersistentIdempotency(state)
    bridge = b.Bridge(engine, "ws://127.0.0.1:1", "pc-1", "tok", "test-bridge", [str(work)], idem, egress)
    return bridge


def run(coro):
    import asyncio

    loop = asyncio.new_event_loop()
    try:
        return loop.run_until_complete(coro)
    finally:
        loop.close()


class MessageMapping(unittest.TestCase):
    def test_user_and_assistant_shapes_from_v3(self):
        user = {"id": "msg_u", "type": "user", "text": "hi", "files": [], "time": {"created": 1}}
        assistant = {"id": "msg_a", "type": "assistant", "time": {"created": 2},
                     "content": [{"type": "reasoning", "text": "thinking"}, {"type": "text", "text": "answer"}]}
        self.assertEqual(b.map_message(user), {"id": "msg_u", "role": "user", "text": "hi", "time": 1})
        self.assertEqual(b.map_message(assistant)["text"], "answer")
        self.assertEqual(b.map_message({"id": "x", "type": "assistant", "content": []})["text"], "")


class EngineEventMapping(unittest.TestCase):
    def test_text_and_reasoning_deltas_become_chat_delta(self):
        frames = b.map_engine_event({"id": "e1", "type": "session.text.delta",
                                     "data": {"sessionID": "s1", "assistantMessageID": "m1", "ordinal": 1, "delta": "Hel"}})
        self.assertEqual(frames, [p.event(None, p.EVENT_CHAT_DELTA, {"chat_id": "s1", "message_id": "m1", "kind": "text", "text": "Hel", "busy": True})])
        frames = b.map_engine_event({"type": "session.reasoning.delta", "data": {"sessionID": "s1", "assistantMessageID": "m1", "delta": "hmm"}})
        self.assertEqual(frames[0]["payload"]["kind"], "reasoning")

    def test_run_lifecycle_becomes_agent_status(self):
        started = b.map_engine_event({"type": "session.execution.started", "data": {"sessionID": "s1"}})
        self.assertEqual(started[0]["event"], p.EVENT_AGENT_STATUS)
        self.assertTrue(started[0]["payload"]["busy"])
        for terminal in ("session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.idle"):
            frames = b.map_engine_event({"type": terminal, "data": {"sessionID": "s1", "error": {"message": "quota"}}})
            self.assertFalse(frames[0]["payload"]["busy"], terminal)
        failed = b.map_engine_event({"type": "session.execution.failed", "data": {"sessionID": "s1", "error": "rate limited"}})[0]["payload"]
        self.assertIn("rate limited", failed["error"])

    def test_permission_asked_becomes_edit_requested(self):
        frames = b.map_engine_event({"type": "permission.asked", "data": {
            "id": "per_1", "sessionID": "s1", "action": "edit", "resources": ["/w/a.txt"], "message": "may I"}})
        self.assertEqual(frames, [p.event(None, p.EVENT_EDIT_REQUESTED, {"request_id": "per_1", "chat_id": "s1", "action": "edit",
                                                                         "resources": ["/w/a.txt"], "message": "may I", "resolved": False})])

    def test_tool_events_carry_the_tool_name_only(self):
        frames = b.map_engine_event({"type": "session.tool.called", "data": {
            "sessionID": "s1", "assistantMessageID": "m1", "id": "edit", "input": {"path": "/etc/shadow", "content": "x"}, "executed": False}})
        self.assertEqual(frames[0]["payload"]["tool"], "edit")
        text = json.dumps(frames)
        self.assertNotIn("shadow", text)
        self.assertNotIn("content", text)

    def test_usage_becomes_quota_state_and_unknown_is_ignored(self):
        frames = b.map_engine_event({"type": "session.usage.updated", "data": {"sessionID": "s1", "cost": 0.01, "tokens": {"input": 10}}})
        self.assertEqual(frames[0]["event"], p.EVENT_QUOTA_STATE)
        self.assertEqual(frames[0]["payload"]["tokens"], {"input": 10})
        self.assertEqual(b.map_engine_event({"type": "tui.toast.show", "data": {"text": "hi"}}), [])
        self.assertEqual(b.map_engine_event({"type": "session.text.delta"}), [p.event(None, p.EVENT_CHAT_DELTA, {
            "chat_id": None, "message_id": None, "kind": "text", "text": "", "busy": True})])


class Dispatch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.engine = FakeEngine()
        self.bridge = make_bridge(self.tmp, self.engine)

    def tearDown(self):
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    async def _new_chat(self) -> str:
        return (await self.bridge._dispatch("chat.new", {"title": "t"}))["chat_id"]

    def test_chat_select_is_chronological_and_skips_bookkeeping_records(self):
        self.engine.msg_store["ses_x"] = [
            {"id": "m3", "type": "idle", "time": {"created": 30}, "outcome": "succeeded"},
            {"id": "m2", "type": "assistant", "time": {"created": 20}, "content": [{"type": "text", "text": "PONG"}]},
            {"id": "m1", "type": "user", "time": {"created": 10}, "text": "ping"},
        ]
        self.engine.session_list.append({"id": "ses_x", "title": "x", "location": {"directory": self.bridge.directory}})
        chat = run(self.bridge._dispatch("chat.select", {"chat_id": "ses_x"}))
        self.assertEqual([(m["role"], m["text"]) for m in chat["messages"]], [("user", "ping"), ("assistant", "PONG")])

    def test_state_get_lists_chats_roots_and_models(self):
        state = run(self.bridge._dispatch("state.get", {}))
        self.assertEqual(state["roots"], [str((self.tmp / "work").resolve())])
        self.assertEqual(state["models"], [{"id": "opencode/m1", "label": "Model One", "unlimited": False}])
        self.assertEqual(state["chats"], [])
        chat_id = run(self._new_chat())
        state = run(self.bridge._dispatch("state.get", {}))
        self.assertEqual(state["active_chat_id"], chat_id)

    def test_send_is_delivered_exactly_once_per_key(self):
        chat_id = run(self._new_chat())
        first = run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "one", "idempotency_key": "run-1:0"}))
        again = run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "one", "idempotency_key": "run-1:0"}))
        self.assertFalse(first["duplicate"])
        self.assertTrue(again["duplicate"])
        self.assertEqual(first["prompt_count"], 1)
        self.assertEqual(again["prompt_count"], 1)
        self.assertEqual(len([c for c in self.engine.calls if c[0] == "prompt"]), 1)
        other = run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "one", "idempotency_key": "run-1:1"}))
        self.assertEqual(other["prompt_count"], 2)

    def test_a_key_without_a_result_does_not_block_a_retry(self):
        chat_id = run(self._new_chat())
        self.bridge.idem.claim("run-2:0")  # a crash between claim and engine call
        res = run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "run-2:0"}))
        self.assertFalse(res["duplicate"])
        self.assertEqual(res["prompt_count"], 1)

    def test_engine_failure_releases_the_key(self):
        chat_id = run(self._new_chat())
        self.engine.fail_prompt = True
        with self.assertRaises(b.EngineError):
            run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "run-3:0"}))
        self.engine.fail_prompt = False
        res = run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "run-3:0"}))
        self.assertFalse(res["duplicate"])

    def test_idempotency_survives_a_restart(self):
        chat_id = run(self._new_chat())
        run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "run-4:0"}))
        twin = make_bridge(self.tmp, self.engine)
        twin.idem = b.PersistentIdempotency(self.tmp / "state.json")
        again = run(twin._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "run-4:0"}))
        self.assertTrue(again["duplicate"])

    def test_queues_unless_steering_is_asked_for(self):
        chat_id = run(self._new_chat())
        run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "a", "idempotency_key": "k1"}))
        run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "b", "idempotency_key": "k2", "steer": True}))
        self.assertEqual([c[1][2] for c in self.engine.calls if c[0] == "prompt"], ["queue", "steer"])

    def test_rewind_stages_then_commits_and_rejects_bad_index(self):
        chat_id = run(self._new_chat())
        run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "x", "idempotency_key": "k"}))
        res = run(self.bridge._dispatch("chat.rewind", {"chat_id": chat_id, "message_index": 0}))
        self.assertTrue(res["rewound"])
        self.assertEqual([c for c in self.engine.calls if c[0] == "revert"][0][1][:2], (chat_id, "msg_1"))
        with self.assertRaises(b.PermissionDenied):
            run(self.bridge._dispatch("chat.rewind", {"chat_id": chat_id, "message_index": 7}))

    def test_permission_reply_uses_the_engine_decision_words(self):
        chat_id = run(self._new_chat())
        self.engine.perm_store[chat_id] = [{"id": "per_1", "sessionID": chat_id, "action": "edit", "resources": ["/w/a"]}]
        listed = run(self.bridge._dispatch("edit.list", {"chat_id": chat_id}))
        self.assertEqual(listed["requests"][0]["request_id"], "per_1")
        run(self.bridge._dispatch("edit.apply", {"chat_id": chat_id, "request_id": "per_1", "approve": True}))
        run(self.bridge._dispatch("edit.apply", {"chat_id": chat_id, "request_id": "per_2", "approve": False}))
        run(self.bridge._dispatch("edit.apply", {"chat_id": chat_id, "request_id": "per_3", "approve": True, "always": True}))
        replies = [(c[1][1], c[1][3]) for c in self.engine.calls if c[0] == "reply"]
        self.assertEqual(replies, [("per_1", False), ("per_2", False), ("per_3", True)])
        with self.assertRaises(b.PermissionDenied):
            run(self.bridge._dispatch("edit.apply", {"chat_id": chat_id}))

    def test_a_chat_from_another_directory_is_refused(self):
        self.engine.session_list.append({"id": "ses_other", "title": "elsewhere", "location": {"directory": "/somewhere/else"}})
        with self.assertRaises(b.PermissionDenied):
            run(self.bridge._dispatch("chat.select", {"chat_id": "ses_other"}))
        self.assertEqual([c for c in self.engine.calls if c[0] == "messages"], [])

    def test_unimplemented_action_is_reported_as_unsupported(self):
        with self.assertRaises(b.EngineError) as ctx:
            run(self.bridge._dispatch("terminal.attach", {}))
        self.assertEqual(ctx.exception.code, p.ERR_UNSUPPORTED)


class EngineResilience(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.bridge = make_bridge(self.tmp)

    def tearDown(self):
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_a_down_engine_is_a_retryable_error_not_a_crash(self):
        import asyncio

        async def scenario():
            async with b.aiohttp.ClientSession() as http:
                dead = b.Engine("http://127.0.0.1:1", "nope", http)
                dead_bridge = b.Bridge(dead, "ws://127.0.0.1:1", "pc-1", "tok", "t", [str(self.tmp / "work")], b.PersistentIdempotency(self.tmp / "s.json"))

                class Ws:
                    def __init__(self): self.sent = []

                    async def send(self, raw): self.sent.append(json.loads(raw))

                ws = Ws()
                await dead_bridge._on_frame(ws, p.encode(p.rpc("phone-1", "state.get", {}, req_id="r9")))
                self.assertEqual(ws.sent[0]["type"], p.TYPE_RPC_RESULT)
                self.assertFalse(ws.sent[0]["ok"])
                self.assertEqual(ws.sent[0]["error"]["code"], p.ERR_INTERNAL)
                self.assertTrue(ws.sent[0]["error"]["retryable"])
                self.assertIn("engine_unreachable", ws.sent[0]["error"]["message"])

        run(scenario())

    def test_startup_waits_for_the_engine_with_backoff(self):
        import asyncio

        class Flaky:
            def __init__(self): self.calls = 0

            async def sessions(self, directory):
                self.calls += 1
                if self.calls < 3:
                    raise b.EngineError("engine_unreachable", "refused")
                return [{"id": "ses_1"}]

        slept = []

        async def fake_sleep(seconds):
            slept.append(seconds)

        async def scenario():
            bridge = b.Bridge(Flaky(), "ws://127.0.0.1:1", "pc-1", "tok", "t", [str(self.tmp / "work")], b.PersistentIdempotency(self.tmp / "s.json"))
            failures = await bridge._wait_for_engine(sleep=fake_sleep)
            return failures

        self.assertEqual(run(scenario()), 2)
        self.assertEqual(slept, [1.5, 3.0])

    def test_a_bad_http_status_is_an_engine_error(self):
        import asyncio

        import aiohttp.web

        async def scenario():
            async with b.aiohttp.ClientSession() as http:
                async def handler(request):
                    return aiohttp.web.json_response({"data": {"message": "nope"}}, status=404)

                app = aiohttp.web.Application()
                app.router.add_get("/api/session/x", handler)
                runner = aiohttp.web.AppRunner(app)
                await runner.setup()
                site = aiohttp.web.TCPSite(runner, "127.0.0.1", 0)
                await site.start()
                port = runner.addresses[0][1]
                try:
                    engine = b.Engine(f"http://127.0.0.1:{port}", "x", http)
                    with self.assertRaises(b.EngineError) as ctx:
                        await engine.session("x")
                    return ctx.exception.code
                finally:
                    await runner.cleanup()

        self.assertEqual(run(scenario()), "engine_http_404")


class HealHookup(unittest.TestCase):
    """A run that hits the free-tier wall is healed and run again, never looped."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.engine = FakeEngine()
        self.bridge = make_bridge(self.tmp, self.engine)
        self.sent: list[dict] = []
        outer = self

        class Ws:
            async def send(self, raw):
                outer.sent.append(json.loads(raw))

        self.bridge.ws = Ws()
        chat_id = run(self.bridge._dispatch("chat.new", {"title": "t"}))["chat_id"]
        self.chat_id = chat_id
        run(self.bridge._dispatch("chat.send", {"chat_id": chat_id, "text": "do it", "idempotency_key": "run-9:0"}))

    def tearDown(self):
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def quota(self) -> list[dict]:
        return [e["payload"] for e in self.sent if e.get("event") == p.EVENT_QUOTA_STATE]

    def prompts(self) -> int:
        return len([c for c in self.engine.calls if c[0] == "prompt"])

    def test_the_wall_is_told_apart_from_a_transient(self):
        live_error = {"type": "provider.free-limit", "message": "Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models.", "status": 429, "retryAfterMs": 4122000}
        self.assertTrue(b.FREE_LIMIT_RE.search(json.dumps(live_error)))
        self.assertTrue(b.FREE_LIMIT_RE.search("FreeUsageLimitError"))
        self.assertIsNone(b.FREE_LIMIT_RE.search("ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway"))
        self.assertIsNone(b.FREE_LIMIT_RE.search("session cancelled by user"))

    def test_a_successful_heal_runs_the_message_again(self):
        self.bridge.heal_cmd = "exit 0"
        run(self.bridge._on_free_limit(self.chat_id))
        self.assertEqual(self.prompts(), 2)
        self.assertEqual(self.bridge.heal_results, [True])
        kinds = [q.get("heal") for q in self.quota()]
        self.assertEqual(kinds, ["needed", "started", "verified", "rerun_started"])
        self.assertNotIn("halted", self.quota()[-1])
        # The re-run replaced the recorded answer, so a phone retry is still a duplicate.
        again = run(self.bridge._dispatch("chat.send", {"chat_id": self.chat_id, "text": "do it", "idempotency_key": "run-9:0"}))
        self.assertTrue(again["duplicate"])

    def test_the_heal_is_told_the_burned_exit(self):
        egress = self.tmp / "egress.json"
        egress.write_text(json.dumps({"routing": True, "active": {"transport": "masque", "ip": "203.0.113.5", "proxyUrl": "http://u:secret@127.0.0.1:1"}}))
        self.bridge.egress_json = egress
        self.bridge.heal_cmd = 'test "$WAZI_BURNED_EXIT_IP" = 203.0.113.5'
        run(self.bridge._chat_send({"chat_id": self.chat_id, "text": "again", "idempotency_key": "run-9:1"}))
        run(self.bridge._on_free_limit(self.chat_id))
        self.assertEqual(self.bridge.heal_results, [True])
        self.assertNotIn("secret", json.dumps(self.sent))

    def test_a_failed_heal_halts_and_leaves_the_message_free_to_retry(self):
        self.bridge.heal_cmd = "exit 1"
        run(self.bridge._on_free_limit(self.chat_id))
        self.assertEqual(self.prompts(), 1)
        self.assertEqual(self.bridge.heal_results, [False])
        self.assertTrue(self.quota()[-1]["halted"])
        self.assertEqual(self.quota()[-1]["heal"], "failed")
        self.assertTrue(self.bridge.idem.claim("run-9:0"))

    def test_heals_are_capped_per_hour(self):
        self.bridge.heal_cmd = "exit 0"
        for _ in range(b.HEAL_MAX_PER_HOUR):
            run(self.bridge._on_free_limit(self.chat_id))
        run(self.bridge._on_free_limit(self.chat_id))
        self.assertEqual(len(self.bridge.heal_times), b.HEAL_MAX_PER_HOUR)
        self.assertEqual(self.prompts(), 1 + b.HEAL_MAX_PER_HOUR)
        self.assertEqual(self.quota()[-1]["heal"], "refused")
        self.assertTrue(self.quota()[-1]["halted"])

    def test_without_a_heal_command_the_phone_is_told_and_nothing_loops(self):
        self.bridge.heal_cmd = None
        run(self.bridge._on_free_limit(self.chat_id))
        self.assertEqual(self.prompts(), 1)
        self.assertEqual([q.get("heal") for q in self.quota()], ["needed", "not_configured"])
        self.assertTrue(self.quota()[-1]["halted"])

    def test_the_live_failure_event_shape_triggers_it(self):
        import asyncio

        self.bridge.heal_cmd = "exit 0"

        async def scenario():
            await self.bridge._forward_event(self.bridge.ws, {"id": "evt_1", "type": "session.execution.failed", "data": {
                "sessionID": self.chat_id,
                "error": {"type": "provider.free-limit", "message": "Free usage limit reached.", "status": 429, "retryAfterMs": 4122000}}})
            pending = [t for t in asyncio.all_tasks() if t is not asyncio.current_task()]
            await asyncio.gather(*pending)

        run(scenario())
        self.assertEqual(self.prompts(), 2)
        self.assertIn("session.execution.failed", [e["payload"].get("kind") for e in self.sent if e.get("event") == p.EVENT_AGENT_STATUS])

    def test_a_transient_failure_does_not_heal(self):
        import asyncio

        self.bridge.heal_cmd = "exit 0"

        async def scenario():
            await self.bridge._forward_event(self.bridge.ws, {"id": "evt_2", "type": "session.execution.failed", "data": {
                "sessionID": self.chat_id, "error": {"type": "runtime", "message": "ERR_PROXY_TUNNEL: Proxy refused to open a tunnel: 502 Bad Gateway"}}})
            await asyncio.sleep(0.05)

        run(scenario())
        self.assertEqual(self.prompts(), 1)
        self.assertEqual(self.quota(), [])


class WorkspaceJail(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.engine = FakeEngine()
        self.bridge = make_bridge(self.tmp, self.engine)
        self.work = (self.tmp / "work").resolve()
        (self.tmp / "secret.txt").write_text("top secret")

    def tearDown(self):
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_read_is_confined_to_the_roots(self):
        self.engine.files[str(self.work / "a.txt")] = "hello"
        ok = run(self.bridge._dispatch("workspace.read", {"file": "a.txt"}))
        self.assertEqual(ok["text"], "hello")
        self.assertFalse(ok["truncated"])
        for payload in ({"file": "../secret.txt"}, {"root": str(self.tmp), "file": "secret.txt"}, {"root": "/", "file": "etc/passwd"}):
            with self.assertRaises(b.PermissionDenied, msg=str(payload)):
                run(self.bridge._dispatch("workspace.read", payload))
        listed = run(self.bridge._dispatch("workspace.files", {}))
        self.assertEqual(listed["files"][0]["type"], "file")
        with self.assertRaises(b.PermissionDenied):
            run(self.bridge._dispatch("workspace.files", {"root": "/"}))

    def test_read_is_capped(self):
        self.engine.files[str(self.work / "big.txt")] = "x" * 5000
        res = run(self.bridge._dispatch("workspace.read", {"file": "big.txt", "max_bytes": 100}))
        self.assertTrue(res["truncated"])
        self.assertEqual(len(res["text"]), 100)
        self.assertLessEqual(b.MAX_READ_BYTES, 256 * 1024)


class QuotaState(unittest.TestCase):
    def test_egress_summary_never_carries_the_proxy_url_or_password(self):
        tmp = Path(tempfile.mkdtemp())
        egress = tmp / "egress.json"
        egress.write_text(json.dumps({
            "routing": True, "autoRotate": True, "gatewayPort": 13430,
            "active": {"transport": "masque", "ip": "203.0.113.9"},
            "proxy": "socks5://user:hunter2@127.0.0.1:1080",
            "rotations": [1, 2, 3], "history": [],
        }))
        bridge = make_bridge(tmp, egress=egress)
        state = run(bridge._dispatch("quota.get", {}))
        text = json.dumps(state)
        self.assertNotIn("hunter2", text)
        self.assertNotIn("127.0.0.1:1080", text)
        self.assertEqual(state["egress"], {"routing": True, "autoRotate": True, "rotations": 3, "history": 0,
                                           "active_transport": "masque", "active_ip": "203.0.113.9"})

    def test_redact_strips_secret_shaped_keys(self):
        out = b._redact({"password": "x", "nested": {"api_token": "y", "ok": 1}, "list": [{"secret": "z"}]})
        self.assertEqual(out, {"password": "<redacted>", "nested": {"api_token": "<redacted>", "ok": 1}, "list": [{"secret": "<redacted>"}]})


if __name__ == "__main__":
    unittest.main()

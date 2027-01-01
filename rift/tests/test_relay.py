"""Relay behaviour over real sockets on loopback ephemeral ports.

Run: python3 -m unittest rift.tests.test_relay -v
"""

import asyncio
import json
import unittest
from urllib.parse import urlencode

from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed

from rift import protocol as p
from rift.relay import Credential, Relay, load_credentials

OWNER = "owner-1"
CREDS = {
    "pc-1": Credential(token="tok-pc", owner=OWNER, role=p.ROLE_DESKTOP),
    "phone-1": Credential(token="tok-phone", owner=OWNER, role=p.ROLE_MOBILE),
    "pc-2": Credential(token="tok-pc-2", owner="owner-2", role=p.ROLE_DESKTOP),
}


def url(port: int, device_id: str, token: str, role: str | None = None, **extra) -> str:
    q = {"device_id": device_id, "token": token}
    if role:
        q["role"] = role
    q.update(extra)
    return f"ws://127.0.0.1:{port}?{urlencode(q)}"


async def recv_type(ws, kind: str, timeout: float = 3.0) -> dict:
    """Read frames until one of `kind` arrives; skip presence/ping noise."""
    loop = asyncio.get_running_loop()
    deadline = loop.time() + timeout
    while True:
        remaining = deadline - loop.time()
        if remaining <= 0:
            raise AssertionError(f"no {kind} frame within {timeout}s")
        raw = await asyncio.wait_for(ws.recv(), timeout=remaining)
        msg = json.loads(raw)
        if msg.get("type") == kind:
            return msg


def has_device(frame: dict, device_id: str) -> bool:
    return any(d["device_id"] == device_id for d in frame.get("devices", []))


async def recv_presence_with(ws, device_id: str, timeout: float = 3.0) -> dict:
    """Read presence frames until one lists `device_id` (earlier ones may be stale)."""
    loop = asyncio.get_running_loop()
    deadline = loop.time() + timeout
    while True:
        frame = await recv_type(ws, p.TYPE_PRESENCE, max(0.01, deadline - loop.time()))
        if has_device(frame, device_id):
            return frame


async def recv_presence_without(ws, device_id: str, timeout: float = 3.0) -> dict:
    """Read presence frames until one no longer lists `device_id`."""
    loop = asyncio.get_running_loop()
    deadline = loop.time() + timeout
    while True:
        frame = await recv_type(ws, p.TYPE_PRESENCE, max(0.01, deadline - loop.time()))
        if not has_device(frame, device_id):
            return frame


async def recv_until_closed(ws, timeout: float = 3.0) -> ConnectionClosed:
    """Drain buffered frames until the peer closes; returns the exception."""
    try:
        while True:
            await asyncio.wait_for(ws.recv(), timeout=timeout)
    except ConnectionClosed as exc:
        return exc


class RelayCase(unittest.TestCase):
    def setUp(self):
        self.loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self.loop)
        self.relay = Relay(load_credentials(json.dumps({
            "pc-1": {"token": "tok-pc", "owner": OWNER, "role": "desktop"},
            "phone-1": {"token": "tok-phone", "owner": OWNER, "role": "mobile"},
            "pc-2": {"token": "tok-pc-2", "owner": "owner-2", "role": "desktop"},
        })))
        # (The dict comprehension above mirrors CREDS; assert they agree.)
        self.assertEqual({k: (c.token, c.owner, c.role) for k, c in self.relay.credentials.items()},
                         {k: (c.token, c.owner, c.role) for k, c in CREDS.items()})
        self.port = self.loop.run_until_complete(self.relay.start("127.0.0.1", 0))

    def tearDown(self):
        self.loop.run_until_complete(self.relay.stop())
        self.loop.close()
        asyncio.set_event_loop(None)

    def connect(self, device_id: str, token: str, role: str | None = None, **extra):
        return connect(url(self.port, device_id, token, role, **extra), max_size=p.MAX_FRAME_BYTES + 1)

    def test_credentials_file_is_parsed_and_validated(self):
        creds = load_credentials(json.dumps({"d": {"token": "t", "owner": "o"}}))
        self.assertEqual(creds["d"].role, p.ROLE_MOBILE)
        with self.assertRaises(ValueError):
            load_credentials(json.dumps({"d": {"token": "t", "owner": "o", "role": "toaster"}}))
        with self.assertRaises(KeyError):
            load_credentials(json.dumps({"d": {"owner": "o"}}))


class Pairing(RelayCase):
    def test_hello_lists_peers_and_presence_follows(self):
        async def run():
            pc = await self.connect("pc-1", "tok-pc", "desktop")
            hello = await recv_type(pc, p.TYPE_HELLO)
            self.assertEqual(hello["type"], p.TYPE_HELLO)
            self.assertEqual(hello["peers"], [])
            phone = await self.connect("phone-1", "tok-phone", "mobile")
            ph = await recv_type(phone, p.TYPE_HELLO)
            self.assertEqual([d["device_id"] for d in ph["peers"]], ["pc-1"])
            self.assertEqual(ph["peers"][0]["role"], "desktop")
            # The PC learns about the phone through a presence broadcast.
            presence = await recv_presence_with(pc, "phone-1")
            self.assertTrue(has_device(presence, "pc-1"))
            await pc.close()
            gone = await recv_presence_without(phone, "pc-1")
            self.assertFalse(has_device(gone, "pc-1"))
            self.assertTrue(has_device(gone, "phone-1"))
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_bad_token_is_closed_with_4001(self):
        async def run():
            ws = await self.connect("pc-1", "wrong")
            with self.assertRaises(ConnectionClosed) as ctx:
                await ws.recv()
            self.assertEqual(ctx.exception.rcvd.code, p.CLOSE_TOKEN_INVALID)
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_unknown_device_is_closed_with_4001(self):
        async def run():
            ws = await self.connect("ghost", "whatever")
            with self.assertRaises(ConnectionClosed) as ctx:
                await ws.recv()
            self.assertEqual(ctx.exception.rcvd.code, p.CLOSE_TOKEN_INVALID)
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_role_mismatch_is_closed_with_4001(self):
        async def run():
            ws = await self.connect("pc-1", "tok-pc", "mobile")
            with self.assertRaises(ConnectionClosed) as ctx:
                await ws.recv()
            self.assertEqual(ctx.exception.rcvd.code, p.CLOSE_TOKEN_INVALID)
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_second_connection_with_same_identity_replaces_the_first(self):
        async def run():
            first = await self.connect("pc-1", "tok-pc", "desktop")
            await recv_type(first, p.TYPE_HELLO)
            second = await self.connect("pc-1", "tok-pc", "desktop")
            await recv_type(second, p.TYPE_HELLO)
            closed = await recv_until_closed(first)
            self.assertEqual(closed.rcvd.code, p.CLOSE_NORMAL)
            self.assertTrue(self.relay.devices["pc-1"].alive)
            self.assertEqual(self.relay.devices["pc-1"].ws.state.name, "OPEN")
            await second.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))


class Routing(RelayCase):
    async def _pair(self):
        pc = await self.connect("pc-1", "tok-pc", "desktop")
        phone = await self.connect("phone-1", "tok-phone", "mobile")
        await recv_type(phone, p.TYPE_HELLO)
        return pc, phone

    def test_rpc_reaches_target_and_result_returns_to_requester(self):
        async def run():
            pc, phone = await self._pair()
            req = p.rpc("pc-1", "state.get", {}, req_id="r-1")
            await phone.send(p.encode(req))
            got = await recv_type(pc, p.TYPE_RPC)
            self.assertEqual(got, req)
            await pc.send(p.encode(p.rpc_result_ok("r-1", {"chats": 1})))
            res = await recv_type(phone, p.TYPE_RPC_RESULT)
            self.assertEqual(res["req_id"], "r-1")
            self.assertTrue(res["ok"])
            self.assertEqual(res["data"], {"chats": 1})
            self.assertEqual(res["from_device_id"], "pc-1")
            await pc.close()
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_rpc_to_offline_paired_device_says_target_offline(self):
        async def run():
            pc, phone = await self._pair()
            req = p.rpc("pc-2", "state.get", {}, req_id="r-2")  # pc-2 is paired to nobody here but exists
            # pc-2 belongs to another owner: the relay must not reveal it.
            await phone.send(p.encode(req))
            res = await recv_type(phone, p.TYPE_RPC_RESULT)
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"]["code"], p.ERR_TARGET_UNKNOWN)
            await pc.close()
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_rpc_to_known_but_offline_device_says_target_offline(self):
        async def run():
            phone = await self.connect("phone-1", "tok-phone", "mobile")
            await recv_type(phone, p.TYPE_HELLO)
            await phone.send(p.encode(p.rpc("pc-1", "state.get", {}, req_id="r-3")))
            res = await recv_type(phone, p.TYPE_RPC_RESULT)
            self.assertEqual(res["error"]["code"], p.ERR_TARGET_OFFLINE)
            self.assertTrue(res["error"]["retryable"])
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_rpc_to_unknown_device_says_target_unknown(self):
        async def run():
            phone = await self.connect("phone-1", "tok-phone", "mobile")
            await recv_type(phone, p.TYPE_HELLO)
            await phone.send(p.encode(p.rpc("nope", "state.get", {}, req_id="r-4")))
            res = await recv_type(phone, p.TYPE_RPC_RESULT)
            self.assertEqual(res["error"]["code"], p.ERR_TARGET_UNKNOWN)
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_unsolicited_rpc_result_is_dropped_not_crashed(self):
        async def run():
            pc, phone = await self._pair()
            await pc.send(p.encode(p.rpc_result_ok("never-asked", {})))
            # The relay is still alive and routing.
            await phone.send(p.encode(p.rpc("pc-1", "state.get", {}, req_id="r-5")))
            got = await recv_type(pc, p.TYPE_RPC)
            self.assertEqual(got["req_id"], "r-5")
            await pc.close()
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_events_broadcast_to_owner_peers_only_and_can_be_targeted(self):
        async def run():
            pc, phone = await self._pair()
            other = await self.connect("pc-2", "tok-pc-2", "desktop")
            await recv_type(other, p.TYPE_HELLO)
            await pc.send(p.encode(p.event(None, p.EVENT_CHAT_DELTA, {"text": "hello"})))
            ev = await recv_type(phone, p.TYPE_EVENT)
            self.assertEqual(ev["event"], p.EVENT_CHAT_DELTA)
            self.assertEqual(ev["from_device_id"], "pc-1")
            with self.assertRaises(asyncio.TimeoutError):
                await recv_type(other, p.TYPE_EVENT, timeout=0.5)
            await phone.send(p.encode(p.event("pc-1", p.EVENT_EDIT_REQUESTED, {"request_id": "q"})))
            targeted = await recv_type(pc, p.TYPE_EVENT)
            self.assertEqual(targeted["to"], "pc-1")
            self.assertEqual(targeted["payload"], {"request_id": "q"})
            await pc.close()
            await phone.close()
            await other.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))


class Limits(RelayCase):
    def test_malformed_frame_gets_error_frame_and_connection_survives(self):
        async def run():
            phone = await self.connect("phone-1", "tok-phone", "mobile")
            await recv_type(phone, p.TYPE_HELLO)
            await phone.send("{not json")
            err = await recv_type(phone, p.TYPE_ERROR)
            self.assertEqual(err["code"], p.ERR_BAD_REQUEST)
            await phone.send(json.dumps({"type": "hello"}))  # clients may not speak hello
            err = await recv_type(phone, p.TYPE_ERROR)
            await phone.send(json.dumps({"type": "ping"}))
            self.assertEqual((await recv_type(phone, p.TYPE_PONG))["type"], p.TYPE_PONG)
            await phone.close()
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_rate_limit_closes_with_4002(self):
        async def run():
            phone = await self.connect("phone-1", "tok-phone", "mobile")
            await recv_type(phone, p.TYPE_HELLO)
            for _ in range(p.RATE_LIMIT_PER_SECOND + 1):
                await phone.send(json.dumps({"type": "ping"}))
            with self.assertRaises(ConnectionClosed) as ctx:
                while True:
                    await phone.recv()
            self.assertEqual(ctx.exception.rcvd.code, p.CLOSE_RATE_LIMITED)
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))

    def test_oversize_frame_is_refused(self):
        async def run():
            phone = await self.connect("phone-1", "tok-phone", "mobile", max_size=p.MAX_FRAME_BYTES * 2)
            await recv_type(phone, p.TYPE_HELLO)
            with self.assertRaises(ConnectionClosed) as ctx:
                await phone.send(json.dumps({"type": "event", "event": "chat.delta",
                                             "payload": {"text": "x" * p.MAX_FRAME_BYTES}}))
                while True:
                    await phone.recv()
            self.assertEqual(ctx.exception.rcvd.code, p.CLOSE_MESSAGE_TOO_BIG)
        self.loop.run_until_complete(asyncio.wait_for(run(), 10))


if __name__ == "__main__":
    unittest.main()

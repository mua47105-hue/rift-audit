"""rift-sim-phone: the role=mobile end-to-end driver.

It does what the FocusCode phone does over the relay, and checks the two
promises the bridge makes:

* a prompt sent from the phone is answered by the real model through the
  bridge (the reply must echo a marker unique to this run), and
* resume exactly once: the same idempotency key sent twice — on one
  connection, or again after dropping the connection before the result
  arrived — produces exactly one engine run.

Exit 0 only when both hold. Prints one JSON summary line.

    RIFT_PHONE_TOKEN=... python3 -m rift.sim_phone --relay ws://127.0.0.1:8787 \
        --device-id phone-1 [--duplicate] [--offline-retry] [--json out.json]
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys
import time
import uuid
from urllib.parse import urlencode

from websockets.asyncio.client import connect

from . import protocol as p


class Phone:
    def __init__(self, relay: str, device_id: str, token: str, name: str = "rift-sim-phone") -> None:
        self.relay = relay
        self.device_id = device_id
        self.token = token
        self.name = name
        self.ws = None
        self.desktop: str | None = None
        self.events: list[dict] = []
        self.results: dict[str, asyncio.Future] = {}
        self._reader = None
        self.connected_at: float | None = None

    async def connect(self) -> None:
        query = urlencode({"role": p.ROLE_MOBILE, "device_id": self.device_id, "device_name": self.name, "token": self.token})
        self.ws = await connect(f"{self.relay}?{query}", max_size=p.MAX_FRAME_BYTES + 1)
        self.connected_at = time.monotonic()
        self._reader = asyncio.create_task(self._read())

    async def _read(self) -> None:
        """The only reader on the socket: results go to their waiter, the rest to the log."""
        try:
            async for raw in self.ws:
                msg = json.loads(raw)
                kind = msg.get("type")
                if kind == p.TYPE_HELLO:
                    for peer in msg.get("peers", []):
                        if peer.get("role") == p.ROLE_DESKTOP and self.desktop is None:
                            self.desktop = peer["device_id"]
                elif kind == p.TYPE_PRESENCE:
                    for dev in msg.get("devices", []):
                        if dev.get("role") == p.ROLE_DESKTOP:
                            self.desktop = dev["device_id"]
                elif kind == p.TYPE_RPC_RESULT:
                    waiter = self.results.pop(msg.get("req_id"), None)
                    if waiter is not None and not waiter.done():
                        waiter.set_result(msg)
                elif kind in (p.TYPE_EVENT, p.TYPE_ERROR):
                    self.events.append({**msg, "_t": time.monotonic()})
        except Exception:
            pass
        finally:
            for waiter in self.results.values():
                if not waiter.done():
                    waiter.set_exception(ConnectionError("relay connection closed"))
            self.results.clear()

    async def close(self) -> None:
        if self._reader:
            self._reader.cancel()
        if self.ws is not None:
            try:
                await self.ws.close()
            except Exception:
                pass

    async def wait_for_desktop(self, timeout: float = 10.0) -> str:
        deadline = time.monotonic() + timeout
        while self.desktop is None:
            if time.monotonic() > deadline:
                raise TimeoutError("no desktop peer appeared on the relay")
            await asyncio.sleep(0.05)
        return self.desktop

    async def ensure_connected(self, attempts: int = 8) -> None:
        """Reconnect with the observed backoff when the relay went away."""
        if self.ws is not None and self.ws.state.name == "OPEN":
            return
        for attempt in range(1, attempts + 1):
            try:
                await self.connect()
                return
            except (OSError, asyncio.TimeoutError):
                if attempt == attempts:
                    raise
                await asyncio.sleep(p.reconnect_delay(attempt - 1))

    async def rpc(self, action: str, payload: dict | None = None, req_id: str | None = None, timeout: float = p.RPC_TIMEOUT_S, attempts: int = 6):
        # A request that was in flight when the relay bounced is sent again
        # with the same req_id (and, for chat.send, the same idempotency key).
        last: Exception | None = None
        for attempt in range(1, attempts + 1):
            try:
                await self.ensure_connected()
                res = await self._rpc_once(action, payload, req_id, timeout)
                err = res.get("error") if isinstance(res, dict) and not res.get("ok") else None
                if err and err.get("retryable") and attempt < attempts:
                    # target_offline / rate_limited / timeout / internal: the
                    # same request again after the backoff, same req_id.
                    last = RuntimeError(f"{action}: {err.get('code')}")
                    await asyncio.sleep(p.reconnect_delay(attempt - 1))
                    continue
                return res
            except (ConnectionError, OSError, asyncio.TimeoutError) as exc:
                last = exc
                self._drop()
                await asyncio.sleep(p.reconnect_delay(attempt - 1))
        raise ConnectionError(f"{action}: relay unreachable after {attempts} attempts ({last})")

    def _drop(self) -> None:
        if self._reader:
            self._reader.cancel()
        self.ws = None

    async def _rpc_once(self, action: str, payload: dict | None, req_id: str | None, timeout: float):
        req = p.rpc(self.desktop, action, payload or {}, req_id=req_id)
        waiter = asyncio.get_running_loop().create_future()
        self.results[req["req_id"]] = waiter
        try:
            await self.ws.send(p.encode(req))
            return await asyncio.wait_for(waiter, timeout)
        finally:
            self.results.pop(req["req_id"], None)

    async def send_and_drop(self, action: str, payload: dict) -> None:
        """Fire the request and close before the result can be read."""
        await self.ws.send(p.encode(p.rpc(self.desktop, action, payload)))
        await self.ws.close()
        self._reader.cancel()


async def run_turn(phone: Phone, chat_id: str, text: str, key: str, max_wait: float) -> tuple[dict, dict, dict]:
    t_send = time.monotonic()
    res = await phone.rpc("chat.send", {"chat_id": chat_id, "text": text, "idempotency_key": key})
    t_result = time.monotonic()
    if not res.get("ok"):
        raise RuntimeError(f"chat.send failed: {res.get('error')}")
    # The turn may have started (even finished) before the result was read;
    # the event log is authoritative, the result only proves delivery.
    deadline = time.monotonic() + max_wait
    while True:
        done = [e for e in phone.events if e.get("event") == p.EVENT_AGENT_STATUS
                and (e.get("payload") or {}).get("chat_id") == chat_id and (e.get("payload") or {}).get("busy") is False
                and e["_t"] >= t_send - 0.5]
        if done:
            break
        if time.monotonic() > deadline:
            raise TimeoutError(f"turn did not finish within {max_wait}s")
        await asyncio.sleep(0.2)
    chat = await phone.rpc("chat.select", {"chat_id": chat_id})
    if not chat.get("ok"):
        raise RuntimeError(f"chat.select failed: {chat.get('error')}")
    timing = {"send_to_result_s": round(t_result - t_send, 3), "send_to_done_s": round(time.monotonic() - t_send, 3)}
    return res["data"], chat["data"], timing


async def run(args) -> int:
    token = os.environ.get(args.token_env, "")
    if not token:
        print(json.dumps({"ok": False, "error": f"{args.token_env} is not set"}))
        return 2
    marker = f"RIFT-E2E-{uuid.uuid4().hex[:8]}"
    text = args.prompt.replace("{marker}", marker) if "{marker}" in args.prompt else f"{args.prompt} {marker}"
    report: dict = {"ok": False, "marker": marker, "relay": args.relay, "checks": {}}
    t0 = time.monotonic()
    phone = Phone(args.relay, args.device_id, token)
    await phone.connect()
    report["checks"]["desktop_seen"] = bool(await phone.wait_for_desktop())
    state = await phone.rpc("state.get")
    report["state_ok"] = bool(state.get("ok"))
    report["roots"] = (state.get("data") or {}).get("roots")
    new = await phone.rpc("chat.new", {"title": f"rift e2e {marker}"})
    if not new.get("ok"):
        report["error"] = f"chat.new failed: {new.get('error')}"
        await phone.close()
        print(json.dumps(report))
        return 1
    chat_id = new["data"]["chat_id"]
    report["chat_id"] = chat_id
    if args.bounce_wait:
        await asyncio.sleep(args.bounce_wait)
    run_id = f"run-{marker}"
    key = p.idempotency_key(run_id, 0)

    if args.offline_retry:
        # Drop the connection right after sending; the bridge may or may not
        # have seen the frame. Either way the retry must not start a second run.
        await phone.send_and_drop("chat.send", {"chat_id": chat_id, "text": text, "idempotency_key": key})
        await asyncio.sleep(args.drop_seconds)
        phone = Phone(args.relay, args.device_id, token)
        await phone.connect()
        await phone.wait_for_desktop()
    data, chat, timing = await run_turn(phone, chat_id, text, key, args.max_wait)
    report["checks"]["first_result_prompt_count"] = data.get("prompt_count")
    report["checks"]["first_result_duplicate"] = bool(data.get("duplicate"))

    if args.duplicate:
        again = await phone.rpc("chat.send", {"chat_id": chat_id, "text": text, "idempotency_key": key})
        report["checks"]["retry_ok"] = bool(again.get("ok"))
        report["checks"]["retry_duplicate"] = bool((again.get("data") or {}).get("duplicate"))
        report["checks"]["retry_prompt_count"] = (again.get("data") or {}).get("prompt_count")

    deltas = [e for e in phone.events if e.get("event") == p.EVENT_CHAT_DELTA and (e.get("payload") or {}).get("chat_id") == chat_id]
    statuses = [e for e in phone.events if e.get("event") == p.EVENT_AGENT_STATUS and (e.get("payload") or {}).get("chat_id") == chat_id]
    users = [m for m in chat.get("messages", []) if m.get("role") == "user"]
    assistants = [m for m in chat.get("messages", []) if m.get("role") == "assistant"]
    final_text = assistants[-1]["text"] if assistants else ""
    quota = await phone.rpc("quota.get")
    edits = await phone.rpc("edit.list", {"chat_id": chat_id})
    report.update({
        "final_text": final_text[:300],
        "text_deltas": sum(1 for e in deltas if e["payload"].get("kind") == "text"),
        "reasoning_deltas": sum(1 for e in deltas if e["payload"].get("kind") == "reasoning"),
        "tool_events": sum(1 for e in deltas if str(e["payload"].get("kind")).startswith("tool.")),
        "terminal_events": [e["payload"].get("kind") for e in statuses if e["payload"].get("busy") is False],
        "user_messages": len(users),
        "assistant_messages": len(assistants),
        "timing": timing,
        "total_s": round(time.monotonic() - t0, 2),
        "quota": (quota.get("data") if quota.get("ok") else {"error": quota.get("error")}),
        "edit_requests": ((edits.get("data") or {}).get("requests") if edits.get("ok") else None),
    })
    checks = report["checks"]
    checks["marker_echoed"] = marker in final_text
    checks["exactly_one_run"] = (data.get("prompt_count") == 1 and len(users) == 1 and len(assistants) == 1)
    if args.duplicate or args.offline_retry:
        last_count = checks.get("retry_prompt_count", checks["first_result_prompt_count"])
        checks["exactly_one_run"] = bool(checks["exactly_one_run"] and last_count == 1)
    report["ok"] = bool(checks["marker_echoed"] and checks["exactly_one_run"] and checks["desktop_seen"])
    await phone.close()
    print(json.dumps(report))
    if args.json:
        with open(args.json, "w", encoding="utf-8") as handle:
            json.dump(report, handle, indent=1)
    return 0 if report["ok"] else 1


def main() -> None:
    ap = argparse.ArgumentParser(prog="python3 -m rift.sim_phone")
    ap.add_argument("--relay", required=True)
    ap.add_argument("--device-id", default="phone-1")
    ap.add_argument("--token-env", default="RIFT_PHONE_TOKEN")
    ap.add_argument("--prompt", default="Reply with exactly this marker and nothing else:")
    ap.add_argument("--duplicate", action="store_true", help="resend the same key on the same connection")
    ap.add_argument("--offline-retry", action="store_true", help="drop the connection after sending, reconnect, resend")
    ap.add_argument("--drop-seconds", type=float, default=2.0)
    ap.add_argument("--max-wait", type=float, default=180.0)
    ap.add_argument("--bounce-wait", type=float, default=0.0, help="sleep this long after chat.new (a relay bounce happens in here)")
    ap.add_argument("--json", dest="json", default=None)
    args = ap.parse_args()
    try:
        code = asyncio.run(run(args))
    except Exception as exc:  # the driver reports, it never tracebacks into CI logs
        print(json.dumps({"ok": False, "error": f"{type(exc).__name__}: {exc}"}))
        code = 1
    raise SystemExit(code)


if __name__ == "__main__":
    main()

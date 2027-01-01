"""rift-relay: the durable fixed point between phones and bridges.

One asyncio WebSocket server. Devices authenticate with a per-device token,
register under an owner, and then talk only to devices of the same owner
(that pairing rule is what "paired devices" means in v1). The relay routes
rpc frames to their target, rpc_result frames back to the requester, and
fans events out to the owner's other devices. It enforces the observed
limits server-side: 2 MB frames, 60 messages per rolling second, close
codes 4001 (bad token) and 4003 (expired or banned).

Secrets never reach the log: the token is read from the query string and
dropped; log lines carry device ids and counts only.
"""

from __future__ import annotations

import argparse
import hmac
import json
import logging
import os
import sys
import time
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import parse_qs, urlparse

from websockets.asyncio.server import Server, ServerConnection, serve
from websockets.exceptions import ConnectionClosed

from . import protocol as p

log = logging.getLogger("rift.relay")

RELAY_VERSION = "0.1.0"


@dataclass
class Credential:
    token: str
    owner: str
    role: str


def load_credentials(raw: str) -> dict[str, Credential]:
    """Parse the tokens file/env: {"device": {"token","owner","role"}}."""
    data = json.loads(raw)
    out: dict[str, Credential] = {}
    for device_id, item in data.items():
        role = item.get("role", p.ROLE_MOBILE)
        if role not in p.ROLES:
            raise ValueError(f"device {device_id} has unknown role {role!r}")
        out[device_id] = Credential(token=item["token"], owner=item["owner"], role=role)
    return out


@dataclass
class Device:
    device_id: str
    owner: str
    role: str
    name: str
    ws: ServerConnection
    caps: dict[str, Any] = field(default_factory=dict)
    connected_at: float = field(default_factory=time.time)
    limiter: p.RateLimiter = field(default_factory=p.RateLimiter)
    alive: bool = True

    def public(self) -> dict[str, Any]:
        return {
            "device_id": self.device_id,
            "role": self.role,
            "name": self.name,
            "online": True,
            "caps": self.caps,
        }


class Relay:
    def __init__(self, credentials: dict[str, Credential], relay_version: str = RELAY_VERSION) -> None:
        self.credentials = credentials
        self.relay_version = relay_version
        self.devices: dict[str, Device] = {}
        # req_id -> requester device id, so rpc_result finds its way back.
        self.pending: dict[str, str] = {}
        self.server: Server | None = None

    # -- lifecycle -----------------------------------------------------------

    async def start(self, host: str = "127.0.0.1", port: int = 0) -> int:
        self.server = await serve(self._handle, host, port, max_size=p.MAX_FRAME_BYTES + 1)
        sock = self.server.sockets[0]
        return sock.getsockname()[1]

    async def stop(self) -> None:
        if self.server is not None:
            self.server.close()
            await self.server.wait_closed()
            self.server = None

    # -- connection handling ---------------------------------------------------

    async def _handle(self, ws: ServerConnection) -> None:
        query = parse_qs(urlparse(ws.request.path).query)
        device_id = (query.get("device_id") or [""])[0]
        token = (query.get("token") or [""])[0]
        name = (query.get("device_name") or (query.get("name") or [""])) [0]
        role = (query.get("role") or [""])[0]
        cred = self.credentials.get(device_id)
        if cred is None or not hmac.compare_digest(cred.token, token):
            await ws.close(code=p.CLOSE_TOKEN_INVALID, reason="token_invalid")
            return
        if role and role != cred.role:
            await ws.close(code=p.CLOSE_TOKEN_INVALID, reason="role_mismatch")
            return
        if device_id in self.devices:
            # A second connection with the same identity replaces the first.
            old = self.devices.pop(device_id)
            old.alive = False
            try:
                await old.ws.close(code=p.CLOSE_NORMAL, reason="replaced")
            except Exception:
                pass
        device = Device(device_id=device_id, owner=cred.owner, role=cred.role, name=name, ws=ws)
        self.devices[device_id] = device
        log.info(json.dumps({"event": "device_connected", "device": device_id, "role": cred.role}))
        try:
            await ws.send(p.encode(p.hello(self.relay_version, self._peers(device), device.caps)))
            await self._broadcast_presence(device.owner)
            async for raw in ws:
                await self._on_frame(device, raw)
        except ConnectionClosed as exc:
            log.info(json.dumps({"event": "device_disconnected", "device": device_id, "code": exc.rcvd.code if exc.rcvd else None}))
        except Exception as exc:  # a bug in handling must not take the relay down
            log.exception(json.dumps({"event": "handler_error", "device": device_id, "error": str(exc)}))
            try:
                await ws.close(code=p.CLOSE_INTERNAL, reason="internal")
            except Exception:
                pass
        finally:
            if self.devices.get(device_id) is device:
                del self.devices[device_id]
            self.pending = {k: v for k, v in self.pending.items() if v != device_id}
            await self._broadcast_presence(cred.owner)

    async def _on_frame(self, device: Device, raw: str | bytes) -> None:
        if not device.limiter.allow():
            await device.ws.close(code=p.CLOSE_RATE_LIMITED, reason="rate_limited")
            return
        try:
            msg = p.decode(raw)
        except p.FrameTooLarge:
            await device.ws.close(code=p.CLOSE_MESSAGE_TOO_BIG, reason="msg_too_large")
            return
        except p.ProtocolError as exc:
            await device.ws.send(p.encode(p.error(p.ERR_BAD_REQUEST, str(exc))))
            return
        kind = msg["type"]
        if kind == p.TYPE_PING:
            await device.ws.send(p.encode({"type": p.TYPE_PONG}))
        elif kind == p.TYPE_PONG:
            device.alive = True
        elif kind == p.TYPE_RPC:
            await self._route_rpc(device, msg)
        elif kind == p.TYPE_RPC_RESULT:
            await self._route_result(device, msg)
        elif kind == p.TYPE_EVENT:
            await self._route_event(device, msg)
        else:
            await device.ws.send(p.encode(p.error(p.ERR_BAD_REQUEST, f"{kind} is not accepted from clients")))

    async def _route_rpc(self, sender: Device, msg: dict[str, Any]) -> None:
        target_id = msg["target_device_id"]
        target = self.devices.get(target_id)
        if target is None or target.owner != sender.owner:
            # Unknown or unpaired: tell the requester, never forward.
            code = p.ERR_TARGET_UNKNOWN if target_id not in self.credentials else p.ERR_TARGET_OFFLINE
            if target_id in self.credentials and self.credentials[target_id].owner != sender.owner:
                code = p.ERR_TARGET_UNKNOWN
            await sender.ws.send(p.encode(p.rpc_result_err(msg["req_id"], code, f"{target_id} is not reachable")))
            return
        self.pending[msg["req_id"]] = sender.device_id
        await target.ws.send(p.encode(msg))

    async def _route_result(self, sender: Device, msg: dict[str, Any]) -> None:
        requester_id = self.pending.pop(msg["req_id"], None)
        requester = self.devices.get(requester_id) if requester_id else None
        if requester is None:
            # Nobody is waiting (requester left, or a duplicate result): drop it.
            return
        msg["from_device_id"] = sender.device_id
        await requester.ws.send(p.encode(msg))

    async def _route_event(self, sender: Device, msg: dict[str, Any]) -> None:
        msg["from_device_id"] = sender.device_id
        to = msg.get("to")
        text = p.encode(msg)
        if to:
            target = self.devices.get(to)
            if target is not None and target.owner == sender.owner:
                await target.ws.send(text)
            return
        for other in self.devices.values():
            if other.owner == sender.owner and other.device_id != sender.device_id:
                await other.ws.send(text)

    def _peers(self, device: Device) -> list[dict[str, Any]]:
        return [d.public() for d in self.devices.values() if d.owner == device.owner and d.device_id != device.device_id]

    async def _broadcast_presence(self, owner: str) -> None:
        frame = p.encode(p.presence([d.public() for d in self.devices.values() if d.owner == owner]))
        for d in list(self.devices.values()):
            if d.owner == owner:
                try:
                    await d.ws.send(frame)
                except ConnectionClosed:
                    pass


def credentials_from_env() -> dict[str, Credential]:
    raw = os.environ.get("RIFT_TOKENS") or ""
    path = os.environ.get("RIFT_TOKENS_FILE")
    if not raw and path:
        with open(path, encoding="utf-8") as handle:
            raw = handle.read()
    if not raw:
        raise SystemExit("rift-relay: set RIFT_TOKENS (JSON) or RIFT_TOKENS_FILE; refusing to run without credentials")
    return load_credentials(raw)


async def _amain(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m rift.relay")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8787)
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args(argv)
    logging.basicConfig(level=getattr(logging, args.log_level), format="%(message)s", stream=sys.stdout)
    relay = Relay(credentials_from_env())
    port = await relay.start(args.host, args.port)
    log.info(json.dumps({"event": "relay_listening", "host": args.host, "port": port, "version": RELAY_VERSION}))
    try:
        await asyncio_forever()
    finally:
        await relay.stop()
    return 0


async def asyncio_forever() -> None:
    import asyncio

    await asyncio.Event().wait()


def main() -> None:
    import asyncio

    raise SystemExit(asyncio.run(_amain()))


if __name__ == "__main__":
    main()

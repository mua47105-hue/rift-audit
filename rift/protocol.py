"""rift-protocol: the wire format between phone, relay and bridge.

The envelope is the one observed in the FocusCode client (reverse-engineered,
see BRIEF.md section 2.1): JSON text frames over one WebSocket, role-addressed
RPC with a request id, push events, presence, and a ping/pong keepalive. This
module is the single source of truth for both sides; the relay and the bridge
import nothing else to speak.

Every hard limit the observed client enforced is a constant here so the relay
can enforce it server-side too.
"""

from __future__ import annotations

import json
import time
import uuid
from dataclasses import dataclass, field
from typing import Any

PROTOCOL_VERSION = 1

MAX_FRAME_BYTES = 2 * 1024 * 1024
RATE_LIMIT_PER_SECOND = 60
RPC_TIMEOUT_S = 30.0
PING_INTERVAL_S = 30.0
RECONNECT_BASE_S = 1.5
RECONNECT_MAX_S = 30.0

TYPE_RPC = "rpc"
TYPE_RPC_RESULT = "rpc_result"
TYPE_EVENT = "event"
TYPE_PRESENCE = "presence"
TYPE_HELLO = "hello"
TYPE_PING = "ping"
TYPE_PONG = "pong"
TYPE_ERROR = "error"
TYPES = frozenset({TYPE_RPC, TYPE_RPC_RESULT, TYPE_EVENT, TYPE_PRESENCE, TYPE_HELLO, TYPE_PING, TYPE_PONG, TYPE_ERROR})

ROLE_DESKTOP = "desktop"
ROLE_MOBILE = "mobile"
ROLES = frozenset({ROLE_DESKTOP, ROLE_MOBILE})

# Actions the observed client sends, plus the RIFT additions marked in BRIEF.md.
ACTIONS_OBSERVED = frozenset({
    "state.get",
    "chat.new",
    "chat.select",
    "chat.send",
    "chat.stop",
    "chat.rewind",
    "workspace.files",
    "workspace.read",
    "edit.apply",
})
ACTIONS_RIFT = frozenset({
    "edit.list",
    "devices.revoke",
    "quota.get",
    "session.snapshot",
    "session.restore",
    "terminal.attach",
})
ACTIONS = ACTIONS_OBSERVED | ACTIONS_RIFT

EVENT_CHAT_DELTA = "chat.delta"
EVENT_EDIT_REQUESTED = "edit.requested"
EVENT_QUOTA_STATE = "quota.state"
EVENT_AGENT_STATUS = "agent.status"

ERR_TOKEN_INVALID = "token_invalid"
ERR_ACCESS_EXPIRED = "access_expired"
ERR_ACCOUNT_BANNED = "account_banned"
ERR_TARGET_OFFLINE = "target_offline"
ERR_TARGET_UNKNOWN = "target_unknown"
ERR_UNKNOWN_ACTION = "unknown_action"
ERR_RATE_LIMITED = "rate_limited"
ERR_MSG_TOO_LARGE = "msg_too_large"
ERR_TIMEOUT = "timeout"
ERR_BAD_REQUEST = "bad_request"
ERR_INTERNAL = "internal"
ERR_UNSUPPORTED = "unsupported"
ERRORS = frozenset({
    ERR_TOKEN_INVALID, ERR_ACCESS_EXPIRED, ERR_ACCOUNT_BANNED, ERR_TARGET_OFFLINE,
    ERR_TARGET_UNKNOWN, ERR_UNKNOWN_ACTION, ERR_RATE_LIMITED, ERR_MSG_TOO_LARGE,
    ERR_TIMEOUT, ERR_BAD_REQUEST, ERR_INTERNAL, ERR_UNSUPPORTED,
})
RETRYABLE = frozenset({ERR_TARGET_OFFLINE, ERR_RATE_LIMITED, ERR_TIMEOUT, ERR_INTERNAL})

# WebSocket close codes. 4001 and 4003 match the observed client's handling.
CLOSE_NORMAL = 1000
CLOSE_PROTOCOL_ERROR = 1002
CLOSE_POLICY = 1008
CLOSE_MESSAGE_TOO_BIG = 1009
CLOSE_INTERNAL = 1011
CLOSE_TOKEN_INVALID = 4001
CLOSE_RATE_LIMITED = 4002
CLOSE_ACCESS_EXPIRED = 4003


class ProtocolError(Exception):
    """A frame that does not satisfy the envelope."""


class FrameTooLarge(ProtocolError):
    pass


def _json(msg: dict[str, Any]) -> str:
    return json.dumps(msg, separators=(",", ":"), ensure_ascii=False)


def rpc(target: str, action: str, payload: dict[str, Any] | None = None, req_id: str | None = None) -> dict[str, Any]:
    if action not in ACTIONS:
        raise ProtocolError(f"unknown action {action!r}")
    return {
        "type": TYPE_RPC,
        "req_id": req_id or str(uuid.uuid4()),
        "target_device_id": target,
        "action": action,
        "payload": payload or {},
    }


def rpc_result_ok(req_id: str, data: Any) -> dict[str, Any]:
    return {"type": TYPE_RPC_RESULT, "req_id": req_id, "ok": True, "data": data}


def rpc_result_err(req_id: str, code: str, message: str = "") -> dict[str, Any]:
    if code not in ERRORS:
        raise ProtocolError(f"unknown error code {code!r}")
    return {
        "type": TYPE_RPC_RESULT,
        "req_id": req_id,
        "ok": False,
        "error": {"code": code, "message": message, "retryable": code in RETRYABLE},
    }


def event(to: str | None, name: str, payload: dict[str, Any]) -> dict[str, Any]:
    msg: dict[str, Any] = {"type": TYPE_EVENT, "event": name, "payload": payload}
    if to:
        msg["to"] = to
    return msg


def presence(devices: list[dict[str, Any]]) -> dict[str, Any]:
    return {"type": TYPE_PRESENCE, "devices": devices}


def hello(relay_version: str, peers: list[dict[str, Any]], caps: dict[str, Any] | None = None) -> dict[str, Any]:
    return {"type": TYPE_HELLO, "protocol": PROTOCOL_VERSION, "relay_version": relay_version, "peers": peers, "caps": caps or {}}


def error(code: str, message: str, retry_after: float | None = None) -> dict[str, Any]:
    msg: dict[str, Any] = {"type": TYPE_ERROR, "code": code, "message": message}
    if retry_after is not None:
        msg["retry_after"] = retry_after
    return msg


def encode(msg: dict[str, Any]) -> str:
    """Serialise a frame, refusing anything over the wire cap."""
    text = _json(msg)
    if len(text.encode("utf-8")) > MAX_FRAME_BYTES:
        raise FrameTooLarge(f"frame is {len(text.encode('utf-8'))} bytes, cap is {MAX_FRAME_BYTES}")
    return text


def decode(text: str | bytes) -> dict[str, Any]:
    """Parse and minimally validate an inbound frame."""
    if isinstance(text, bytes):
        text = text.decode("utf-8", errors="strict")
    if len(text.encode("utf-8")) > MAX_FRAME_BYTES:
        raise FrameTooLarge("inbound frame over cap")
    try:
        msg = json.loads(text)
    except (ValueError, TypeError) as exc:
        raise ProtocolError(f"not JSON: {exc}") from exc
    if not isinstance(msg, dict) or msg.get("type") not in TYPES:
        raise ProtocolError("frame has no known type")
    kind = msg["type"]
    if kind == TYPE_RPC:
        for key in ("req_id", "target_device_id", "action"):
            if not isinstance(msg.get(key), str) or not msg[key]:
                raise ProtocolError(f"rpc frame missing {key}")
        if msg["action"] not in ACTIONS:
            raise ProtocolError(f"unknown action {msg['action']!r}")
        if "payload" in msg and not isinstance(msg["payload"], dict):
            raise ProtocolError("payload must be an object")
    elif kind == TYPE_RPC_RESULT:
        if not isinstance(msg.get("req_id"), str) or not isinstance(msg.get("ok"), bool):
            raise ProtocolError("rpc_result needs req_id and ok")
        if msg["ok"] and "data" not in msg:
            raise ProtocolError("successful rpc_result needs data")
        if not msg["ok"]:
            err = msg.get("error")
            if not isinstance(err, dict) or err.get("code") not in ERRORS:
                raise ProtocolError("failed rpc_result needs a known error code")
    elif kind == TYPE_EVENT:
        if not isinstance(msg.get("event"), str) or not isinstance(msg.get("payload"), dict):
            raise ProtocolError("event needs event name and payload object")
    return msg


def reconnect_delay(failures: int) -> float:
    """min(30 s, 1.5 s * 2^failures) — the observed backoff."""
    return min(RECONNECT_MAX_S, RECONNECT_BASE_S * (2 ** max(0, failures)))


class RateLimiter:
    """Rolling one-second window of at most `limit` messages (observed: 60)."""

    def __init__(self, limit: int = RATE_LIMIT_PER_SECOND, window_s: float = 1.0) -> None:
        self.limit = limit
        self.window_s = window_s
        self.sent: list[float] = []

    def allow(self, now: float | None = None) -> bool:
        now = time.monotonic() if now is None else now
        cutoff = now - self.window_s
        self.sent = [t for t in self.sent if t > cutoff]
        if len(self.sent) >= self.limit:
            return False
        self.sent.append(now)
        return True


@dataclass
class IdempotencyStore:
    """Resume-exactly-once: a (run, unit) key is claimed at most once.

    The bridge claims a key before it asks the engine to run a turn. A phone
    that retries after a reconnect sends the same key; the second claim fails
    and the bridge answers from the recorded result instead of running twice.
    """

    results: dict[str, Any] = field(default_factory=dict)

    def claim(self, key: str) -> bool:
        if key in self.results:
            return False
        self.results[key] = None
        return True

    def complete(self, key: str, result: Any) -> None:
        self.results[key] = result

    def result(self, key: str) -> Any:
        return self.results.get(key)

    def forget(self, key: str) -> None:
        self.results.pop(key, None)


def idempotency_key(run_id: str, message_index: int) -> str:
    return f"{run_id}:{int(message_index)}"


# Golden fixtures: the bytes both sides must agree on. A change here is a
# protocol change and must bump PROTOCOL_VERSION.
GOLDEN: list[tuple[dict[str, Any], str]] = [
    (
        rpc("pc-1", "chat.send", {"chat_id": "c1", "text": "hi"}, req_id="r1"),
        '{"type":"rpc","req_id":"r1","target_device_id":"pc-1","action":"chat.send","payload":{"chat_id":"c1","text":"hi"}}',
    ),
    (
        rpc_result_ok("r1", {"ok": True}),
        '{"type":"rpc_result","req_id":"r1","ok":true,"data":{"ok":true}}',
    ),
    (
        rpc_result_err("r1", ERR_TARGET_OFFLINE, "PC is offline"),
        '{"type":"rpc_result","req_id":"r1","ok":false,"error":{"code":"target_offline","message":"PC is offline","retryable":true}}',
    ),
    (
        event("phone-1", EVENT_CHAT_DELTA, {"chat_id": "c1", "busy": True}),
        '{"type":"event","event":"chat.delta","payload":{"chat_id":"c1","busy":true},"to":"phone-1"}',
    ),
    (
        presence([{"device_id": "pc-1", "role": "desktop", "online": True}]),
        '{"type":"presence","devices":[{"device_id":"pc-1","role":"desktop","online":true}]}',
    ),
    ({"type": "ping"}, '{"type":"ping"}'),
]

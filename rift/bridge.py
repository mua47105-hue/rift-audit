"""rift-bridge: the role=desktop peer that gives a phone the engine.

The bridge attaches to the opencode engine service the Wazi app runs
(service.json discovery, the same attached semantics the template's scripts
use) and exposes it over the relay with the action set the FocusCode client
speaks: state.get, chat.*, workspace.*, edit.*, plus quota.get for the quota
engine's state.

Everything here was verified against the engine the Wazi 3.0.0 app ships
(opencode v3.0.0, see docs/runtime-provenance.md):

* auth is HTTP Basic, username "opencode", password from service.json;
* every JSON response is wrapped as {"data": ...} (sometimes + "location");
* the directory is not a header: sessions carry their own location,
  GET /api/session?directory= filters, and location[directory] is a query
  parameter where one is accepted;
* a prompt has an explicit delivery: "queue" waits for the running turn,
  "steer" injects into it;
* revert is two steps: POST .../revert/stage {messageID} then .../commit;
* a permission reply is "once" | "always" | "reject";
* the event stream is SSE with the envelope {id, type, data} and
  ": heartbeat" comment lines; a run ends with session.execution.{succeeded,
  failed,interrupted}.

Two invariants are load-bearing:

* Resume exactly once. Every chat.send carries an idempotency key. The key
  is claimed before the engine is asked to run; a phone retrying after a
  reconnect gets the recorded result back instead of a second run. The
  store is persisted, so a restarted bridge behaves the same way.
* Approvals are real. When the engine raises a permission request, the
  bridge pushes edit.requested to the phones and only replies to the engine
  when a phone sends edit.apply.

Secrets never leave this process: the engine password and the relay token
are read from disk/env and never logged or forwarded.
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import logging
import os
import re
import sys
import time
from pathlib import Path
from typing import Any
from urllib.parse import quote, urlencode

import aiohttp
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed

from . import protocol as p

log = logging.getLogger("rift.bridge")

DEFAULT_SERVICE_JSON = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / "opencode" / "service.json"
DEFAULT_STATE_FILE = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "rift" / "bridge-state.json"
MAX_READ_BYTES = 256 * 1024
DELTA_TEXT_CAP = 2000
ENGINE_BACKOFF_MAX_S = 30.0

# The provider's own free-tier wall messages. This mirrors the STRONG half of
# the pattern table in .github/scripts/factory_common.sh; a run that fails with
# one of these is out of quota, not broken, and is healed rather than retried.
FREE_LIMIT_RE = re.compile(
    r"free usage limit|provider\.free-limit|FreeUsageLimitError|free usage reached|usage limit reached"
    r"|daily free limit|free limit reached|quota exhaust", re.I)
# The command that rotates + bounces + probes the app. Set it to something like
#   cd /path/to/rift && bash .github/scripts/start_wazi_app.sh heal
HEAL_CMD_ENV = "RIFT_HEAL_CMD"
HEAL_TIMEOUT_S = 1200.0
# A heal that does not help must not repeat forever: at most this many per hour.
HEAL_MAX_PER_HOUR = 3


def _redact(obj: Any) -> Any:
    """Drop anything that looks like a credential before it is logged."""
    if isinstance(obj, dict):
        return {k: ("<redacted>" if any(s in k.lower() for s in ("password", "token", "secret", "authorization")) else _redact(v)) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_redact(v) for v in obj]
    return obj


# ---------------------------------------------------------------- engine


class EngineError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


class Engine:
    """HTTP client for one opencode v3 engine service."""

    def __init__(self, url: str, password: str, http: aiohttp.ClientSession) -> None:
        self.url = url.rstrip("/")
        self.auth = aiohttp.BasicAuth("opencode", password)
        self.http = http

    @classmethod
    def from_service_json(cls, path: Path, http: aiohttp.ClientSession) -> "Engine":
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        return cls(data["url"], data["password"], http)

    async def _call(self, method: str, path: str, body: dict[str, Any] | None = None, params: dict[str, str] | None = None, timeout: float = 30.0) -> Any:
        try:
            async with self.http.request(method, self.url + path, json=body, auth=self.auth, params=params,
                                         timeout=aiohttp.ClientTimeout(total=timeout)) as resp:
                text = await resp.text()
                if resp.status >= 400:
                    raise EngineError(f"engine_http_{resp.status}", text[:300])
                payload = json.loads(text) if text else None
        except aiohttp.ClientError as exc:
            raise EngineError("engine_unreachable", str(exc)) from exc
        except asyncio.TimeoutError as exc:
            raise EngineError("engine_timeout", path) from exc
        except ValueError as exc:
            raise EngineError("engine_bad_json", path) from exc
        # v3 wraps every JSON response as {"data": ...}; a few add "location"
        # or a pagination "cursor" beside it.
        if isinstance(payload, dict) and "data" in payload and not (set(payload) - {"data", "location", "cursor"}):
            return payload["data"]
        return payload

    def _loc(self, directory: str) -> dict[str, str]:
        return {"location[directory]": directory}

    async def info(self) -> Any:
        return await self._call("GET", "/api/info")

    async def sessions(self, directory: str) -> list[dict[str, Any]]:
        data = await self._call("GET", "/api/session", params={"directory": directory})
        return data if isinstance(data, list) else []

    async def create_session(self, title: str, directory: str) -> dict[str, Any]:
        return await self._call("POST", "/api/session", {"title": title, "location": {"directory": directory}})

    async def session(self, session_id: str) -> dict[str, Any]:
        return await self._call("GET", f"/api/session/{session_id}")

    async def messages(self, session_id: str) -> list[dict[str, Any]]:
        data = await self._call("GET", f"/api/session/{session_id}/message")
        return data if isinstance(data, list) else []

    async def prompt(self, session_id: str, text: str, delivery: str = "queue") -> Any:
        """Admit one input. `queue` waits for the running turn; `steer` injects into it."""
        return await self._call("POST", f"/api/session/{session_id}/prompt", {"text": text, "delivery": delivery}, timeout=60.0)

    async def interrupt(self, session_id: str) -> Any:
        return await self._call("POST", f"/api/session/{session_id}/interrupt")

    async def revert(self, session_id: str, message_id: str, files: bool = False) -> Any:
        """Stage a revert to a message, then commit it (the engine's two-step model)."""
        await self._call("POST", f"/api/session/{session_id}/revert/stage", {"messageID": message_id, "files": files})
        return await self._call("POST", f"/api/session/{session_id}/revert/commit")

    async def permissions(self, session_id: str) -> list[dict[str, Any]]:
        data = await self._call("GET", f"/api/session/{session_id}/permission")
        return data if isinstance(data, list) else []

    async def reply_permission(self, session_id: str, request_id: str, approve: bool, always: bool = False) -> Any:
        decision = ("always" if always else "once") if approve else "reject"
        return await self._call("POST", f"/api/session/{session_id}/permission/{request_id}/reply", {"decision": decision})

    async def fs_list(self, path: str) -> list[dict[str, Any]]:
        data = await self._call("GET", "/api/fs/list", params={"path": path})
        return data if isinstance(data, list) else []

    async def fs_read(self, path: str) -> str:
        return await self._call("GET", f"/api/fs/read/{quote(path, safe='/')}")

    async def models(self, directory: str) -> list[dict[str, Any]]:
        data = await self._call("GET", "/api/model", params=self._loc(directory))
        return data if isinstance(data, list) else []

    async def usage_limits(self, directory: str) -> Any:
        return await self._call("GET", "/api/experimental/usage/limits", params=self._loc(directory))

    async def events(self):
        """Server-sent events from the engine, one parsed object per yield."""
        headers = {"Accept": "text/event-stream"}
        timeout = aiohttp.ClientTimeout(total=None, sock_read=120)
        async with self.http.get(self.url + "/api/event", auth=self.auth, headers=headers, timeout=timeout) as resp:
            if resp.status >= 400:
                raise EngineError(f"engine_http_{resp.status}", "event stream refused")
            buffer = ""
            async for chunk in resp.content.iter_any():
                buffer += chunk.decode("utf-8", errors="replace")
                while "\n\n" in buffer:
                    block, buffer = buffer.split("\n\n", 1)
                    for line in block.splitlines():
                        if line.startswith("data:"):
                            payload = line[5:].strip()
                            if payload and payload != "null":
                                try:
                                    yield json.loads(payload)
                                except ValueError:
                                    pass


# ---------------------------------------------------------------- mapping


def message_text(msg: dict[str, Any]) -> str:
    if msg.get("type") == "user":
        return str(msg.get("text") or "")
    parts = []
    for part in msg.get("content") or []:
        if isinstance(part, dict) and part.get("type") == "text" and part.get("text"):
            parts.append(str(part["text"]))
    return "\n".join(parts)


def map_message(msg: dict[str, Any]) -> dict[str, Any]:
    return {"id": msg.get("id"), "role": msg.get("type"), "text": message_text(msg), "time": (msg.get("time") or {}).get("created")}


def map_permission(req: dict[str, Any]) -> dict[str, Any]:
    return {"request_id": req.get("id"), "chat_id": req.get("sessionID"), "action": req.get("action"),
            "resources": list(req.get("resources") or []), "message": req.get("message"), "resolved": False}


# Terminal events of a run, as observed on the v3 engine (session.idle is
# included defensively; the capture ended with session.execution.succeeded).
RUN_TERMINAL = frozenset({"session.execution.succeeded", "session.execution.failed", "session.execution.interrupted", "session.idle"})


def map_engine_event(ev: dict[str, Any]) -> list[dict[str, Any]]:
    """Translate one engine event (v3 envelope {id, type, data}) into phone frames.

    Pure function: unit-tested without sockets. Only tool names leave the
    bridge for tool events, never tool input or output (they carry file
    contents the phone can request explicitly through workspace.read).
    """
    kind = ev.get("type") or ""
    d = ev.get("data") if isinstance(ev.get("data"), dict) else {}
    sid = d.get("sessionID")
    mid = d.get("assistantMessageID")
    out: list[dict[str, Any]] = []

    def delta(k: str, text: Any, **extra: Any) -> None:
        out.append(p.event(None, p.EVENT_CHAT_DELTA, {"chat_id": sid, "message_id": mid, "kind": k,
                                                      "text": str(text or "")[:DELTA_TEXT_CAP], "busy": True, **extra}))

    if kind == "session.text.delta":
        delta("text", d.get("delta"))
    elif kind == "session.reasoning.delta":
        delta("reasoning", d.get("delta"))
    elif kind in ("session.text.ended", "session.reasoning.ended"):
        delta(kind.split(".")[1] + ".ended", d.get("text"))
    elif kind in ("session.tool.called", "session.tool.success", "session.tool.failed"):
        delta("tool." + kind.split(".")[-1], "", tool=d.get("id"))
    elif kind == "session.execution.started":
        out.append(p.event(None, p.EVENT_AGENT_STATUS, {"chat_id": sid, "kind": kind, "busy": True}))
    elif kind in RUN_TERMINAL:
        status: dict[str, Any] = {"chat_id": sid, "kind": kind, "busy": False}
        if d.get("error"):
            status["error"] = str(d.get("error"))[:200]
        if d.get("reason"):
            status["reason"] = d.get("reason")
        out.append(p.event(None, p.EVENT_AGENT_STATUS, status))
    elif kind == "session.retry.scheduled":
        out.append(p.event(None, p.EVENT_AGENT_STATUS, {"chat_id": sid, "kind": kind, "busy": True, "attempt": d.get("attempt"),
                                                        "at": d.get("at"), "error": str(d.get("error"))[:200] if d.get("error") else None}))
    elif kind == "session.usage.updated":
        out.append(p.event(None, p.EVENT_QUOTA_STATE, {"chat_id": sid, "cost": d.get("cost"), "tokens": d.get("tokens")}))
    elif kind == "permission.asked":
        out.append(p.event(None, p.EVENT_EDIT_REQUESTED, map_permission(d)))
    elif kind == "permission.replied":
        out.append(p.event(None, p.EVENT_EDIT_REQUESTED, {"request_id": d.get("requestID"), "chat_id": sid,
                                                          "reply": d.get("reply"), "resolved": True}))
    return out


# ---------------------------------------------------------------- state


class PersistentIdempotency:
    """IdempotencyStore that survives a bridge restart."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.store = p.IdempotencyStore()
        if path.exists():
            try:
                self.store.results = json.loads(path.read_text(encoding="utf-8")).get("results", {})
            except (ValueError, OSError):
                self.store.results = {}

    def _save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps({"version": 1, "results": self.store.results}), encoding="utf-8")
        tmp.replace(self.path)

    def claim(self, key: str) -> bool:
        if not self.store.claim(key):
            return False
        self._save()
        return True

    def complete(self, key: str, result: Any) -> None:
        self.store.complete(key, result)
        self._save()

    def result(self, key: str) -> Any:
        return self.store.result(key)

    def release(self, key: str) -> None:
        # A claim that never reached the engine must not block the retry.
        self.store.forget(key)
        self._save()


class PermissionDenied(Exception):
    pass


def egress_active_ip(raw: dict[str, Any]) -> str:
    """The exit IP in use right now, or "" when unknown. Never the proxy URL."""
    return str((raw.get("active") or {}).get("ip") or "")


def egress_summary(raw: dict[str, Any]) -> dict[str, Any]:
    """The quota engine's state, without the loopback proxy URL (it carries a password)."""
    active = raw.get("active") or {}
    return {"routing": bool(raw.get("routing")), "autoRotate": bool(raw.get("autoRotate")),
            "rotations": len(raw.get("rotations") or []), "history": len(raw.get("history") or []),
            "active_transport": active.get("transport") or "direct", "active_ip": active.get("ip") or None}


# ---------------------------------------------------------------- bridge


class Bridge:
    def __init__(self, engine: Engine, relay_url: str, device_id: str, token: str, name: str,
                 roots: list[str], idem: PersistentIdempotency, egress_json: Path | None = None) -> None:
        self.engine = engine
        self.relay_url = relay_url
        self.device_id = device_id
        self.token = token
        self.name = name
        self.roots = [os.path.realpath(r) for r in roots]
        self.directory = self.roots[0]
        self.idem = idem
        self.egress_json = egress_json
        self.ws = None
        self.failures = 0
        self.prompt_counts: dict[str, int] = {}
        self.busy: set[str] = set()
        self.session_ids: set[str] = set()
        self.heal_cmd = os.environ.get(HEAL_CMD_ENV) or None
        self.healing: asyncio.Task | None = None
        self.heal_times: list[float] = []
        self.heal_results: list[bool] = []
        self.last_prompt: dict[str, tuple[str, str]] = {}
        self.exit_at_prompt: dict[str, str] = {}

    # -- connection ---------------------------------------------------------

    async def run(self) -> None:
        await self._wait_for_engine()
        log.info(json.dumps({"event": "engine_ready", "sessions": len(self.session_ids)}))
        while True:
            query = urlencode({"role": p.ROLE_DESKTOP, "device_id": self.device_id, "device_name": self.name, "token": self.token})
            try:
                async with connect(f"{self.relay_url}?{query}", max_size=p.MAX_FRAME_BYTES + 1) as ws:
                    self.ws = ws
                    self.failures = 0
                    log.info(json.dumps({"event": "relay_connected", "device": self.device_id}))
                    pump = asyncio.create_task(self._pump_events(ws))
                    try:
                        async for raw in ws:
                            await self._on_frame(ws, raw)
                    finally:
                        pump.cancel()
            except ConnectionClosed as exc:
                code = exc.rcvd.code if exc.rcvd else None
                log.info(json.dumps({"event": "relay_disconnected", "code": code}))
                if code in (p.CLOSE_TOKEN_INVALID, p.CLOSE_ACCESS_EXPIRED):
                    raise
            except (OSError, asyncio.TimeoutError) as exc:
                log.warning(json.dumps({"event": "relay_unreachable", "error": str(exc)}))
            self.ws = None
            self.failures += 1
            # First wait is 1.5 s, then 3 s, 6 s ... capped at 30 s.
            await asyncio.sleep(p.reconnect_delay(self.failures - 1))

    async def _wait_for_engine(self, sleep=asyncio.sleep) -> int:
        """Learn this directory's sessions first, so the event stream can be
        scoped to them. An engine that is not up yet (a bounce during a quota
        heal) is waited for with backoff instead of crashing the bridge.
        Returns the number of failed attempts."""
        failures = 0
        while True:
            try:
                self.session_ids = {s.get("id") for s in await self.engine.sessions(self.directory) if s.get("id")}
                return failures
            except EngineError as exc:
                failures += 1
                delay = min(ENGINE_BACKOFF_MAX_S, p.RECONNECT_BASE_S * 2 ** (failures - 1))
                log.warning(json.dumps({"event": "engine_not_ready", "error": exc.code, "retry_in_s": delay}))
                await sleep(delay)

    async def _send(self, msg: dict[str, Any]) -> None:
        if self.ws is not None:
            await self.ws.send(p.encode(msg))

    # -- inbound ------------------------------------------------------------

    async def _on_frame(self, ws, raw: str | bytes) -> None:
        try:
            msg = p.decode(raw)
        except p.ProtocolError:
            return
        if msg["type"] == p.TYPE_PING:
            await ws.send(p.encode({"type": p.TYPE_PONG}))
            return
        if msg["type"] != p.TYPE_RPC:
            return
        req_id = msg["req_id"]
        try:
            data = await self._dispatch(msg["action"], msg.get("payload") or {})
            await ws.send(p.encode(p.rpc_result_ok(req_id, data)))
        except EngineError as exc:
            code = p.ERR_UNSUPPORTED if exc.code == p.ERR_UNSUPPORTED else p.ERR_INTERNAL
            await ws.send(p.encode(p.rpc_result_err(req_id, code, exc.message if code == p.ERR_UNSUPPORTED else f"{exc.code}: {exc.message}")))
        except PermissionDenied as exc:
            await ws.send(p.encode(p.rpc_result_err(req_id, p.ERR_BAD_REQUEST, str(exc))))
        except KeyError as exc:
            await ws.send(p.encode(p.rpc_result_err(req_id, p.ERR_BAD_REQUEST, f"payload is missing {exc}")))
        except Exception as exc:  # never let a handler kill the connection
            log.exception(json.dumps({"event": "handler_error", "action": msg.get("action")}))
            await ws.send(p.encode(p.rpc_result_err(req_id, p.ERR_INTERNAL, str(exc)[:200])))

    async def _dispatch(self, action: str, payload: dict[str, Any]) -> Any:
        if action == "state.get":
            sessions = await self.engine.sessions(self.directory)
            self.session_ids = {s.get("id") for s in sessions if s.get("id")}
            models = await self.engine.models(self.directory)
            return {
                "chats": [{"id": s.get("id"), "title": s.get("title") or "Untitled", "root": (s.get("location") or {}).get("directory") or self.directory} for s in sessions],
                "roots": self.roots,
                "root": self.directory,
                "models": [{"id": f"{m.get('providerID')}/{m.get('id')}", "label": m.get("name") or m.get("id"),
                            "unlimited": bool(m.get("unlimited") or m.get("is_local"))} for m in models],
                "active_chat_id": sessions[0].get("id") if sessions else None,
            }
        if action == "chat.new":
            title = str(payload.get("title") or "RIFT chat")
            session = await self.engine.create_session(title, self.directory)
            self.session_ids.add(session["id"])
            return {"chat_id": session["id"], "id": session["id"], "title": title, "messages": []}
        if action == "chat.select":
            return await self._chat(await self._known(payload["chat_id"]))
        if action == "chat.send":
            return await self._chat_send(payload)
        if action == "chat.stop":
            await self.engine.interrupt(await self._known(payload["chat_id"]))
            return {"stopped": True}
        if action == "chat.rewind":
            chat = await self._chat(await self._known(payload["chat_id"]))
            index = int(payload["message_index"])
            if not 0 <= index < len(chat["messages"]):
                raise PermissionDenied(f"message_index {index} out of range")
            await self.engine.revert(payload["chat_id"], chat["messages"][index]["id"], files=bool(payload.get("files")))
            return {"rewound": True, "chat": await self._chat(payload["chat_id"])}
        if action == "workspace.files":
            root = self._jail_root(payload.get("root"))
            entries = await self.engine.fs_list(root)
            return {"root": root, "files": [{"path": e.get("path"), "type": e.get("type")} for e in entries][:500]}
        if action == "workspace.read":
            return await self._workspace_read(payload)
        if action == "edit.list":
            reqs = await self.engine.permissions(await self._known(payload["chat_id"]))
            return {"requests": [map_permission(r) for r in reqs]}
        if action == "edit.apply":
            return await self._edit_apply(payload)
        if action == "quota.get":
            return await self._quota_state()
        raise EngineError(p.ERR_UNSUPPORTED, f"{action} is not implemented by this bridge")

    async def _known(self, chat_id: str) -> str:
        """Only sessions under this bridge's directory are addressable from the phone."""
        if chat_id in self.session_ids:
            return chat_id
        session = await self.engine.session(chat_id)
        if not isinstance(session, dict) or os.path.realpath(str((session.get("location") or {}).get("directory") or "")) != self.directory:
            raise PermissionDenied("chat is not under this bridge's directory")
        self.session_ids.add(chat_id)
        return chat_id

    # -- handlers -----------------------------------------------------------

    async def _chat(self, chat_id: str) -> dict[str, Any]:
        # The engine lists newest-first and includes bookkeeping records
        # (type "idle" with the run's outcome); the phone gets a chronological
        # conversation.
        msgs = [m for m in await self.engine.messages(chat_id) if m.get("type") in ("user", "assistant")]
        msgs.sort(key=lambda m: (m.get("time") or {}).get("created") or 0)
        return {"id": chat_id, "messages": [map_message(m) for m in msgs]}

    async def _chat_send(self, payload: dict[str, Any]) -> dict[str, Any]:
        chat_id = await self._known(payload["chat_id"])
        text = str(payload.get("text") or "")
        if not text.strip():
            raise PermissionDenied("text is empty")
        key = str(payload.get("idempotency_key") or f"{chat_id}:{hashlib.sha256(text.encode()).hexdigest()[:32]}")
        if not self.idem.claim(key):
            recorded = self.idem.result(key)
            if recorded is None:
                # Claimed but never completed (a crash mid-send): let the retry through.
                self.idem.release(key)
                self.idem.claim(key)
            else:
                # Replay the recorded answer, with the duplicate marker on top.
                return {**(recorded if isinstance(recorded, dict) else {"result": recorded}), "delivered": True, "duplicate": True}
        self.prompt_counts[chat_id] = self.prompt_counts.get(chat_id, 0) + 1
        self.last_prompt[chat_id] = (key, text)
        self.exit_at_prompt[chat_id] = self._egress_ip()
        # While a turn is running, a new message queues behind it unless the
        # phone explicitly asks to steer the running turn.
        delivery = "steer" if payload.get("steer") else "queue"
        try:
            delivery_info = await self.engine.prompt(chat_id, text, delivery)
        except EngineError:
            self.idem.release(key)
            raise
        result = {"delivered": True, "duplicate": False, "delivery": _redact(delivery_info) if isinstance(delivery_info, dict) else delivery_info,
                  "prompt_count": self.prompt_counts[chat_id]}
        self.idem.complete(key, result)
        return result

    def _jail_root(self, root: str | None) -> str:
        candidate = os.path.realpath(root or self.directory)
        for allowed in self.roots:
            if candidate == allowed or candidate.startswith(allowed + os.sep):
                return candidate
        raise PermissionDenied("root is outside the bridge's allowed roots")

    async def _workspace_read(self, payload: dict[str, Any]) -> dict[str, Any]:
        root = self._jail_root(payload.get("root"))
        rel = str(payload.get("file") or "")
        target = os.path.realpath(os.path.join(root, rel))
        if not (target == root or target.startswith(root + os.sep)):
            raise PermissionDenied("file escapes the root")
        cap = min(int(payload.get("max_bytes") or MAX_READ_BYTES), MAX_READ_BYTES)
        text = await self.engine.fs_read(target)
        if not isinstance(text, str):
            text = json.dumps(text)
        truncated = False
        if len(text.encode("utf-8")) > cap:
            text = text.encode("utf-8")[:cap].decode("utf-8", errors="ignore")
            truncated = True
        return {"root": root, "file": rel, "text": text, "truncated": truncated}

    async def _edit_apply(self, payload: dict[str, Any]) -> dict[str, Any]:
        approve = bool(payload.get("approve"))
        request_id = payload.get("request_id")
        if not request_id:
            raise PermissionDenied("request_id is required")
        chat_id = await self._known(payload["chat_id"])
        await self.engine.reply_permission(chat_id, str(request_id), approve, always=bool(payload.get("always")))
        return {"applied": approve, "request_id": request_id}

    async def _quota_state(self) -> dict[str, Any]:
        state: dict[str, Any] = {"engine": "opencode", "directory": self.directory, "prompts_sent": sum(self.prompt_counts.values()),
                                 "busy_chats": sorted(self.busy)}
        try:
            state["usage"] = await self.engine.usage_limits(self.directory)
        except EngineError as exc:
            state["usage_error"] = exc.code
        if self.egress_json and self.egress_json.exists():
            try:
                state["egress"] = egress_summary(json.loads(self.egress_json.read_text(encoding="utf-8")))
            except (ValueError, OSError):
                state["egress_error"] = "unreadable"
        return state

    # -- outbound events ----------------------------------------------------

    # -- quota: heal and re-run -----------------------------------------------

    async def _quota_event(self, **fields: Any) -> None:
        await self._send(p.event(None, p.EVENT_QUOTA_STATE, fields))

    async def _on_free_limit(self, chat_id: str) -> None:
        """A run hit the free-tier wall: free its key, heal once, run it again.

        The heal (rotate, bounce, probe) is the quota runtime's own script, run
        at most once at a time and at most HEAL_MAX_PER_HOUR times an hour, so
        a wall that no rotation clears cannot loop. While it runs the phone is
        told what is happening through quota.state events.
        """
        pending = self.last_prompt.get(chat_id)
        if pending is not None:
            self.idem.release(pending[0])  # delivered, but not answered: may run again
        await self._quota_event(chat_id=chat_id, free_limit=True, heal="needed")
        if not self.heal_cmd:
            await self._quota_event(chat_id=chat_id, heal="not_configured", halted=True)
            return
        now = time.monotonic()
        self.heal_times = [t for t in self.heal_times if now - t < 3600]
        if len(self.heal_times) >= HEAL_MAX_PER_HOUR:
            await self._quota_event(chat_id=chat_id, heal="refused", halted=True, reason=f"more than {HEAL_MAX_PER_HOUR} heals in the last hour")
            return
        if self.healing is not None and not self.healing.done():
            await self._quota_event(chat_id=chat_id, heal="already_running")
            await self.healing
        else:
            self.heal_times.append(now)
            self.healing = asyncio.create_task(self._heal(chat_id))
            await self.healing
        if self.heal_results and not self.heal_results[-1]:
            await self._quota_event(chat_id=chat_id, halted=True, heal="failed")
            return
        if pending is not None:
            await self._quota_event(chat_id=chat_id, heal="rerun_started")
            try:
                await self._chat_send({"chat_id": chat_id, "text": pending[1], "idempotency_key": pending[0]})
            except EngineError as exc:
                await self._quota_event(chat_id=chat_id, halted=True, heal="rerun_failed", error=exc.code)

    def _egress_ip(self) -> str:
        if self.egress_json and self.egress_json.exists():
            try:
                return egress_active_ip(json.loads(self.egress_json.read_text(encoding="utf-8")))
            except (ValueError, OSError):
                return ""
        return ""

    async def _heal(self, chat_id: str) -> bool:
        started = time.monotonic()
        await self._quota_event(chat_id=chat_id, heal="started")
        # Tell the heal which exit was burned. The app's watchdog has usually
        # rotated by the time we get here; with the burned IP it skips its
        # rotation wait instead of sitting out the full window.
        env = dict(os.environ)
        burned = self.exit_at_prompt.get(chat_id, "")
        if burned:
            env["WAZI_BURNED_EXIT_IP"] = burned
        proc = await asyncio.create_subprocess_shell(self.heal_cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT, env=env)
        try:
            await asyncio.wait_for(proc.communicate(), HEAL_TIMEOUT_S)
        except asyncio.TimeoutError:
            proc.kill()
            await proc.communicate()
        ok = proc.returncode == 0
        self.heal_results.append(ok)
        await self._quota_event(chat_id=chat_id, heal="verified" if ok else "failed", duration_s=round(time.monotonic() - started, 1))
        return ok

    async def _pump_events(self, ws) -> None:
        while True:
            try:
                async for ev in self.engine.events():
                    await self._forward_event(ws, ev)
            except EngineError as exc:
                log.warning(json.dumps({"event": "event_stream_error", "error": exc.code}))
                await asyncio.sleep(2)
            except (aiohttp.ClientError, ConnectionClosed, asyncio.TimeoutError):
                await asyncio.sleep(2)

    async def _forward_event(self, ws, ev: dict[str, Any]) -> None:
        data = ev.get("data") if isinstance(ev.get("data"), dict) else {}
        sid = data.get("sessionID")
        if sid is not None and sid not in self.session_ids:
            return  # another directory's session: not this phone's business
        if ev.get("type") == "session.execution.failed" and sid and FREE_LIMIT_RE.search(json.dumps(data.get("error") or "")):
            asyncio.create_task(self._on_free_limit(sid))
        for frame in map_engine_event(ev):
            payload = frame.get("payload") or {}
            if frame.get("event") == p.EVENT_AGENT_STATUS and payload.get("chat_id"):
                if payload.get("busy"):
                    self.busy.add(payload["chat_id"])
                else:
                    self.busy.discard(payload["chat_id"])
            try:
                await ws.send(p.encode(frame))
            except ConnectionClosed:
                return


async def _amain(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m rift.bridge")
    parser.add_argument("--relay", required=True, help="relay ws url, e.g. ws://127.0.0.1:8787")
    parser.add_argument("--device-id", required=True)
    parser.add_argument("--name", default="rift-bridge")
    parser.add_argument("--token-env", default="RIFT_BRIDGE_TOKEN")
    parser.add_argument("--service-json", default=str(DEFAULT_SERVICE_JSON))
    parser.add_argument("--roots", default=os.getcwd(), help="colon-separated roots the phone may browse; the first is the work directory")
    parser.add_argument("--state-file", default=str(DEFAULT_STATE_FILE))
    parser.add_argument("--egress-json", default=str(Path.home() / ".config" / "ai.wazicode.desktop" / "egress" / "egress.json"))
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args(argv)
    logging.basicConfig(level=getattr(logging, args.log_level), format="%(message)s", stream=sys.stdout)
    token = os.environ.get(args.token_env)
    if not token:
        print(f"rift-bridge: {args.token_env} is not set", file=sys.stderr)
        return 2
    roots = [r for r in args.roots.split(":") if r]
    async with aiohttp.ClientSession() as http:
        engine = Engine.from_service_json(Path(args.service_json), http)
        bridge = Bridge(engine, args.relay, args.device_id, token, args.name, roots,
                        PersistentIdempotency(Path(args.state_file)), Path(args.egress_json))
        await bridge.run()
    return 0


def main() -> None:
    raise SystemExit(asyncio.run(_amain()))


if __name__ == "__main__":
    main()

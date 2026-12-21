#!/usr/bin/env python3
"""Pure-stdlib automation client for Zawra Browser.

Combines:
1. Zawra's native ``--control-socket`` newline-delimited JSON-RPC channel
   over an ``AF_UNIX`` ``SOCK_STREAM`` socket.
2. WebKit's ``RemoteInspectorHTTPServer`` HTTP target list and RFC 6455
   WebSocket protocol (no external dependencies).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import html
import http.client
import json
import os
import re
import socket
import struct
import sys
import threading
import time
from dataclasses import dataclass
from typing import Any, Callable, Optional, TypeVar

_WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

MAX_WS_MESSAGE_BYTES = 16 * 1024 * 1024
_OP_CONT = 0x0
_OP_TEXT = 0x1
_OP_BIN = 0x2
_OP_CLOSE = 0x8
_OP_PING = 0x9
_OP_PONG = 0xA

_TBODY_RE = re.compile(r"<tbody>(.*?)</tbody>", re.DOTALL | re.IGNORECASE)
_TARGET_NAME_RE = re.compile(
    r'<div\s+class="targetname">(.*?)</div>', re.DOTALL | re.IGNORECASE
)
_TARGET_URL_RE = re.compile(
    r'<div\s+class="targeturl">(.*?)</div>', re.DOTALL | re.IGNORECASE
)
_SOCKET_PATH_RE = re.compile(r"/socket/(\d+)/(\d+)/([^'\"\s&<>]+)")

T = TypeVar("T")


class ZawraError(Exception):
    """Base exception for Zawra automation errors."""


class ZawraControlError(ZawraError):
    """Raised when a native control-socket command fails or disconnects."""

    def __init__(self, message: str, response: Optional[dict[str, Any]] = None):
        super().__init__(message)
        self.response = response


class ZawraInspectorError(ZawraError):
    """Raised when the Remote Inspector HTTP/WebSocket client fails."""

    def __init__(self, message: str, response: Optional[dict[str, Any]] = None):
        super().__init__(message)
        self.response = response


@dataclass(frozen=True)
class InspectorTarget:
    """An inspectable target advertised by ``RemoteInspectorHTTPServer``."""

    connection_id: int
    target_id: int
    target_type: str
    name: str
    url: str
    path: str


class ControlClient:
    """Client for Zawra's native ``--control-socket`` JSON-RPC protocol."""

    def __init__(self, socket_path: str, timeout: float = 5.0):
        self.socket_path = socket_path
        self.timeout = timeout
        self._sock: Optional[socket.socket] = None
        self._rfile: Any = None
        self._lock = threading.Lock()
        self._next_id = 1

    def __enter__(self) -> "ControlClient":
        self.connect()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def connect(self) -> None:
        with self._lock:
            if self._sock is not None:
                return
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(self.timeout)
            try:
                sock.connect(self.socket_path)
            except OSError as exc:
                sock.close()
                raise ZawraControlError(
                    f"Failed to connect to control socket {self.socket_path!r}: {exc}"
                ) from exc
            self._sock = sock
            self._rfile = sock.makefile("r", encoding="utf-8", newline="\n")

    def close(self) -> None:
        with self._lock:
            if self._rfile is not None:
                try:
                    self._rfile.close()
                except OSError:
                    pass
                self._rfile = None
            if self._sock is not None:
                try:
                    self._sock.close()
                except OSError:
                    pass
                self._sock = None

    def call(self, cmd: str, **params: Any) -> dict[str, Any]:
        """Send a single JSON-RPC command and return the parsed response dict."""
        if self._sock is None:
            self.connect()

        with self._lock:
            if self._sock is None or self._rfile is None:
                raise ZawraControlError("Control socket is not connected")
            req_id = self._next_id
            self._next_id += 1
            payload: dict[str, Any] = {"id": req_id, "cmd": cmd}
            payload.update(params)
            encoded = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
            try:
                self._sock.sendall(encoded)
                line = self._rfile.readline()
            except OSError as exc:
                raise ZawraControlError(
                    f"Control socket I/O error during {cmd!r}: {exc}"
                ) from exc

        if not line:
            raise ZawraControlError(f"Control socket closed (EOF) during {cmd!r}")

        try:
            resp = json.loads(line)
        except json.JSONDecodeError as exc:
            raise ZawraControlError(
                f"Invalid JSON from control socket during {cmd!r}: {line!r}"
            ) from exc

        if not isinstance(resp, dict):
            raise ZawraControlError(
                f"Unexpected non-object response from control socket: {resp!r}"
            )

        resp_id = resp.get("id")
        if resp_id != req_id:
            if resp.get("ok") is False and resp_id is None:
                err = resp.get("error") or f"Command {cmd!r} failed"
                raise ZawraControlError(str(err), response=resp)
            raise ZawraControlError(
                f"Control socket response id mismatch for {cmd!r}: expected {req_id!r}, got {resp_id!r}",
                response=resp,
            )

        if resp.get("ok") is False:
            err = resp.get("error") or f"Command {cmd!r} failed"
            raise ZawraControlError(str(err), response=resp)

        return resp

    def ping(self) -> dict[str, Any]:
        return self.call("ping")

    def state(self) -> dict[str, Any]:
        return self.call("state")

    def goto(self, url: str) -> dict[str, Any]:
        return self.call("navigate", url=url)

    def new_tab(self, url: Optional[str] = None) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if url is not None:
            params["url"] = url
        return self.call("new_tab", **params)

    def close_tab(self, index: Optional[int] = None) -> dict[str, Any]:
        params: dict[str, Any] = {}
        if index is not None:
            params["index"] = index
        return self.call("close_tab", **params)

    def move(self, x: float, y: float) -> dict[str, Any]:
        return self.call("pointer_move", x=x, y=y)

    def click(self, x: float, y: float, button: int = 1) -> dict[str, Any]:
        return self.call("pointer_click", x=x, y=y, button=button)

    def press_key(self, keysym: int, modifiers: int = 0) -> dict[str, Any]:
        return self.call("key", keysym=keysym, modifiers=modifiers)

    def type_text(self, text: str) -> dict[str, Any]:
        return self.call("key", text=text)

    def scroll(
        self,
        x: float,
        y: float,
        dx: float = 0.0,
        dy: float = 0.0,
        source: int = 0,
        is_stop: bool = False,
    ) -> dict[str, Any]:
        return self.call("scroll", x=x, y=y, dx=dx, dy=dy, source=source, is_stop=is_stop)

    def quit(self) -> dict[str, Any]:
        return self.call("quit")


def _format_host_header(host: str, port: int) -> str:
    if ":" in host and not host.startswith("["):
        return f"[{host}]:{port}"
    return f"{host}:{port}"


def _parse_targets_html(body: str) -> list[InspectorTarget]:
    targets: list[InspectorTarget] = []
    seen_paths: set[str] = set()

    for block in _TBODY_RE.findall(body):
        sock_match = _SOCKET_PATH_RE.search(block)
        if not sock_match:
            continue
        conn_id = int(sock_match.group(1))
        target_id = int(sock_match.group(2))
        target_type = sock_match.group(3)
        path = f"/socket/{conn_id}/{target_id}/{target_type}"
        name_match = _TARGET_NAME_RE.search(block)
        url_match = _TARGET_URL_RE.search(block)
        name = html.unescape(name_match.group(1)) if name_match else ""
        url = html.unescape(url_match.group(1)) if url_match else ""
        seen_paths.add(path)
        targets.append(
            InspectorTarget(
                connection_id=conn_id,
                target_id=target_id,
                target_type=target_type,
                name=name,
                url=url,
                path=path,
            )
        )

    if not targets:
        for sock_match in _SOCKET_PATH_RE.finditer(body):
            conn_id = int(sock_match.group(1))
            target_id = int(sock_match.group(2))
            target_type = sock_match.group(3)
            path = f"/socket/{conn_id}/{target_id}/{target_type}"
            if path in seen_paths:
                continue
            seen_paths.add(path)
            targets.append(
                InspectorTarget(
                    connection_id=conn_id,
                    target_id=target_id,
                    target_type=target_type,
                    name="",
                    url="",
                    path=path,
                )
            )

    return targets


class InspectorClient:
    """Minimal pure-stdlib client for WebKit's ``RemoteInspectorHTTPServer``.

    Matches the exact wire behavior in
    ``patches/webkit/Source/WebKit/UIProcess/Inspector/glib/RemoteInspectorHTTPServer.cpp``:
    - ``GET /`` returns HTML containing ``/socket/<connectionID>/<targetID>/<targetType>``.
    - ``Host`` must be an IP address or ``localhost``; ``Origin`` is omitted
      (explicitly permitted by ``isTrustedRequest``).
    - WebSocket upgrade runs on ``/socket/<connectionID>/<targetID>/<targetType>``.
    """

    def __init__(self, host: str = "127.0.0.1", port: int = 0, timeout: float = 5.0):
        self.host = host
        self.port = port
        self.timeout = timeout
        self._sock: Optional[socket.socket] = None
        self._recv_buf = bytearray()
        self._lock = threading.Lock()
        self._next_id = 1
        self._page_target_id: Optional[str] = None
        self.events: list[dict[str, Any]] = []

    def __enter__(self) -> "InspectorClient":
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def list_targets(self) -> list[InspectorTarget]:
        """Fetch and parse the HTML target list from ``GET /``."""
        conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        try:
            conn.request("GET", "/", headers={"Host": _format_host_header(self.host, self.port)})
            resp = conn.getresponse()
            body = resp.read()
        except OSError as exc:
            raise ZawraInspectorError(
                f"Failed to fetch inspector target list from {self.host}:{self.port}: {exc}"
            ) from exc
        finally:
            conn.close()

        if resp.status != 200:
            raise ZawraInspectorError(
                f"Unexpected HTTP {resp.status} {resp.reason} from inspector target list"
            )

        return _parse_targets_html(body.decode("utf-8", errors="replace"))

    def connect(
        self,
        target_path: str | InspectorTarget,
        subprotocol: Optional[str] = None,
    ) -> None:
        """Open an RFC 6455 WebSocket connection to ``/socket/<conn>/<target>/<type>``."""
        path = target_path.path if isinstance(target_path, InspectorTarget) else target_path
        if not path.startswith("/"):
            path = "/" + path

        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        expected_accept = base64.b64encode(
            hashlib.sha1((ws_key + _WS_GUID).encode("ascii")).digest()
        ).decode("ascii")

        headers = [
            f"GET {path} HTTP/1.1",
            f"Host: {_format_host_header(self.host, self.port)}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {ws_key}",
            "Sec-WebSocket-Version: 13",
        ]
        if subprotocol:
            headers.append(f"Sec-WebSocket-Protocol: {subprotocol}")
        request = ("\r\n".join(headers) + "\r\n\r\n").encode("ascii")

        with self._lock:
            self._close_locked()
            try:
                sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
                sock.settimeout(self.timeout)
                sock.sendall(request)
            except OSError as exc:
                raise ZawraInspectorError(
                    f"WebSocket connection failed for {self.host}:{self.port}{path}: {exc}"
                ) from exc

            buf = bytearray()
            header_end = -1
            while header_end == -1:
                try:
                    chunk = sock.recv(4096)
                except OSError as exc:
                    sock.close()
                    raise ZawraInspectorError(f"WebSocket handshake read error: {exc}") from exc
                if not chunk:
                    sock.close()
                    raise ZawraInspectorError("WebSocket handshake closed before headers completed")
                buf.extend(chunk)
                if len(buf) > 64 * 1024:
                    sock.close()
                    raise ZawraInspectorError("WebSocket handshake headers exceeded 64 KiB")
                header_end = buf.find(b"\r\n\r\n")

            raw_headers = bytes(buf[:header_end]).decode("latin-1")
            leftover = buf[header_end + 4 :]

            lines = raw_headers.split("\r\n")
            if not lines or " 101" not in lines[0]:
                sock.close()
                raise ZawraInspectorError(
                    f"WebSocket upgrade rejected: {lines[0] if lines else '<empty>'}"
                )

            resp_headers: dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    resp_headers[k.strip().lower()] = v.strip()

            accept = resp_headers.get("sec-websocket-accept", "")
            if accept != expected_accept:
                sock.close()
                raise ZawraInspectorError(
                    f"Invalid Sec-WebSocket-Accept header: got {accept!r}, expected {expected_accept!r}"
                )

            self._sock = sock
            self._recv_buf = bytearray(leftover)

    def _close_locked(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        self._recv_buf.clear()

    def close(self) -> None:
        with self._lock:
            if self._sock is not None:
                try:
                    self._send_frame_locked(_OP_CLOSE, struct.pack("!H", 1000))
                except OSError:
                    pass
            self._close_locked()

    def _send_frame_locked(self, opcode: int, payload: bytes) -> None:
        if self._sock is None:
            raise ZawraInspectorError("WebSocket is not connected")
        mask_key = os.urandom(4)
        length = len(payload)
        header = bytearray()
        header.append(0x80 | (opcode & 0x0F))
        if length < 126:
            header.append(0x80 | length)
        elif length <= 0xFFFF:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask_key)

        masked = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def _recv_exact_locked(self, count: int) -> bytes:
        if self._sock is None:
            raise ZawraInspectorError("WebSocket is not connected")
        while len(self._recv_buf) < count:
            try:
                chunk = self._sock.recv(65536)
            except OSError as exc:
                raise ZawraInspectorError(f"WebSocket read error: {exc}") from exc
            if not chunk:
                raise ZawraInspectorError("WebSocket connection closed (EOF)")
            self._recv_buf.extend(chunk)
        out = bytes(self._recv_buf[:count])
        del self._recv_buf[:count]
        return out

    def _recv_frame_locked(self) -> tuple[bool, int, bytes]:
        b0, b1 = self._recv_exact_locked(2)
        fin = bool(b0 & 0x80)
        opcode = b0 & 0x0F
        masked = bool(b1 & 0x80)
        length = b1 & 0x7F

        if length == 126:
            (length,) = struct.unpack("!H", self._recv_exact_locked(2))
        elif length == 127:
            (length,) = struct.unpack("!Q", self._recv_exact_locked(8))

        if length > MAX_WS_MESSAGE_BYTES:
            self._close_locked()
            raise ZawraInspectorError(
                f"WebSocket frame too large: {length} bytes (max {MAX_WS_MESSAGE_BYTES})"
            )

        mask_key = self._recv_exact_locked(4) if masked else b""
        payload = self._recv_exact_locked(length) if length else b""
        if masked:
            payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))
        return fin, opcode, payload

    def _recv_message_locked(self) -> str:
        frag_buf = bytearray()
        frag_opcode: Optional[int] = None

        while True:
            fin, opcode, payload = self._recv_frame_locked()

            if opcode == _OP_PING:
                self._send_frame_locked(_OP_PONG, payload)
                continue
            if opcode == _OP_PONG:
                continue
            if opcode == _OP_CLOSE:
                reason = ""
                if len(payload) >= 2:
                    code = struct.unpack("!H", payload[:2])[0]
                    text = payload[2:].decode("utf-8", errors="replace")
                    reason = f" ({code}: {text})" if text else f" ({code})"
                try:
                    self._send_frame_locked(_OP_CLOSE, payload)
                except OSError:
                    pass
                self._close_locked()
                raise ZawraInspectorError(f"WebSocket closed by server{reason}")

            if opcode in (_OP_TEXT, _OP_BIN):
                if frag_opcode is not None:
                    raise ZawraInspectorError("Protocol error: new data frame during fragmentation")
                if fin:
                    return payload.decode("utf-8", errors="replace")
                frag_opcode = opcode
                frag_buf.extend(payload)
            elif opcode == _OP_CONT:
                if frag_opcode is None:
                    raise ZawraInspectorError("Protocol error: unexpected continuation frame")
                if len(frag_buf) + len(payload) > MAX_WS_MESSAGE_BYTES:
                    self._close_locked()
                    raise ZawraInspectorError(
                        f"Fragmented WebSocket message exceeded {MAX_WS_MESSAGE_BYTES} bytes"
                    )
                frag_buf.extend(payload)
                if fin:
                    data = bytes(frag_buf)
                    return data.decode("utf-8", errors="replace")
            else:
                raise ZawraInspectorError(f"Unsupported WebSocket opcode: 0x{opcode:x}")

    def _note_event(self, msg: dict[str, Any]) -> None:
        if msg.get("method") == "Target.targetCreated":
            info = (msg.get("params") or {}).get("targetInfo") or {}
            tid = info.get("targetId")
            if tid and (self._page_target_id is None or info.get("type") == "page"):
                self._page_target_id = str(tid)
        self.events.append(msg)

    def _send_direct_locked(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        msg_id = self._next_id
        self._next_id += 1
        request = json.dumps(
            {"id": msg_id, "method": method, "params": params},
            separators=(",", ":"),
        ).encode("utf-8")
        self._send_frame_locked(_OP_TEXT, request)
        while True:
            raw = self._recv_message_locked()
            try:
                msg = json.loads(raw)
            except json.JSONDecodeError as exc:
                raise ZawraInspectorError(f"Invalid JSON from inspector: {raw!r}") from exc
            if not isinstance(msg, dict):
                raise ZawraInspectorError(f"Unexpected non-object inspector message: {msg!r}")
            if msg.get("id") == msg_id:
                if "error" in msg:
                    err = msg["error"]
                    detail = err.get("message", str(err)) if isinstance(err, dict) else str(err)
                    raise ZawraInspectorError(detail, response=msg)
                return msg
            self._note_event(msg)

    def _send_via_target_locked(
        self, target_id: str, method: str, params: dict[str, Any]
    ) -> dict[str, Any]:
        inner_id = self._next_id
        self._next_id += 1
        inner_req = json.dumps(
            {"id": inner_id, "method": method, "params": params},
            separators=(",", ":"),
        )
        outer_id = self._next_id
        self._next_id += 1
        outer_req = json.dumps(
            {
                "id": outer_id,
                "method": "Target.sendMessageToTarget",
                "params": {"targetId": target_id, "message": inner_req},
            },
            separators=(",", ":"),
        ).encode("utf-8")
        self._send_frame_locked(_OP_TEXT, outer_req)
        while True:
            raw = self._recv_message_locked()
            try:
                msg = json.loads(raw)
            except json.JSONDecodeError as exc:
                raise ZawraInspectorError(f"Invalid JSON from inspector: {raw!r}") from exc
            if not isinstance(msg, dict):
                raise ZawraInspectorError(f"Unexpected non-object inspector message: {msg!r}")
            if msg.get("id") == outer_id:
                if "error" in msg:
                    err = msg["error"]
                    detail = err.get("message", str(err)) if isinstance(err, dict) else str(err)
                    raise ZawraInspectorError(detail, response=msg)
                continue
            if msg.get("method") == "Target.dispatchMessageFromTarget":
                ep = msg.get("params") or {}
                if ep.get("targetId") == target_id and isinstance(ep.get("message"), str):
                    inner = json.loads(ep["message"])
                    if isinstance(inner, dict) and inner.get("id") == inner_id:
                        if "error" in inner:
                            err = inner["error"]
                            detail = err.get("message", str(err)) if isinstance(err, dict) else str(err)
                            raise ZawraInspectorError(detail, response=inner)
                        return inner
                    if isinstance(inner, dict):
                        self.events.append(inner)
                    continue
            self._note_event(msg)

    def send(self, method: str, params: Optional[dict[str, Any]] = None) -> dict[str, Any]:
        """Send an Inspector protocol command and wait for the matching response.

        On WPE WebKit ``WebPage`` proxy targets, commands are multiplexed over
        ``Target.sendMessageToTarget`` once ``Target.targetCreated`` announces the
        page sub-target. This method handles both direct and multiplexed targets.
        """
        payload = params or {}
        with self._lock:
            if self._sock is None:
                raise ZawraInspectorError("WebSocket is not connected")
            if self._page_target_id and not method.startswith("Target."):
                return self._send_via_target_locked(self._page_target_id, method, payload)
            try:
                return self._send_direct_locked(method, payload)
            except ZawraInspectorError as exc:
                if (
                    not method.startswith("Target.")
                    and "domain was not found" in str(exc)
                ):
                    # Wait for Target.targetCreated if it hasn't been received yet.
                    while self._page_target_id is None:
                        raw = self._recv_message_locked()
                        msg = json.loads(raw)
                        if isinstance(msg, dict):
                            self._note_event(msg)
                    return self._send_via_target_locked(self._page_target_id, method, payload)
                raise

    def eval_js(
        self,
        expression: str,
        return_by_value: bool = True,
        await_promise: bool = False,
    ) -> Any:
        """Evaluate JavaScript via ``Runtime.evaluate``."""
        resp = self.send(
            "Runtime.evaluate",
            {
                "expression": expression,
                "returnByValue": return_by_value,
                "awaitPromise": await_promise,
            },
        )
        result = resp.get("result", {})
        if result.get("wasThrown"):
            desc = result.get("result", {}).get("description", "JavaScript exception")
            raise ZawraInspectorError(desc, response=resp)
        remote_obj = result.get("result")
        if return_by_value and isinstance(remote_obj, dict) and "value" in remote_obj:
            return remote_obj["value"]
        return remote_obj


class ZawraAuto:
    """Thin facade combining ``ControlClient`` and ``InspectorClient``."""

    def __init__(
        self,
        control_socket: Optional[str] = None,
        inspector_host: str = "127.0.0.1",
        inspector_port: Optional[int] = None,
        timeout: float = 5.0,
    ):
        self.control: Optional[ControlClient] = (
            ControlClient(control_socket, timeout=timeout) if control_socket else None
        )
        self.inspector: Optional[InspectorClient] = (
            InspectorClient(inspector_host, inspector_port, timeout=timeout)
            if inspector_port is not None
            else None
        )

    def __enter__(self) -> "ZawraAuto":
        if self.control is not None:
            self.control.connect()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def close(self) -> None:
        if self.control is not None:
            self.control.close()
        if self.inspector is not None:
            self.inspector.close()

    @staticmethod
    def wait_for(
        predicate: Callable[[], T],
        timeout: float = 10.0,
        interval: float = 0.1,
    ) -> T:
        """Poll ``predicate`` until it returns a truthy value or ``timeout`` expires."""
        deadline = time.monotonic() + timeout
        last_exc: Optional[BaseException] = None
        while True:
            try:
                value = predicate()
            except Exception as exc:
                last_exc = exc
                value = None
            else:
                if value:
                    return value
            if time.monotonic() >= deadline:
                if last_exc is not None:
                    raise TimeoutError(
                        f"wait_for timed out after {timeout}s (last error: {last_exc})"
                    ) from last_exc
                raise TimeoutError(f"wait_for timed out after {timeout}s")
            time.sleep(interval)


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Zawra Browser automation client CLI")
    parser.add_argument("--socket", required=True, help="Path to Zawra --control-socket AF_UNIX socket")
    parser.add_argument("--timeout", type=float, default=5.0, help="Socket timeout in seconds")
    parser.add_argument(
        "--cmd",
        required=True,
        choices=(
            "ping",
            "state",
            "goto",
            "new_tab",
            "close_tab",
            "move",
            "click",
            "scroll",
            "key",
            "type",
            "quit",
        ),
        help="Control command to execute",
    )
    parser.add_argument("--url", help="URL for goto / new_tab")
    parser.add_argument("--index", type=int, help="Tab index for close_tab")
    parser.add_argument("--x", type=float, help="X coordinate for move / click / scroll")
    parser.add_argument("--y", type=float, help="Y coordinate for move / click / scroll")
    parser.add_argument("--dx", type=float, default=0.0, help="Horizontal delta for scroll")
    parser.add_argument("--dy", type=float, default=0.0, help="Vertical delta for scroll")
    parser.add_argument("--source", type=int, default=0, help="Scroll source for scroll")
    parser.add_argument("--is-stop", action="store_true", help="Mark scroll as stop event")
    parser.add_argument("--button", type=int, default=1, help="Pointer button for click (default: 1)")
    parser.add_argument("--keysym", type=int, help="Keysym for key")
    parser.add_argument("--modifiers", type=int, default=0, help="Modifiers bitmask for key")
    parser.add_argument("--text", help="Text for type")
    return parser


def main(argv: Optional[list[str]] = None) -> int:
    args = _build_arg_parser().parse_args(argv)
    with ControlClient(args.socket, timeout=args.timeout) as client:
        if args.cmd == "ping":
            resp = client.ping()
        elif args.cmd == "state":
            resp = client.state()
        elif args.cmd == "goto":
            if not args.url:
                raise SystemExit("--url is required for --cmd goto")
            resp = client.goto(args.url)
        elif args.cmd == "new_tab":
            resp = client.new_tab(url=args.url)
        elif args.cmd == "close_tab":
            resp = client.close_tab(index=args.index)
        elif args.cmd == "move":
            if args.x is None or args.y is None:
                raise SystemExit("--x and --y are required for --cmd move")
            resp = client.move(args.x, args.y)
        elif args.cmd == "click":
            if args.x is None or args.y is None:
                raise SystemExit("--x and --y are required for --cmd click")
            resp = client.click(args.x, args.y, button=args.button)
        elif args.cmd == "scroll":
            if args.x is None or args.y is None:
                raise SystemExit("--x and --y are required for --cmd scroll")
            resp = client.scroll(
                args.x,
                args.y,
                dx=args.dx,
                dy=args.dy,
                source=args.source,
                is_stop=args.is_stop,
            )
        elif args.cmd == "key":
            if args.keysym is None:
                raise SystemExit("--keysym is required for --cmd key")
            resp = client.press_key(args.keysym, modifiers=args.modifiers)
        elif args.cmd == "type":
            if args.text is None:
                raise SystemExit("--text is required for --cmd type")
            resp = client.type_text(args.text)
        elif args.cmd == "quit":
            resp = client.quit()
        else:
            raise SystemExit(f"Unsupported command: {args.cmd}")

    print(json.dumps(resp, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())

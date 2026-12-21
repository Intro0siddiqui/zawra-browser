#!/usr/bin/env python3
"""Self-contained loopback tests for tools/zawra_auto.py."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import zawra_auto  # noqa: E402

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class MockControlServer:
    def __init__(self, socket_path: str):
        self.socket_path = socket_path
        self.commands: list[dict] = []
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(socket_path)
        self._sock.listen(2)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except OSError:
                break
            with conn:
                rfile = conn.makefile("r", encoding="utf-8", newline="\n")
                for line in rfile:
                    if not line:
                        break
                    req = json.loads(line)
                    self.commands.append(req)
                    cmd = req.get("cmd")
                    req_id = req.get("id")
                    if cmd == "ping":
                        resp = {"id": req_id, "ok": True, "pong": True}
                    elif cmd == "state":
                        resp = {
                            "id": req_id,
                            "ok": True,
                            "width": 1280,
                            "height": 720,
                            "active_tab": 0,
                            "tabs": [{
                                "id": 1,
                                "url": "https://example.com",
                                "title": "Example",
                                "active": True,
                                "is_private": False,
                            }],
                            "sidebar_expanded": False,
                            "omnibar_focused": False,
                            "find_bar_open": False,
                            "find_query": "",
                            "history_open": False,
                            "can_go_back": False,
                            "can_go_forward": False,
                            "viewport": {"x": 0.0, "y": 48.0, "w": 1280.0, "h": 672.0},
                        }
                    elif cmd == "fail":
                        resp = {"id": req_id, "ok": False, "error": "boom"}
                    elif cmd == "wrong_id":
                        resp = {"id": 999999, "ok": True}
                    elif cmd == "eof":
                        return
                    else:
                        resp = {"id": req_id, "ok": True, "cmd": cmd}
                    conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2)


def _ws_send_server_frame(conn: socket.socket, opcode: int, payload: bytes, fin: bool = True) -> None:
    b0 = (0x80 if fin else 0x00) | (opcode & 0x0F)
    length = len(payload)
    header = bytearray([b0])
    if length < 126:
        header.append(length)
    elif length <= 0xFFFF:
        header.append(126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(127)
        header.extend(struct.pack("!Q", length))
    conn.sendall(bytes(header) + payload)


def _ws_recv_exact(conn: socket.socket, buf: bytearray, n: int) -> bytes:
    while len(buf) < n:
        chunk = conn.recv(65536)
        if not chunk:
            raise EOFError("Client closed")
        buf.extend(chunk)
    out = bytes(buf[:n])
    del buf[:n]
    return out


def _ws_recv_client_frame(conn: socket.socket, buf: bytearray) -> tuple[bool, int, bool, bytes]:
    b0, b1 = _ws_recv_exact(conn, buf, 2)
    fin = bool(b0 & 0x80)
    opcode = b0 & 0x0F
    masked = bool(b1 & 0x80)
    length = b1 & 0x7F
    if length == 126:
        (length,) = struct.unpack("!H", _ws_recv_exact(conn, buf, 2))
    elif length == 127:
        (length,) = struct.unpack("!Q", _ws_recv_exact(conn, buf, 8))
    mask = _ws_recv_exact(conn, buf, 4) if masked else b""
    payload = _ws_recv_exact(conn, buf, length) if length else b""
    if masked:
        payload = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    return fin, opcode, masked, payload


class MockInspectorServer:
    def __init__(self) -> None:
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.bind(("127.0.0.1", 0))
        self._sock.listen(4)
        self.port = self._sock.getsockname()[1]
        self.seen_paths: list[str] = []
        self.seen_masked: list[bool] = []
        self.seen_pongs: list[bytes] = []
        self.seen_headers: list[dict[str, str]] = []
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except OSError:
                break
            t = threading.Thread(target=self._handle_conn, args=(conn,), daemon=True)
            t.start()

    def _handle_conn(self, conn: socket.socket) -> None:
        with conn:
            buf = bytearray()
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                buf.extend(chunk)
            idx = buf.find(b"\r\n\r\n")
            raw_hdr = bytes(buf[:idx]).decode("latin-1")
            del buf[: idx + 4]

            lines = raw_hdr.split("\r\n")
            method, path, _ = lines[0].split(" ", 2)
            self.seen_paths.append(path)
            headers: dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            self.seen_headers.append(headers)

            # Match RemoteInspectorHTTPServer::isTrustedRequest
            host = headers.get("host", "")
            origin = headers.get("origin", "")
            if not host.startswith(("127.0.0.1", "localhost", "[::1]")):
                conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                return
            if origin and origin != f"http://{host}":
                conn.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                return

            if method == "GET" and path == "/":
                html_body = (
                    "<html><head><title>Remote inspector</title></head><body>"
                    "<h1>Inspectable targets</h1><div id='targetlist'><table>"
                    "<tbody><tr>"
                    '<td class="data"><div class="targetname">Example &amp; Co</div>'
                    '<div class="targeturl">https://example.com/?a=1&amp;b=2</div></td>'
                    '<td class="input"><input type="button" value="Inspect" '
                    'onclick="window.open(\'Main.html?ws=\' + window.location.host + '
                    "'/socket/7/42/page', '_blank', 'location=no');\"></td>"
                    "</tr></tbody>"
                    "</table></div></body></html>"
                ).encode("utf-8")
                resp = (
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                    + f"Content-Length: {len(html_body)}\r\nConnection: close\r\n\r\n".encode("ascii")
                    + html_body
                )
                conn.sendall(resp)
                return

            if headers.get("upgrade", "").lower() == "websocket" and path.startswith("/socket/"):
                key = headers["sec-websocket-key"]
                accept = base64.b64encode(
                    hashlib.sha1((key + WS_GUID).encode("ascii")).digest()
                ).decode("ascii")
                resp_hdr = (
                    "HTTP/1.1 101 Switching Protocols\r\n"
                    "Upgrade: websocket\r\n"
                    "Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n"
                )
                proto = headers.get("sec-websocket-protocol")
                if proto:
                    resp_hdr += f"Sec-WebSocket-Protocol: {proto.split(',')[0].strip()}\r\n"
                resp_hdr += "\r\n"
                conn.sendall(resp_hdr.encode("ascii"))

                while True:
                    try:
                        fin, opcode, masked, payload = _ws_recv_client_frame(conn, buf)
                    except EOFError:
                        return
                    self.seen_masked.append(masked)
                    if opcode == 0x8:
                        _ws_send_server_frame(conn, 0x8, payload)
                        return
                    if opcode == 0xA:
                        self.seen_pongs.append(payload)
                        continue
                    if opcode == 0x1 and fin:
                        req = json.loads(payload.decode("utf-8"))
                        msg_id = req["id"]
                        req_method = req["method"]
                        params = req.get("params", {})

                        if req_method == "Test.fragmentedAndPing":
                            # Send async event + ping + fragmented JSON response
                            evt = json.dumps({"method": "Console.messageAdded", "params": {"text": "hi"}})
                            _ws_send_server_frame(conn, 0x1, evt.encode("utf-8"))
                            _ws_send_server_frame(conn, 0x9, b"hb-42")
                            full = json.dumps(
                                {"id": msg_id, "result": {"data": "A" * 300}}
                            ).encode("utf-8")
                            _ws_send_server_frame(conn, 0x1, full[:20], fin=False)
                            _ws_send_server_frame(conn, 0x0, full[20:180], fin=False)
                            _ws_send_server_frame(conn, 0x0, full[180:], fin=True)
                        elif req_method == "Test.large127":
                            big = "Z" * 70000
                            full = json.dumps(
                                {"id": msg_id, "result": {"size": len(big), "data": big}}
                            ).encode("utf-8")
                            _ws_send_server_frame(conn, 0x1, full)
                        elif req_method == "Test.closeTarget":
                            reason = struct.pack("!H", 1001) + b"Target closed"
                            _ws_send_server_frame(conn, 0x8, reason)
                            return
                        elif req_method == "Runtime.evaluate":
                            expr = params["expression"]
                            full = json.dumps(
                                {
                                    "id": msg_id,
                                    "result": {
                                        "result": {"type": "string", "value": f"eval:{expr}"},
                                        "wasThrown": False,
                                    },
                                }
                            ).encode("utf-8")
                            _ws_send_server_frame(conn, 0x1, full)
                        else:
                            full = json.dumps(
                                {"id": msg_id, "result": {"echo": req_method}}
                            ).encode("utf-8")
                            _ws_send_server_frame(conn, 0x1, full)

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2)


class TestZawraAuto(unittest.TestCase):
    def test_control_client_full_contract(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sock_path = os.path.join(tmp, "zawra.sock")
            server = MockControlServer(sock_path)
            try:
                with zawra_auto.ControlClient(sock_path, timeout=2.0) as client:
                    self.assertEqual(client.ping()["pong"], True)
                    st = client.state()
                    self.assertEqual(st["width"], 1280)
                    self.assertEqual(st["active_tab"], 0)
                    self.assertIn("viewport", st)

                    client.goto("https://zawra.test")
                    client.new_tab()
                    client.new_tab("https://tab2.test")
                    client.close_tab()
                    client.close_tab(1)
                    client.move(10, 20)
                    client.click(100, 200, button=3)
                    client.press_key(65293, modifiers=4)
                    client.type_text("hello")
                    client.quit()

                    with self.assertRaises(zawra_auto.ZawraControlError):
                        client.call("fail")

                with zawra_auto.ControlClient(sock_path, timeout=2.0) as client2:
                    with self.assertRaises(zawra_auto.ZawraControlError):
                        client2.call("eof")

                cmds = [(c["cmd"], {k: v for k, v in c.items() if k not in ("id", "cmd")}) for c in server.commands]
                self.assertEqual(cmds[0], ("ping", {}))
                self.assertEqual(cmds[2], ("navigate", {"url": "https://zawra.test"}))
                self.assertEqual(cmds[3], ("new_tab", {}))
                self.assertEqual(cmds[4], ("new_tab", {"url": "https://tab2.test"}))
                self.assertEqual(cmds[5], ("close_tab", {}))
                self.assertEqual(cmds[6], ("close_tab", {"index": 1}))
                self.assertEqual(cmds[7], ("pointer_move", {"x": 10, "y": 20}))
                self.assertEqual(cmds[8], ("pointer_click", {"x": 100, "y": 200, "button": 3}))
                self.assertEqual(cmds[9], ("key", {"keysym": 65293, "modifiers": 4}))
                self.assertEqual(cmds[10], ("key", {"text": "hello"}))
                self.assertEqual(cmds[11], ("quit", {}))
            finally:
                server.close()

    def test_inspector_client_handshake_frames_and_eval(self) -> None:
        server = MockInspectorServer()
        try:
            with zawra_auto.InspectorClient("127.0.0.1", server.port, timeout=2.0) as insp:
                targets = insp.list_targets()
                self.assertEqual(len(targets), 1)
                t = targets[0]
                self.assertEqual(t.connection_id, 7)
                self.assertEqual(t.target_id, 42)
                self.assertEqual(t.target_type, "page")
                self.assertEqual(t.name, "Example & Co")
                self.assertEqual(t.url, "https://example.com/?a=1&b=2")
                self.assertEqual(t.path, "/socket/7/42/page")

                insp.connect(t.path, subprotocol="inspector")
                # Fragmented + async event + ping/pong + 126-length payload
                frag_resp = insp.send("Test.fragmentedAndPing")
                self.assertEqual(frag_resp["result"]["data"], "A" * 300)
                self.assertEqual(len(insp.events), 1)
                self.assertEqual(insp.events[0]["method"], "Console.messageAdded")

                # 127-length payload (> 65535 bytes)
                big_resp = insp.send("Test.large127")
                self.assertEqual(big_resp["result"]["size"], 70000)
                self.assertEqual(len(big_resp["result"]["data"]), 70000)

                # Runtime.evaluate helper
                self.assertEqual(insp.eval_js("document.title"), "eval:document.title")

                # Server-initiated close (1001 Target closed)
                with self.assertRaises(zawra_auto.ZawraInspectorError) as ctx:
                    insp.send("Test.closeTarget")
                self.assertIn("1001", str(ctx.exception))

            self.assertTrue(all(server.seen_masked), "All client frames must be masked")
            self.assertIn(b"hb-42", server.seen_pongs)
        finally:
            server.close()

    def test_wait_for_and_cli(self) -> None:
        counter = {"n": 0}

        def pred() -> str:
            counter["n"] += 1
            return "ready" if counter["n"] >= 3 else ""

        self.assertEqual(zawra_auto.ZawraAuto.wait_for(pred, timeout=1.0, interval=0.01), "ready")
        with self.assertRaises(TimeoutError):
            zawra_auto.ZawraAuto.wait_for(lambda: False, timeout=0.05, interval=0.01)

        with tempfile.TemporaryDirectory() as tmp:
            sock_path = os.path.join(tmp, "cli.sock")
            server = MockControlServer(sock_path)
            try:
                rc = zawra_auto.main(["--socket", sock_path, "--cmd", "ping"])
                self.assertEqual(rc, 0)
            finally:
                server.close()




class SecurityAndScrollTests(unittest.TestCase):
    def test_id_mismatch_raises(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock_path = os.path.join(td, "ctrl.sock")
            srv = MockControlServer(sock_path)
            try:
                with zawra_auto.ControlClient(sock_path) as client:
                    with self.assertRaises(zawra_auto.ZawraControlError):
                        client.call("wrong_id")
            finally:
                srv.close()

    def test_cli_scroll_command(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sock_path = os.path.join(td, "ctrl.sock")
            srv = MockControlServer(sock_path)
            try:
                rc = zawra_auto.main([
                    "--socket", sock_path,
                    "--cmd", "scroll",
                    "--x", "120", "--y", "240",
                    "--dx", "1.5", "--dy", "-12.25",
                ])
                self.assertEqual(rc, 0)
                self.assertEqual(srv.commands[-1]["cmd"], "scroll")
                self.assertEqual(srv.commands[-1]["dy"], -12.25)
            finally:
                srv.close()


if __name__ == "__main__":
    unittest.main(verbosity=2)

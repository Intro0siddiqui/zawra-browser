#!/usr/bin/env python3
"""
Zawra Browser Headless Release Regression Gate (r1-r20+ invariants).

Zero external Python dependencies; runs against an extracted zawra-linux-x86_64
bundle directory (containing run-zawra.sh, bin/, lib/, share/).

Usage:
    python3 tools/ci_headless_regression.py /path/to/zawra-linux-x86_64
"""

import base64
import hashlib
import io
import json
import math
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import wave
import zlib


def run_zawra(run_sh, args, env_extra=None, unset_vars=None, timeout=25):
    env = os.environ.copy()
    for k in (unset_vars or []):
        env.pop(k, None)
    if env_extra:
        env.update(env_extra)
    t0 = time.monotonic()
    p = subprocess.run(
        [run_sh] + args,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=timeout,
    )
    return p.returncode, p.stdout, (time.monotonic() - t0) * 1000.0


def check_no_crash(out, label):
    for marker in ("SIGSEGV", "SIGABRT", "SIGBUS", "SIGSYS", "panicked at", "terminated by signal"):
        assert marker not in out, f"{label}: found {marker} in output:\n{out[-800:]}"


def ws_recv_frame(conn):
    hdr = conn.recv(2)
    if len(hdr) < 2:
        return None, None
    b1, b2 = hdr[0], hdr[1]
    op = b1 & 0x0F
    masked = (b2 & 0x80) != 0
    length = b2 & 0x7F
    if length == 126:
        length = struct.unpack("!H", conn.recv(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", conn.recv(8))[0]
    mask = conn.recv(4) if masked else b""
    pl = bytearray()
    while len(pl) < length:
        chunk = conn.recv(length - len(pl))
        if not chunk:
            break
        pl.extend(chunk)
    if masked:
        pl = bytes(b ^ mask[i % 4] for i, b in enumerate(pl))
    return op, bytes(pl)


def ws_send_frame(conn, op, pl):
    f = bytearray([0x80 | op])
    n = len(pl)
    if n < 126:
        f.append(n)
    elif n < 65536:
        f.append(126)
        f.extend(struct.pack("!H", n))
    else:
        f.append(127)
        f.extend(struct.pack("!Q", n))
    f.extend(pl)
    conn.sendall(bytes(f))


def ws_send_frame_masked(conn, op, pl):
    # Server-to-client frames MUST be unmasked (RFC 6455 §5.1); this helper
    # deliberately violates that so a strict client has to reject it.
    f = bytearray([0x80 | op, 0x80 | len(pl)])
    mask = b"\x11\x22\x33\x44"
    f.extend(mask)
    f.extend(bytes(b ^ mask[i % 4] for i, b in enumerate(pl)))
    conn.sendall(bytes(f))


class TestServer:
    def __init__(self, payload_bytes):
        self.payload_bytes = payload_bytes
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("0.0.0.0", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self.stop = False
        self.paths = []
        self.events = []
        self.ws_methods = []
        self.cookies_seen = []
        self.hosts = {}
        self.cookie_by_path = {}
        self.raw_lines = []
        self.auth_by_path = {}
        self.bodies = {}
        self.redirect_target = None
        # 0.5s 8 kHz mono sine WAV, generated in pure Python (no fixture files,
        # no gst-launch dependency on the CI runner).
        _buf = io.BytesIO()
        with wave.open(_buf, "wb") as _w:
            _w.setnchannels(1)
            _w.setsampwidth(2)
            _w.setframerate(8000)
            _w.writeframes(b"".join(
                struct.pack("<h", int(12000 * math.sin(2 * math.pi * 440 * i / 8000)))
                for i in range(4000)
            ))
        self.wav_bytes = _buf.getvalue()
        self.lock = threading.Lock()
        threading.Thread(target=self._loop, daemon=True).start()

    def _loop(self):
        while not self.stop:
            try:
                c, _ = self.sock.accept()
                threading.Thread(target=self._handle, args=(c,), daemon=True).start()
            except OSError:
                break

    def _handle(self, conn):
        try:
            conn.settimeout(5.0)
            req = b""
            while b"\r\n\r\n" not in req:
                c = conn.recv(4096)
                if not c:
                    return
                req += c
            head = req.split(b"\r\n\r\n", 1)[0].decode("latin1")
            lines = head.split("\r\n")
            parts = lines[0].split(" ")
            method = parts[0] if len(parts) >= 3 else ""
            path = parts[1] if len(parts) >= 3 else parts[0]
            hdrs = {
                k.strip().lower(): v.strip()
                for line in lines[1:]
                if ":" in line
                for k, v in [line.split(":", 1)]
            }
            _head_b, _sep, _body = req.partition(b"\r\n\r\n")
            _clen = int(hdrs.get("content-length", "0") or 0)
            while len(_body) < _clen:
                _chunk = conn.recv(65536)
                if not _chunk:
                    break
                _body += _chunk
            _body = _body[:_clen]
            _body_text = _body.decode("latin1")
            with self.lock:
                self.paths.append(path)
                self.raw_lines.append(lines[0] if lines else "")
                self.hosts[path] = hdrs.get("host", "")
                self.cookie_by_path[path] = hdrs.get("cookie", "")
                self.auth_by_path[path] = hdrs.get("authorization", "")
                self.bodies[path] = (method, _body_text)

            if path == "/ws-echo":
                with self.lock:
                    self.ws_methods.append(method)
                if method != "GET":
                    conn.sendall(b"HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                    return
                key = hdrs.get("sec-websocket-key", "")
                acc = base64.b64encode(
                    hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                ).decode()
                conn.sendall(
                    f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {acc}\r\n\r\n".encode()
                )
                while True:
                    op, pl = ws_recv_frame(conn)
                    if op is None or op == 8:
                        ws_send_frame(conn, 8, b"\x03\xe8")
                        break
                    if op in (1, 2):
                        ws_send_frame(conn, op, pl)
                return

            if path == "/ws.html":
                html = """<!doctype html><html><body><script>
const ws = new WebSocket("ws://" + location.host + "/ws-echo");
const got = [];
ws.onopen = () => {
  ws.send("hello");
  ws.send("");
  ws.send("M".repeat(300));
  ws.send("L".repeat(70000));
};
ws.onmessage = (e) => {
  got.push(e.data.length);
  if (got.length === 4) ws.close(1000, "done");
};
ws.onclose = (e) => fetch("/ev?ws_close=" + e.code + "&got=" + got.join(","));
ws.onerror = () => fetch("/ev?ws_err=1");
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path in ("/ws-masked", "/ws-badutf8", "/ws-bigping"):
                key = hdrs.get("sec-websocket-key", "")
                acc = base64.b64encode(
                    hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                ).decode()
                conn.sendall(
                    f"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {acc}\r\n\r\n".encode()
                )
                if path == "/ws-masked":
                    ws_send_frame_masked(conn, 1, b"MASKED-FROM-SERVER")
                elif path == "/ws-badutf8":
                    ws_send_frame(conn, 1, b"\xff\xfe")
                else:
                    ws_send_frame(conn, 9, b"P" * 126)  # ping control frame > 125 bytes
                    ws_send_frame(conn, 1, b"AFTER-PING")
                try:
                    ws_recv_frame(conn)
                except Exception:
                    pass
                return

            if path in ("/ws-masked.html", "/ws-badutf8.html", "/ws-bigping.html"):
                ep = path[:-5]
                tag = ep[1:].replace("-", "_")
                html = f"""<!doctype html><html><body><script>
const ws = new WebSocket("ws://" + location.host + "{ep}");
let got = false;
ws.onmessage = () => {{ got = true; }};
ws.onclose = (e) => fetch("/ev?{tag}=" + e.code + "&msg=" + got);
ws.onerror = () => {{}};
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path.startswith("/long/"):
                body = f"LEN={len(path)}".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: {len(body)}\r\n\r\n".encode()
                    + body
                )
                return

            if path == "/auth-basic":
                conn.sendall(
                    b"HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nWWW-Authenticate: Basic realm=\"zawra\"\r\nContent-Type: text/html\r\nContent-Length: 18\r\n\r\n<title>401</title>"
                )
                return

            if path == "/comp-chain.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  const r = await fetch('/chained-gzip');
  const t = await r.text();
  await fetch('/ev?ep=/chained-gzip&len=' + t.length);
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/comp.html":
                html = """<!doctype html><html><body><script>
(async () => {
  for (const ep of ['/raw-deflate', '/zlib-deflate', '/gzip', '/chunked']) {
    const r = await fetch(ep);
    const t = await r.text();
    await fetch('/ev?ep=' + ep + '&len=' + t.length);
  }
  for (const bad of ['/bad-deflate', '/bad-gzip']) {
    try {
      const r = await fetch(bad);
      const t = await r.text();
      await fetch('/ev?bad=' + bad + ':resolved:' + r.status + ':' + t.length);
    } catch (e) {
      await fetch('/ev?bad=' + bad + ':rejected');
    }
  }
})();
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/raw-deflate":
                c = zlib.compressobj(level=6, wbits=-15)
                d = c.compress(self.payload_bytes) + c.flush()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Encoding: deflate\r\nContent-Length: {len(d)}\r\n\r\n".encode()
                    + d
                )
                return

            if path == "/zlib-deflate":
                d = zlib.compress(self.payload_bytes)
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Encoding: deflate\r\nContent-Length: {len(d)}\r\n\r\n".encode()
                    + d
                )
                return

            if path == "/gzip":
                c = zlib.compressobj(level=6, wbits=31)
                d = c.compress(self.payload_bytes) + c.flush()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Encoding: gzip\r\nContent-Length: {len(d)}\r\n\r\n".encode()
                    + d
                )
                return

            if path == "/chunked":
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nTransfer-Encoding: chunked\r\n\r\n"
                )
                for i in range(0, len(self.payload_bytes), 1024):
                    ch = self.payload_bytes[i : i + 1024]
                    conn.sendall(f"{len(ch):x}\r\n".encode() + ch + b"\r\n")
                conn.sendall(b"0\r\n\r\n")
                return

            if path == "/bad-deflate":
                d = zlib.compress(b"B" * 8192)[:12] + b"\xff\xfe\xfd\x00\x99\x88\x77\x66"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Encoding: deflate\r\nContent-Length: {len(d)}\r\n\r\n".encode()
                    + d
                )
                return

            if path == "/bad-gzip":
                d = b"not_a_valid_gzip_stream"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Encoding: gzip\r\nContent-Length: {len(d)}\r\n\r\n".encode()
                    + d
                )
                return

            if path == "/persist-write":
                html = """<!doctype html><html><body><script>
(async () => {
  localStorage.setItem('ls_big', 'Z'.repeat(160000));
  localStorage.setItem('ls_nul', 'ab\\u0000cd');
  const db = await new Promise((res, rej) => {
    const r = indexedDB.open('alpha|pipe|db', 1);
    r.onupgradeneeded = () => {
      const s = r.result.createObjectStore('kv', {keyPath: 'id'});
      s.createIndex('by_code', 'code', {unique: true});
    };
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
  const tx = db.transaction('kv', 'readwrite');
  tx.objectStore('kv').put({id: 1, code: 'ALPHA', v: 'ok'});
  await new Promise(r => tx.oncomplete = r);
  let dupErr = 'none';
  try {
    await new Promise((res, rej) => {
      const tx2 = db.transaction('kv', 'readwrite');
      const r2 = tx2.objectStore('kv').put({id: 2, code: 'ALPHA', v: 'dup'});
      r2.onerror = (ev) => { ev.preventDefault(); rej(r2.error); };
      tx2.oncomplete = res;
      tx2.onerror = () => rej(tx2.error);
      tx2.onabort = () => rej(tx2.error || new Error('abort'));
    });
  } catch (e) { dupErr = e.name || String(e); }
  db.close();
  await new Promise(r => setTimeout(r, 150));
  const dbsAfterClose = await indexedDB.databases();
  await fetch('/ev?pw=' + encodeURIComponent(JSON.stringify({dupErr, dbsAfterClose})));
})();
</script></body></html>""".encode()
                hdrs_out = (
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n"
                    "Content-Type: text/html\r\n"
                    "Set-Cookie: jar_ok=r16_val; Max-Age=3600; Path=/\r\n"
                    "Set-Cookie: psl_bad=super; Domain=com; Path=/\r\n"
                    f"Content-Length: {len(html)}\r\n\r\n"
                ).encode()
                conn.sendall(hdrs_out + html)
                return

            if path == "/persist-read":
                with self.lock:
                    self.cookies_seen.append(hdrs.get("cookie", ""))
                html = """<!doctype html><html><body><script>
(async () => {
  const lsBig = localStorage.getItem('ls_big');
  const lsNul = localStorage.getItem('ls_nul');
  const dbsCold = await indexedDB.databases();
  const db = await new Promise((res, rej) => {
    const r = indexedDB.open('alpha|pipe|db', 1);
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
  const row = await new Promise((res) => {
    const tx = db.transaction('kv', 'readonly');
    const g = tx.objectStore('kv').get(1);
    g.onsuccess = () => res(g.result);
  });
  await fetch('/ev?pr=' + encodeURIComponent(JSON.stringify({
    docCookie: document.cookie,
    lsBigLen: lsBig ? lsBig.length : 0,
    lsNulOk: lsNul === 'ab\\u0000cd',
    dbsCold,
    row
  })));
})();
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/cl-dup":
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello")
                return

            if path == "/cl-conflict":
                # Smuggling probe: conflicting Content-Length values must be
                # rejected by the client, not silently resolved.
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nContent-Length: 9\r\n\r\nhello")
                return

            if path == "/cl.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  try { const t = await (await fetch('/cl-dup')).text(); await fetch('/ev?cldup=' + t.length); }
  catch (e) { await fetch('/ev?cldup=rejected'); }
  try { const t = await (await fetch('/cl-conflict')).text(); await fetch('/ev?clconf=' + t.length); }
  catch (e) { await fetch('/ev?clconf=rejected'); }
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/chained-gzip":
                c1 = zlib.compressobj(level=6, wbits=31)
                inner = c1.compress(self.payload_bytes) + c1.flush()
                c2 = zlib.compressobj(level=6, wbits=31)
                outer = c2.compress(inner) + c2.flush()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Encoding: gzip, gzip\r\nContent-Length: {len(outer)}\r\n\r\n".encode()
                    + outer
                )
                return

            if path == "/echo-request.html":
                html = f"""<!doctype html><html><body><script>
(async () => {{
  const r = await fetch('/ev?hostseent=' + encodeURIComponent(location.host));
  await r.text();
}})();
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/cookies2-write":
                html = """<!doctype html><html><body><script>
document.cookie = 'lax_c=LV; Path=/; SameSite=Lax';
document.cookie = 'strict_c=SV; Path=/; SameSite=Strict';
document.cookie = '__Secure-sec_c=SEC; Path=/; Secure';
document.cookie = '__Host-host_c=HOST; Path=/; Secure';
document.cookie = 'bad_none=BN; Path=/; SameSite=None';
document.cookie = 'ok_none=ON; Path=/; SameSite=None; Secure';
document.cookie = 'persist_c=PC; Path=/; Max-Age=3600';
fetch('/ev?cw=' + encodeURIComponent(document.cookie));
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/cookies2-read":
                html = b"""<!doctype html><html><body><script>
fetch('/ev?cr=' + encodeURIComponent(document.cookie));
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/cache-secret":
                body = b"<!doctype html><html><head><title>cache-secret</title></head><body>cacheable-response-body</body></html>"
                resp = (
                    "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\n"
                    "Cache-Control: public, max-age=3600\r\n"
                    "ETag: \"r19-cache-v1\"\r\n"
                    "Last-Modified: Mon, 01 Jan 2024 00:00:00 GMT\r\n"
                    f"Content-Length: {len(body)}\r\n\r\n"
                ).encode() + body
                conn.sendall(resp)
                return

            if path == "/ss-write":
                html = b"""<!doctype html><html><body><script>
fetch('/echo?ss=same').then(r => r.text()).then(t => fetch('/ev?ss_same=' + encodeURIComponent(t)));
</script></body></html>"""
                hdrs_out = (
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n"
                    "Content-Type: text/html\r\n"
                    "Set-Cookie: ss_strict=1; Max-Age=3600; Path=/; SameSite=Strict\r\n"
                    "Set-Cookie: ss_lax=1; Max-Age=3600; Path=/; SameSite=Lax\r\n"
                    "Set-Cookie: ss_default=1; Max-Age=3600; Path=/\r\n"
                    f"Content-Length: {len(html)}\r\n\r\n"
                ).encode()
                conn.sendall(hdrs_out + html)
                return

            if path.startswith("/echo?ss="):
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\n"
                    b"Content-Type: text/plain\r\nContent-Length: 2\r\n\r\nok"
                )
                return

            if path == "/ss-cross":
                html = f"""<!doctype html><html><body>
<iframe src="http://127.0.0.1:{self.port}/ss-frame"></iframe>
<script>
fetch('http://127.0.0.1:{self.port}/echo?ss=cross')
  .then(r => r.text())
  .then(t => fetch('/ev?ss_cross_done=' + encodeURIComponent(t)))
  .catch(e => fetch('/ev?ss_cross_err=' + encodeURIComponent(e.name || String(e))));
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/ss-frame":
                html = b"""<!doctype html><html><body><script>
fetch('/ev?ssdom=' + encodeURIComponent(document.cookie));
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/tone.wav":
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: audio/wav\r\n"
                    b"Accept-Ranges: bytes\r\nContent-Length: " + str(len(self.wav_bytes)).encode() + b"\r\n\r\n" + self.wav_bytes
                )
                return

            if path == "/find-gate.html":
                html = b"<!doctype html><html><body><p>ZAWRA_FIND_NEEDLE</p><p>ZAWRA_FIND_NEEDLE</p><p>ZAWRA_FIND_NEEDLE</p></body></html>"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path.startswith("/sw-report"):
                with self.lock:
                    self.events.append(path)
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok")
                return

            if path == "/sw.js":
                js = b"""
self.addEventListener('install', e => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', e => {
  if (new URL(e.request.url).pathname === '/sw-intercepted') {
    e.respondWith(new Response('ZAWRA_SW_OK', { headers: { 'Content-Type': 'text/plain' } }));
  }
});
"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/javascript\r\nContent-Length: {len(js)}\r\n\r\n".encode()
                    + js
                )
                return

            if path == "/sw-test.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  if (!('serviceWorker' in navigator)) {
    await fetch('/sw-report?status=unsupported');
    return;
  }
  try {
    const reg = await navigator.serviceWorker.register('/sw.js', { scope: '/' });
    await navigator.serviceWorker.ready;
    const regs = await navigator.serviceWorker.getRegistrations();
    await fetch('/sw-report?status=registered&count=' + regs.length);
  } catch (e) {
    await fetch('/sw-report?status=error&msg=' + encodeURIComponent(String(e)));
  }
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/sw-check.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  const regs = await navigator.serviceWorker.getRegistrations();
  const r = await fetch('/sw-intercepted').then(x => x.text()).catch(() => 'MISS');
  await fetch('/sw-report?persisted=' + regs.length + '&body=' + encodeURIComponent(r));
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/av.html":
                html = b"""<!doctype html><title>av</title>
<audio id="a"></audio>
<video id="v" muted></video>
<script>
function wire(el, durKey, errKey) {
  let done = false;
  const report = () => {
    if (done) return;
    done = true;
    fetch('/ev?' + durKey + '=' + el.duration.toFixed(1));
  };
  el.addEventListener('loadedmetadata', report);
  el.addEventListener('error', () => {
    const code = el.error ? el.error.code : 0;
    const msg = el.error ? el.error.message : '';
    fetch('/ev?' + errKey + '=' + code + '&msg=' + encodeURIComponent(msg));
  });
  return report;
}
const reportA = wire(a, 'avdur', 'averr');
const reportV = wire(v, 'vdur', 'verr');
a.src = '/tone.wav';
v.src = '/tone.wav';
if (a.readyState >= 1) reportA();
if (v.readyState >= 1) reportV();
</script>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/redir-chain":
                conn.sendall(b"HTTP/1.1 302 Found\r\nConnection: close\r\nLocation: /redir-chain2\r\nContent-Length: 0\r\n\r\n")
                return

            if path == "/redir-chain2":
                conn.sendall(
                    f"HTTP/1.1 301 Moved Permanently\r\nConnection: close\r\nLocation: http://127.0.0.1:{self.port}/redir-final\r\nContent-Length: 0\r\n\r\n".encode()
                )
                return

            if path == "/redir-final":
                html = b"<!doctype html><html><body><script>fetch('/ev?redirfinal=ok');</script></body></html>"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/postred.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  try {
    const r = await fetch('/p307', {method: 'POST', body: 'PAYLOAD307'});
    fetch('/ev?postred=' + encodeURIComponent(await r.text()));
  } catch (e) { fetch('/ev?postred_err=' + (e.name || String(e))); }
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/p307":
                conn.sendall(b"HTTP/1.1 307 Temporary Redirect\r\nConnection: close\r\nLocation: /post-echo\r\nContent-Length: 0\r\n\r\n")
                return

            if path == "/post-echo":
                body = f"method={method} body={_body_text}".encode()
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: "
                    + str(len(body)).encode() + b"\r\n\r\n" + body
                )
                return

            if path == "/status.html":
                html = b"""<!doctype html><html><body><script>
(async () => {
  const a = await fetch('/st201');
  const b = await fetch('/st404');
  const p = await (await fetch('/post-echo', {method: 'POST', body: 'directbody'})).text();
  fetch('/ev?status=' + a.status + ':' + a.headers.get('x-zawra-test') + ':' + b.status
        + '&post=' + encodeURIComponent(p));
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/st201":
                conn.sendall(b"HTTP/1.1 201 Created\r\nConnection: close\r\nX-Zawra-Test: yes\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\ncreated")
                return

            if path == "/st404":
                conn.sendall(b"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 4\r\n\r\nnope")
                return

            if path == "/ck-write":
                html = b"""<!doctype html><html><body><script>
fetch('/ev?ckdom=' + encodeURIComponent(document.cookie));
</script></body></html>"""
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\n"
                    b"Set-Cookie: httponly_c=HV; HttpOnly; Max-Age=3600; Path=/\r\n"
                    b"Set-Cookie: secure_c=SV; Secure; Max-Age=3600; Path=/\r\n"
                    b"Set-Cookie: expired_c=EV; Expires=Wed, 01 Jan 1970 00:00:00 GMT; Path=/\r\n"
                    b"Set-Cookie: del_c=DV; Max-Age=3600; Path=/\r\n"
                    b"Set-Cookie: plain_c=PV; Max-Age=3600; Path=/\r\n"
                    b"Content-Length: " + str(len(html)).encode() + b"\r\n\r\n" + html
                )
                return

            if path == "/ck-del":
                html = b"<!doctype html><html><body>delete</body></html>"
                conn.sendall(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\n"
                    b"Set-Cookie: del_c=; Max-Age=0; Path=/\r\n"
                    b"Content-Length: " + str(len(html)).encode() + b"\r\n\r\n" + html
                )
                return

            if path == "/ck-read":
                html = b"""<!doctype html><html><body><script>
fetch('/ev?ckread=' + encodeURIComponent(document.cookie));
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/cors.html":
                html = f"""<!doctype html><html><body><script>
(async () => {{
  try {{ await (await fetch('http://127.0.0.1:{self.port}/noacao')).text(); fetch('/ev?cors=accepted'); }}
  catch (e) {{ fetch('/ev?cors=rejected:' + (e.name || 'err')); }}
  try {{ await (await fetch('http://127.0.0.1:{self.port}/acao')).text(); fetch('/ev?corsacao=accepted'); }}
  catch (e) {{ fetch('/ev?corsacao=rejected'); }}
}})();
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/noacao":
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok")
                return

            if path == "/acao":
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok")
                return

            if path == "/auth-echo-cred":
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok")
                return

            if path.startswith("/hist.html"):
                html = b"<!doctype html><html><head><title>histtoken-r19</title></head><body>history seed</body></html>"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/download":
                body = b"DOWNLOAD-PAYLOAD-123"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=r15_dl.txt\r\nContent-Length: {len(body)}\r\n\r\n".encode()
                    + body
                )
                return

            if path.startswith("/redir-file"):
                target = self.redirect_target or "file:///etc/passwd"
                conn.sendall(
                    f"HTTP/1.1 302 Found\r\nConnection: close\r\nLocation: {target}\r\nContent-Length: 0\r\n\r\n".encode()
                )
                return

            if path.startswith("/idb-put"):
                val = {"1": "one", "2": "two", "3": "three"}.get(path[-1], "?")
                html = f"""<!doctype html><html><body><script>
(async () => {{
  const db = await new Promise((res, rej) => {{
    const r = indexedDB.open('l0db', 1);
    r.onupgradeneeded = () => r.result.createObjectStore('kv', {{keyPath: 'id'}});
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  }});
  const tx = db.transaction('kv', 'readwrite');
  tx.objectStore('kv').put({{id: 1, v: '{val}'}});
  await new Promise(r => tx.oncomplete = r);
  db.close();
  await fetch('/ev?idbput={val}');
}})();
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/idb-get":
                html = b"""<!doctype html><html><body><script>
(async () => {
  const db = await new Promise((res, rej) => {
    const r = indexedDB.open('l0db', 1);
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
  const tx = db.transaction('kv', 'readonly');
  const g = tx.objectStore('kv').get(1);
  g.onsuccess = () => fetch('/ev?idbgot=' + g.result.v);
})();
</script></body></html>"""
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/observers.html":
                html = """<!doctype html><html><body>
<div id="box" style="width:100px;height:100px;background:#333;">hi</div>
<script>
let ro=false, io=false, raf=false;
new ResizeObserver(() => { ro=true; check(); }).observe(document.getElementById('box'));
new IntersectionObserver(() => { io=true; check(); }).observe(document.getElementById('box'));
requestAnimationFrame(() => { raf=true; check(); });
let sent=false;
function check(){
  if (!sent && ro && io && raf) {
    sent=true;
    fetch('/ev?obs=ok');
  }
}
</script></body></html>""".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path == "/loop":
                conn.sendall(
                    f"HTTP/1.1 302 Found\r\nConnection: close\r\nLocation: http://127.0.0.1:{self.port}/loop\r\nContent-Length: 0\r\n\r\n".encode()
                )
                return

            if path == "/rec.html":
                html = b"<!doctype html><html><body><script>try{function f(){return f();}f();}catch(e){fetch('/ev?rec='+e.name);}</script></body></html>"
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html\r\nContent-Length: {len(html)}\r\n\r\n".encode()
                    + html
                )
                return

            if path.startswith("/ev?"):
                with self.lock:
                    self.events.append(path)
                conn.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok")
                return

            conn.sendall(b"HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def close(self):
        self.stop = True
        self.sock.close()


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} /path/to/zawra-linux-x86_64", file=sys.stderr)
        return 2
    root = os.path.abspath(sys.argv[1])
    run_sh = os.path.join(root, "run-zawra.sh")
    assert os.path.isfile(run_sh), f"Missing {run_sh}"

    scratch = tempfile.mkdtemp(prefix="zawra_ci_reg_")
    payload_text = ("Hello-Zawra-CI-café-日本語-🚀-" * 500).encode("utf-8")
    expected_js_chars = len(payload_text.decode("utf-8").encode("utf-16-le")) // 2
    srv = TestServer(payload_text)

    results = []

    def record(name, fn):
        t0 = time.monotonic()
        fn()
        dt = (time.monotonic() - t0) * 1000.0
        results.append((name, "PASS", dt))
        print(f"[PASS] {name} ({dt:.0f}ms)")

    try:
        # 1. Binary & dependency hygiene
        def test_hygiene():
            libs = os.listdir(os.path.join(root, "lib"))
            bad = [x for x in libs if "soup" in x.lower() or "sqlite" in x.lower()]
            assert not bad, f"Unexpected soup/sqlite libs: {bad}"
            for rel in (
                "bin/zawra",
                "lib/libWPEWebKit-2.0.so",
                "bin/.WPEWebProcess.bin",
                "bin/.WPENetworkProcess.bin",
                "lib/libWPEInjectedBundle.so",
            ):
                p = subprocess.run(
                    ["readelf", "-d", os.path.join(root, rel)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                )
                for line in p.stdout.splitlines():
                    if "NEEDED" in line:
                        low = line.lower()
                        assert "soup" not in low and "sqlite" not in low, f"{rel} has {line}"
                nmd = subprocess.run(
                    ["nm", "-D", "--defined-only", os.path.join(root, rel)],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                )
                leaks = [l for l in nmd.stdout.splitlines() if " zrt_" in l or " zr_" in l]
                assert not leaks, f"{rel} leaks dynamic zrt/zr symbols: {leaks[:5]}"

        record("1. Binary hygiene (0 libsoup/libsqlite3, 0 zrt/zr leaks)", test_hygiene)

        # 2. Legacy ZAWRA_PROFILE wrapper + ZAWRA_DEBUG>=64B
        def test_env_profile():
            leg = os.path.join(scratch, "legacy_prof")
            rc, out, _ = run_zawra(
                run_sh,
                ["--headless", "--smoke", "about:blank"],
                env_extra={"ZAWRA_PROFILE": leg, "ZAWRA_DEBUG": "D" * 70},
                unset_vars=["ZAWRA_PROFILE_DIR"],
            )
            check_no_crash(out, "legacy_profile")
            assert rc == 0, f"RC={rc}"
            assert f"Profile: {leg}" in out, f"Wrapper ignored ZAWRA_PROFILE:\n{out[:400]}"
            assert os.path.exists(os.path.join(leg, "zawra_db"))

        record("2. ZAWRA_PROFILE wrapper & ZAWRA_DEBUG (>=64B)", test_env_profile)

        # 3. Dual-writer BrowserDB lock
        def test_dual_lock():
            dp = os.path.join(scratch, "dual_prof")
            os.makedirs(dp, exist_ok=True)
            env = os.environ.copy()
            env["ZAWRA_PROFILE_DIR"] = dp
            # 600 frames (~10s) + 1s stagger: on slow CI runners the second
            # instance's NetworkProcess must spawn while the first still
            # holds the writer lock, otherwise there is no contention to
            # observe (90 frames/0.25s was racy on 4-core runners).
            p1 = subprocess.Popen([run_sh, "--headless", "--frames=600", "about:blank"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            time.sleep(1.0)
            p2 = subprocess.Popen([run_sh, "--headless", "--frames=600", "about:blank"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            o1, _ = p1.communicate(timeout=25)
            o2, _ = p2.communicate(timeout=25)
            check_no_crash(o1, "dual_p1")
            check_no_crash(o2, "dual_p2")
            assert p1.returncode == 0 and p2.returncode == 0
            assert "falling back to open_without_locking" not in o2, "Unsafe unlocked writer fallback!"
            assert "no unlocked fallback" in o2 or "no unlocked fallback" in o1, "Expected lock-skip message"

        record("3. Dual-writer BrowserDB lock", test_dual_lock)

        # 4. 16 KiB URLs
        def test_long_urls():
            for total_len, expected_path_len in ((12000, 12000), (16384, 16384), (20000, 16384)):
                prefix = f"http://127.0.0.1:{srv.port}/long/"
                url = prefix + "a" * (total_len - len(prefix))
                with srv.lock:
                    srv.paths.clear()
                rc, out, _ = run_zawra(
                    run_sh,
                    ["--headless", "--frames=60", url],
                    env_extra={"ZAWRA_PROFILE_DIR": os.path.join(scratch, f"u_{total_len}")},
                )
                check_no_crash(out, f"url_{total_len}")
                assert rc == 0
                origin_len = len(f"http://127.0.0.1:{srv.port}")
                got = len(srv.paths[0]) if srv.paths else 0
                assert got == expected_path_len - origin_len, f"URL {total_len}: got path {got}, expected {expected_path_len - origin_len}"

        record("4. 16 KiB URLs (12K, 16K, 20K cap)", test_long_urls)

        # 5. Compression + corrupted deflate/gzip rejection
        def test_compression():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=120", f"http://127.0.0.1:{srv.port}/comp.html"],
                env_extra={"ZAWRA_PROFILE_DIR": os.path.join(scratch, "comp")},
            )
            check_no_crash(out, "compression")
            assert rc == 0
            evs = list(srv.events)
            for ep in ("/raw-deflate", "/zlib-deflate", "/gzip", "/chunked"):
                assert f"/ev?ep={ep}&len={expected_js_chars}" in evs, f"Missing/mismatch for {ep}: {evs}"
            assert "/ev?bad=/bad-deflate:rejected" in evs, f"Corrupt deflate was not rejected: {evs}"
            assert "/ev?bad=/bad-gzip:rejected" in evs, f"Corrupt gzip was not rejected: {evs}"

        record("5. Compression (raw/zlib deflate, gzip, chunked, corrupt rejection)", test_compression)

        # 6. Strict RFC 6455 WebSocketTaskZawra
        def test_websocket():
            with srv.lock:
                srv.events.clear()
                srv.ws_methods.clear()
            rc, out, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=150", f"http://127.0.0.1:{srv.port}/ws.html"],
                env_extra={"ZAWRA_PROFILE_DIR": os.path.join(scratch, "ws")},
            )
            check_no_crash(out, "websocket")
            assert rc == 0
            assert srv.ws_methods == ["GET"], f"Invalid WS HTTP method(s): {srv.ws_methods}"
            assert "/ev?ws_close=1000&got=5,0,300,70000" in srv.events, f"WS echo failed: {srv.events}"

        record("6. WebSocketTaskZawra (strict GET + 0/5/300/70K echo + close 1000)", test_websocket)

        # 7. Persistence across restarts (Cookies + libpsl + LS + IDB)
        def test_persistence():
            pdir = os.path.join(scratch, "persist")
            with srv.lock:
                srv.events.clear()
                srv.cookies_seen.clear()
            rc1, out1, _ = run_zawra(run_sh, ["--headless", "--frames=180", f"http://127.0.0.1:{srv.port}/persist-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out1, "persist_w")
            assert rc1 == 0
            pw = [json.loads(urllib.parse.unquote(e.split("pw=", 1)[1])) for e in srv.events if "pw=" in e]
            assert pw, f"persist-write did not report: {srv.events}\nOUT:\n{out1[-1200:]}"
            assert pw[0]["dupErr"] == "ConstraintError", f"IDB unique index failed: {pw[0]}"
            assert pw[0]["dbsAfterClose"] == [{"name": "alpha|pipe|db", "version": 1}], f"IDB databases() after close failed: {pw[0]}"

            with srv.lock:
                srv.events.clear()
            rc2, out2, _ = run_zawra(run_sh, ["--headless", "--frames=150", f"http://127.0.0.1:{srv.port}/persist-read"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out2, "persist_r")
            assert rc2 == 0
            pr = [json.loads(urllib.parse.unquote(e.split("pr=", 1)[1])) for e in srv.events if "pr=" in e]
            assert pr, f"persist-read did not report: {srv.events}"
            d = pr[0]
            assert srv.cookies_seen and "jar_ok=r16_val" in srv.cookies_seen[0] and "psl_bad" not in srv.cookies_seen[0], f"Cookie jar/libpsl failed: {srv.cookies_seen}"
            assert d["lsBigLen"] == 160000 and d["lsNulOk"] is True, f"localStorage failed: {d}"
            assert d["dbsCold"] == [{"name": "alpha|pipe|db", "version": 1}], f"IDB cold databases() failed: {d}"
            assert d["row"] == {"id": 1, "code": "ALPHA", "v": "ok"}, f"IDB row failed: {d}"

        record("7. Persistence (Cookies + libpsl + LS >128K/NUL + IDB)", test_persistence)

        # 8. Observers in auto-headless + file:// + resilience
        def test_observers_and_resilience():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(
                run_sh,
                ["--frames=90", f"http://127.0.0.1:{srv.port}/observers.html"],
                env_extra={"ZAWRA_PROFILE_DIR": os.path.join(scratch, "obs"), "DISPLAY": "", "WAYLAND_DISPLAY": ""},
            )
            check_no_crash(out, "auto_headless")
            assert rc == 0 and "/ev?obs=ok" in srv.events, f"Auto-headless observers failed: {srv.events}"

            fhtml = os.path.join(scratch, "local.html")
            with open(fhtml, "w") as f:
                f.write(f"<!doctype html><html><body><script>fetch('http://127.0.0.1:{srv.port}/ev?file=ok');</script></body></html>")
            with srv.lock:
                srv.events.clear()
            rc_f, out_f, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"file://{fhtml}"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "file")})
            check_no_crash(out_f, "file_task")
            assert rc_f == 0 and "/ev?file=ok" in srv.events

            for lbl, url in (("loop", f"http://127.0.0.1:{srv.port}/loop"), ("rec", f"http://127.0.0.1:{srv.port}/rec.html")):
                rc_r, out_r, _ = run_zawra(run_sh, ["--headless", "--frames=60", url], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, lbl)})
                check_no_crash(out_r, lbl)
                assert rc_r == 0

        record("8. Auto-headless observers + file:// + loop/recursion resilience", test_observers_and_resilience)

        # 9. Session cookies must not survive restart (RFC 6265 §5.3);
        #    persistent (Max-Age) cookies must.
        def test_session_cookies():
            pdir = os.path.join(scratch, "sess")
            with srv.lock:
                srv.events.clear()
            rc1, out1, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/persist-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out1, "sess_w")
            assert rc1 == 0
            # persist-write sets jar_ok with Max-Age now; also set a pure session cookie via cookies2-write.
            rc2, out2, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/cookies2-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out2, "sess_w2")
            assert rc2 == 0
            with srv.lock:
                srv.events.clear()
                srv.cookie_by_path.clear()
            rc3, out3, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/persist-read"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out3, "sess_r")
            assert rc3 == 0
            seen = srv.cookie_by_path.get("/persist-read", "")
            assert "jar_ok=r16_val" in seen, f"persistent cookie lost: {seen!r}"
            for session_cookie in ("lax_c=", "strict_c=", "ok_none="):
                assert session_cookie not in seen, f"session cookie survived restart: {session_cookie} in {seen!r}"

        record("9. Session cookies dropped on restart, persistent kept", test_session_cookies)

        # 10. Cookie prefixes + SameSite=None requires Secure (in-session).
        def test_cookie_prefixes():
            pdir = os.path.join(scratch, "prefix")
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/cookies2-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "prefix")
            assert rc == 0
            cw = [urllib.parse.unquote(e.split("cw=", 1)[1]) for e in srv.events if "cw=" in e]
            assert cw, f"no cookie report: {srv.events}"
            jar = cw[0]
            # over plain http: __Secure-/__Host- must be rejected, SameSite=None
            # without Secure rejected too.
            assert "__Secure-" not in jar, f"__Secure- accepted over http: {jar}"
            assert "__Host-" not in jar, f"__Host- accepted over http: {jar}"
            assert "bad_none" not in jar, f"SameSite=None without Secure accepted: {jar}"
            # ...while the valid cookies must still be stored.
            for good in ("lax_c=LV", "strict_c=SV", "persist_c=PC"):
                assert good in jar, f"valid cookie {good} missing: {jar}"

        record("10. Cookie prefixes & SameSite=None on insecure origin", test_cookie_prefixes)

        # 11. 401 Basic auth must not hang (r17 regression); completes within timeout.
        def test_auth_no_hang():
            rc, out, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=60", f"http://127.0.0.1:{srv.port}/auth-basic"],
                {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "auth")},
                timeout=20,
            )
            check_no_crash(out, "auth")
            assert rc == 0, f"auth navigation hung/failed rc={rc}"
            assert "Frame loop finished" in out, "auth run did not reach frame loop end (hang?)"

        record("11. 401 Basic auth does not hang headless", test_auth_no_hang)

        # 12. 302 -> file:// must not crash and must not load the local file.
        def test_redirect_to_file():
            target = os.path.join(scratch, "redir_target.html")
            with open(target, "w") as f:
                f.write(f"<!doctype html><script>fetch('http://127.0.0.1:{srv.port}/ev?redir_file=executed');</script>")
            srv.redirect_target = "file://" + target
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://127.0.0.1:{srv.port}/redir-file"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "redirfile")})
            check_no_crash(out, "redirect_file")
            assert rc == 0
            assert not any(e.startswith("/ev?redir_file=") for e in srv.events), f"redirect to file:// was followed: {srv.events}"

        record("12. 302 to file:// does not crash or load", test_redirect_to_file)

        # 13. Duplicate identical Content-Length accepted; conflicting rejected.
        def test_content_length():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/cl.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "cl")})
            check_no_crash(out, "cl")
            assert rc == 0
            evs = list(srv.events)
            assert "/ev?cldup=5" in evs, f"identical duplicate Content-Length not accepted: {evs}"
            assert "/ev?clconf=rejected" in evs, f"conflicting Content-Length body was accepted: {evs}"

        record("13. Duplicate Content-Length: identical OK, conflict rejected", test_content_length)

        # 14. Chained Content-Encoding decodes correctly.
        def test_chained_encoding():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/comp-chain.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "chain")})
            check_no_crash(out, "chained")
            assert rc == 0
            evs = list(srv.events)
            assert f"/ev?ep=/chained-gzip&len={expected_js_chars}" in evs, f"chained gzip,gzip not decoded: {evs}"

        record("14. Chained Content-Encoding (gzip, gzip)", test_chained_encoding)

        # 15. Host header carries non-default port.
        def test_host_header():
            with srv.lock:
                srv.hosts.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://127.0.0.1:{srv.port}/echo-request.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "host")})
            check_no_crash(out, "host_header")
            assert rc == 0
            got = srv.hosts.get("/echo-request.html", "")
            assert got == f"127.0.0.1:{srv.port}", f"Host header missing non-default port: {got!r}"

        record("15. Host header includes non-default port", test_host_header)

        # 16. FIFO file:// must not hang.
        def test_fifo_no_hang():
            fifo = os.path.join(scratch, "pipe.fifo")
            os.mkfifo(fifo)
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=45", f"file://{fifo}"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "fifo")}, timeout=25)
            check_no_crash(out, "fifo")
            assert rc == 0, f"fifo hung/failed rc={rc}"
            assert "Frame loop finished" in out

        record("16. file:// FIFO does not hang", test_fifo_no_hang)

        # 17. --width=0 / --height=0 / oversized extents must not SIGSEGV.
        def test_zero_extent():
            for flag in ("--width=0", "--height=0", "--width=16385", "--height=16385"):
                rc, out, _ = run_zawra(run_sh, ["--headless", flag, "--frames=30", "about:blank"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "zero")})
                check_no_crash(out, f"extent {flag}")
                # Invalid extents are rejected by the shell (non-zero exit), never built.
                assert rc != 0, f"{flag} was accepted (rc={rc})"

        record("17. Zero/oversized width/height rejected, no SIGSEGV", test_zero_extent)

        # 18. Credentials in URLs must not reach stderr or profile files (WALs,
        #     disk-cache records). The cacheable route exercises WebKitCache's
        #     record key/header serialization path.
        def test_userinfo_not_logged():
            pdir = os.path.join(scratch, "userinfo")
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://user:s3cretpw@127.0.0.1:{srv.port}/cache-secret"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "userinfo")
            assert "s3cretpw" not in out, f"credentials leaked to output: {[l for l in out.splitlines() if 's3cretpw' in l][:3]}"
            leaks = []
            for base, _, files in os.walk(pdir):
                for fn in files:
                    fp = os.path.join(base, fn)
                    try:
                        with open(fp, "rb") as fh:
                            if b"s3cretpw" in fh.read():
                                leaks.append(fp)
                    except OSError:
                        pass
            assert not leaks, f"credentials persisted in profile files: {leaks}"

        record("18. URL credentials not in stderr/profile WALs/disk cache", test_userinfo_not_logged)

        # 19. Direct navigation to Content-Disposition attachment downloads.
        def test_download():
            dl_dir = os.path.join(scratch, "downloads")
            os.makedirs(dl_dir, exist_ok=True)
            # Downloads go to $XDG_DOWNLOAD_DIR/$HOME/Downloads (z-runtime dirs).
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/download"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "dl"), "XDG_DOWNLOAD_DIR": dl_dir})
            check_no_crash(out, "download")
            assert rc == 0
            found = []
            for base, _, files in os.walk(scratch):
                for fn in files:
                    if fn.startswith("r15_dl"):
                        found.append(os.path.join(base, fn))
            assert found, f"no downloaded file r15_dl* anywhere under {scratch}"
            with open(found[0], "rb") as fh:
                assert b"DOWNLOAD-PAYLOAD-123" in fh.read(), "downloaded content mismatch"

        record("19. Content-Disposition attachment navigates to download", test_download)

        # 20. Bundled GStreamer plugins present (media playback closure).
        def test_gstreamer_plugins():
            gst = os.path.join(root, "lib", "gstreamer-1.0")
            assert os.path.isdir(gst), f"missing {gst}"
            plugins = [p for p in os.listdir(gst) if p.endswith(".so")]
            assert len(plugins) >= 20, f"only {len(plugins)} GStreamer plugins bundled"
            assert not any("soup" in p for p in plugins), "libsoup-dependent plugin bundled"
            with open(os.path.join(root, "run-zawra.sh")) as fh:
                wrapper = fh.read()
            assert "export GST_PLUGIN_SYSTEM_PATH_1_0=" in wrapper, \
                "run-zawra.sh must override GST_PLUGIN_SYSTEM_PATH_1_0"
            assert "export GST_PLUGIN_PATH_1_0=" not in wrapper, \
                "run-zawra.sh must not export GST_PLUGIN_PATH_1_0 (host dirs stay scanned)"

        record("20. GStreamer plugins bundled (>=20, no soup, system path)", test_gstreamer_plugins)

        # 21. WS strictness: masked server frames, invalid UTF-8, oversized ping.
        def test_ws_strict():
            for tag, page in (("ws_masked", "ws-masked"), ("ws_badutf8", "ws-badutf8"), ("ws_bigping", "ws-bigping")):
                with srv.lock:
                    srv.events.clear()
                rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=120", f"http://127.0.0.1:{srv.port}/{page}.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, tag)})
                check_no_crash(out, tag)
                assert rc == 0
                evs = [e for e in srv.events if e.startswith(f"/ev?{tag}=")]
                assert evs, f"{tag}: no close report: {srv.events}"
                code = int(evs[0].split("=")[1].split("&")[0])
                assert code in (1002, 1006, 1007) and evs[0].endswith("msg=false"), f"{tag} not rejected: {evs[0]}"

        record("21. WS rejects masked/UTF-8/oversized-ping frames", test_ws_strict)

        # 22. IDB newest value must survive repeated cold restarts (L0 order).
        def test_idb_restart_order():
            pdir = os.path.join(scratch, "idb_restart")
            for n, val in (("1", "one"), ("2", "two"), ("3", "three")):
                with srv.lock:
                    srv.events.clear()
                rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/idb-put{n}"], {"ZAWRA_PROFILE_DIR": pdir})
                check_no_crash(out, f"idb_put{n}")
                assert rc == 0
                assert f"/ev?idbput={val}" in srv.events, f"idb write {n} failed: {srv.events}"
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/idb-get"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "idb_get")
            assert rc == 0
            assert "/ev?idbgot=three" in srv.events, f"stale L0 value after restarts: {srv.events}"

        record("22. IDB newest value wins across cold restarts", test_idb_restart_order)

        # 23. Duplicate download filename must not overwrite an existing file.
        def test_download_duplicate_name():
            dl_dir = os.path.join(scratch, "downloads_dup")
            os.makedirs(dl_dir, exist_ok=True)
            existing = os.path.join(dl_dir, "r15_dl.txt")
            with open(existing, "wb") as fh:
                fh.write(b"PRE-EXISTING")
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/download"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "dl_dup"), "XDG_DOWNLOAD_DIR": dl_dir})
            check_no_crash(out, "download_dup")
            assert rc == 0
            with open(existing, "rb") as fh:
                assert fh.read() == b"PRE-EXISTING", "download overwrote existing file"
            new = [f for f in os.listdir(dl_dir) if f.startswith("r15_dl") and f != "r15_dl.txt"]
            assert new == ["r15_dl (1).txt"], f"expected exactly 'r15_dl (1).txt', got {new}"
            with open(os.path.join(dl_dir, new[0]), "rb") as fh:
                assert b"DOWNLOAD-PAYLOAD-123" in fh.read()

        record("23. Duplicate download name gets (1) suffix before extension", test_download_duplicate_name)


        # 24. SameSite=Strict/Lax cookies must be enforced cross-site after a
        #     cold restart (persisted-jar reload) and document.cookie must not
        #     bypass SameSite gating in a cross-site iframe.
        def test_samesite_cross_site():
            pdir = os.path.join(scratch, "samesite")
            with srv.lock:
                srv.events.clear()
                srv.cookie_by_path.clear()
            rc1, out1, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/ss-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out1, "samesite_write")
            assert rc1 == 0
            same = srv.cookie_by_path.get("/echo?ss=same", "")
            for cookie in ("ss_strict=1", "ss_lax=1", "ss_default=1"):
                assert cookie in same, f"same-site fetch missing {cookie}: {same!r}"
            with srv.lock:
                srv.events.clear()
                srv.cookie_by_path.clear()
            rc2, out2, _ = run_zawra(run_sh, ["--headless", "--frames=120", f"http://127.0.0.2:{srv.port}/ss-cross"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out2, "samesite_cross")
            assert rc2 == 0
            cross = srv.cookie_by_path.get("/echo?ss=cross", "")
            assert "ss_default=1" in cross, f"SameSite-unset cookie not sent cross-site: {cross!r}"
            assert "ss_strict=1" not in cross, f"SameSite=Strict cookie sent cross-site: {cross!r}"
            assert "ss_lax=1" not in cross, f"SameSite=Lax cookie sent cross-site: {cross!r}"
            dom_events = [e for e in srv.events if e.startswith("/ev?ssdom=")]
            assert dom_events, f"cross-site iframe did not report document.cookie: {srv.events}"
            dom_cookie = urllib.parse.unquote(dom_events[0].split("ssdom=", 1)[1])
            assert "ss_strict" not in dom_cookie and "ss_lax" not in dom_cookie, \
                f"document.cookie exposed SameSite-restricted cookie cross-site: {dom_cookie!r}"

        record("24. Cross-site SameSite=Strict/Lax enforced after restart", test_samesite_cross_site)


        # 25. Media elements actually play headless (GStreamer decodes the WAV,
        #     duration is reported, and the headless GL assertion from the
        #     r18 re-test does not fire).
        def test_media_playback():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=120", f"http://127.0.0.1:{srv.port}/av.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "av")})
            check_no_crash(out, "media")
            assert rc == 0
            assert "gst_gl_display_egl_new_with_egl_display" not in out, \
                "headless GStreamer GL assertion fired"
            with srv.lock:
                evs = list(srv.events)
            assert "/ev?avdur=0.5" in evs, f"audio element did not load metadata: {evs} | tail={out[-800:]!r}"
            assert "/ev?vdur=0.5" in evs, f"video element did not load metadata: {evs} | tail={out[-800:]!r}"

        record("25. Media playback (audio+video WAV metadata, no GL assertion)", test_media_playback)

        # 26. Redirects: multi-hop GET chain reaches the final page; a POST
        #     answered with 307 preserves method and body across the redirect.
        def test_redirects():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/redir-chain"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "redirchain")})
            check_no_crash(out, "redir_chain")
            assert rc == 0
            with srv.lock:
                evs = list(srv.events)
            assert "/ev?redirfinal=ok" in evs, f"redirect chain did not reach final page: {evs}"
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/postred.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "postred")})
            check_no_crash(out, "post307")
            assert rc == 0
            with srv.lock:
                evs = list(srv.events)
            pr = [urllib.parse.unquote(e.split("postred=", 1)[1]) for e in evs if "postred=" in e]
            assert pr and "method=POST" in pr[0] and "body=PAYLOAD307" in pr[0], f"307 did not preserve POST: {evs}"

        record("26. Redirect chain + POST 307 preservation", test_redirects)

        # 27. Response status codes and headers reach JS; POST bodies arrive
        #     intact at the server.
        def test_status_and_post():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/status.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "status")})
            check_no_crash(out, "status")
            assert rc == 0
            with srv.lock:
                all_evs = list(srv.events)
            evs = [e for e in all_evs if e.startswith("/ev?status=")]
            assert evs, f"no status report: {all_evs}"
            assert "status=201:yes:404" in evs[0], f"status/header mismatch: {evs[0]}"
            assert "method%3DPOST" in evs[0] and "directbody" in evs[0], f"POST body lost: {evs[0]}"

        record("27. Status codes, response headers, POST body", test_status_and_post)

        # 28. Cookie attributes from Set-Cookie headers: HttpOnly hidden from
        #     document.cookie but sent; Secure rejected over http; expired
        #     rejected; Max-Age=0 deletes a previously stored cookie.
        def test_cookie_header_attrs():
            pdir = os.path.join(scratch, "ckattrs")
            with srv.lock:
                srv.events.clear()
                srv.cookie_by_path.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/ck-write"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "ck_write")
            assert rc == 0
            with srv.lock:
                all_evs = list(srv.events)
                cookies_snap = dict(srv.cookie_by_path)
            dom_evs = [e for e in all_evs if e.startswith("/ev?ckdom=")]
            assert dom_evs, f"no DOM cookie report: {all_evs}"
            dom = urllib.parse.unquote(dom_evs[0].split("ckdom=", 1)[1])
            assert "plain_c=PV" in dom and "del_c=DV" in dom, f"expected cookies missing from DOM: {dom!r}"
            for hidden in ("httponly_c", "secure_c", "expired_c"):
                assert hidden not in dom, f"{hidden} leaked into document.cookie: {dom!r}"
            hdr_key = next((k for k in cookies_snap if k.startswith("/ev?ckdom=")), "")
            sent = cookies_snap.get(hdr_key, "")
            assert "httponly_c=HV" in sent, f"HttpOnly cookie not sent: {sent!r}"
            assert "secure_c" not in sent and "expired_c" not in sent, f"Secure/expired cookie sent over http: {sent!r}"
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://127.0.0.1:{srv.port}/ck-del"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "ck_del")
            assert rc == 0
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", f"http://127.0.0.1:{srv.port}/ck-read"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "ck_read")
            assert rc == 0
            with srv.lock:
                sent = srv.cookie_by_path.get("/ck-read", "")
            assert "del_c" not in sent, f"deleted cookie still sent: {sent!r}"
            assert "plain_c=PV" in sent and "httponly_c=HV" in sent, f"surviving cookies lost: {sent!r}"

        record("28. Cookie header attrs (HttpOnly/Secure/expired/expiry-delete)", test_cookie_header_attrs)

        # 29. CORS: cross-origin fetch without ACAO is rejected; with
        #     Access-Control-Allow-Origin: * it succeeds.
        def test_cors():
            with srv.lock:
                srv.events.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=120", f"http://127.0.0.2:{srv.port}/cors.html"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "cors")})
            check_no_crash(out, "cors")
            assert rc == 0
            with srv.lock:
                evs = list(srv.events)
            assert any(e.startswith("/ev?cors=rejected") for e in evs), f"no-ACAO fetch not rejected: {evs}"
            assert "/ev?corsacao=accepted" in evs, f"ACAO fetch not accepted: {evs}"

        record("29. CORS rejection without ACAO, acceptance with ACAO", test_cors)

        # 30. Plain http via HTTP_PROXY uses absolute-form request targets.
        def test_http_proxy():
            with srv.lock:
                srv.raw_lines.clear()
            env = {
                "ZAWRA_PROFILE_DIR": os.path.join(scratch, "proxy"),
                "HTTP_PROXY": f"http://127.0.0.1:{srv.port}",
                "http_proxy": f"http://127.0.0.1:{srv.port}",
                "NO_PROXY": "",
                "no_proxy": "",
            }
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=90", "http://proxy-target.invalid/proxypath"], env)
            check_no_crash(out, "proxy")
            assert rc == 0
            with srv.lock:
                raw_lines = list(srv.raw_lines)
            assert any(l.startswith("GET http://proxy-target.invalid/proxypath ") for l in raw_lines), \
                f"proxy request not absolute-form: {raw_lines[:4]}"

        record("30. HTTP_PROXY absolute-form requests", test_http_proxy)

        # 31. CLI validation: bad --import-cookies values and unknown options
        #     fail fast (non-zero, no crash); valid extents are accepted.
        def test_cli_validation():
            prof = {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "cli")}
            rc, out, _ = run_zawra(run_sh, ["--headless", "--import-cookies"], prof)
            check_no_crash(out, "cli_missing_source")
            assert rc != 0 and "--import-cookies requires a browser argument" in out, f"missing source rc={rc}: {out[:300]}"
            rc, out, _ = run_zawra(run_sh, ["--headless", "--import-cookies=chrome", "about:blank"], prof)
            check_no_crash(out, "cli_bad_source")
            assert rc != 0 and "unknown --import-cookies source 'chrome'" in out, f"bad source rc={rc}: {out[:300]}"
            rc, out, _ = run_zawra(run_sh, ["--headless", "--definitely-unknown-flag", "about:blank"], prof)
            check_no_crash(out, "cli_unknown")
            assert rc != 0 and "Unknown option: --definitely-unknown-flag" in out, f"unknown flag rc={rc}: {out[:300]}"
            rc, out, _ = run_zawra(run_sh, ["--headless", "--width=800", "--height=600", "--frames=30", "about:blank"], prof)
            check_no_crash(out, "cli_valid_extent")
            assert rc == 0, f"valid extent rejected rc={rc}"

        record("31. CLI validation (--import-cookies, unknown flag, valid extent)", test_cli_validation)

        # 32. URL userinfo becomes a preemptive Basic Authorization header and
        #     is stripped from the request target sent on the wire.
        def test_preemptive_basic_auth():
            with srv.lock:
                srv.auth_by_path.clear()
                srv.raw_lines.clear()
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://user:pass@127.0.0.1:{srv.port}/auth-echo-cred"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "basicauth")})
            check_no_crash(out, "basic_auth")
            assert rc == 0
            expected = "Basic " + base64.b64encode(b"user:pass").decode()
            with srv.lock:
                auth_snap = dict(srv.auth_by_path)
                raw_lines = list(srv.raw_lines)
            assert auth_snap.get("/auth-echo-cred") == expected, f"auth header mismatch: {auth_snap}"
            assert not any("user:pass@" in l for l in raw_lines), f"userinfo in request target: {raw_lines[:3]}"

        record("32. Preemptive Basic auth from URL userinfo (target stripped)", test_preemptive_basic_auth)

        # 33. Visited pages are recorded in BrowserDB history and survive a
        #     cold restart into the zawra://history internal page.
        def test_history_persistence():
            pdir = os.path.join(scratch, "hist")
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", f"http://127.0.0.1:{srv.port}/hist.html?histseed=r19hist"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "hist_seed")
            assert rc == 0
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=60", "zawra://history"], {"ZAWRA_PROFILE_DIR": pdir})
            check_no_crash(out, "hist_page")
            assert rc == 0
            assert "Frame loop finished" in out, "zawra://history did not finish frame loop"
            db_dir = os.path.join(pdir, "zawra_db")
            assert os.path.isdir(db_dir), f"missing BrowserDB dir: {db_dir}"
            found = False
            for base, _, files in os.walk(db_dir):
                for fn in files:
                    try:
                        with open(os.path.join(base, fn), "rb") as fh:
                            if b"hist.html" in fh.read():
                                found = True
                                break
                    except OSError:
                        pass
                if found:
                    break
            assert found, "visited URL not found in BrowserDB files under zawra_db after restart"

        record("33. History recorded in BrowserDB across restart", test_history_persistence)

        # 34. No auxiliary (WPE/zawra/hajr) processes referencing this bundle
        #     are left running after a normal headless exit.
        def test_no_orphans():
            rc, out, _ = run_zawra(run_sh, ["--headless", "--frames=45", "about:blank"], {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "orphans")})
            check_no_crash(out, "orphans")
            assert rc == 0
            real_root = os.path.realpath(root)
            real_root_prefix = real_root.rstrip("/") + "/"
            needles = tuple(dict.fromkeys((
                os.path.join(root, "bin") + "/",
                os.path.join(root, "lib") + "/",
                os.path.join(real_root, "bin") + "/",
                os.path.join(real_root, "lib") + "/",
            )))
            exclude = {os.getpid(), os.getppid()}
            leftovers = []
            for _ in range(25):
                leftovers = []
                for pid in os.listdir("/proc"):
                    if not pid.isdigit() or int(pid) in exclude:
                        continue
                    try:
                        with open(f"/proc/{pid}/cmdline", "rb") as fh:
                            cmd = fh.read().replace(b"\0", b" ").decode("latin1")
                    except OSError:
                        cmd = ""
                    try:
                        exe = os.readlink(f"/proc/{pid}/exe")
                    except OSError:
                        exe = ""
                    if not cmd and not exe:
                        continue
                    in_bundle = exe.startswith(real_root_prefix) or any(n in cmd for n in needles)
                    target = f"{exe} {cmd}"
                    if in_bundle and any(tok in target for tok in ("WPE", "zawra", "hajr")):
                        leftovers.append((pid, exe, cmd[:160]))
                if not leftovers:
                    break
                time.sleep(0.2)
            assert not leftovers, f"leftover bundle processes after exit: {leftovers}"

        record("34. No orphan WPE/zawra/hajr processes after exit", test_no_orphans)

        # 35. Find-in-Page ABI gate.
        #     Note: ui/shell.zig currently has no headless CLI/IPC/JS trigger to
        #     drive openFindBar() / wpe.findText() at runtime, and ui/engine/page.zig
        #     does not connect WebKitFindController's found-text /
        #     failed-to-find-text / counted-matches signals. Until a trigger
        #     hook (e.g. --find=<query> with signal logging) is added in
        #     ui/shell.zig + ui/engine/page.zig, this gate verifies the exact required
        #     C ABI symbols (matching ui/engine.zig / ZawraPageAPI.h) are exported
        #     by lib/libWPEWebKit-2.0.so rather than faking a no-op runtime test.
        def test_find_in_page_abi():
            wk_lib = os.path.join(root, "lib", "libWPEWebKit-2.0.so")
            nmd = subprocess.run(
                ["nm", "-D", "--defined-only", wk_lib],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
            )
            assert nmd.returncode == 0, f"nm failed on {wk_lib} (rc={nmd.returncode})"
            exported = {
                parts[-1]
                for line in nmd.stdout.splitlines()
                for parts in [line.split()]
                if len(parts) >= 3
            }
            required = (
                "webkit_web_view_get_find_controller",
                "webkit_find_controller_search",
                "webkit_find_controller_search_next",
                "webkit_find_controller_search_previous",
                "webkit_find_controller_search_finish",
            )
            missing = [sym for sym in required if sym not in exported]
            assert not missing, f"Missing Find-in-Page ABI symbols in {wk_lib}: {missing}"

        def test_find_in_page_runtime():
            test_find_in_page_abi()
            rc_hit, out_hit, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=60", "--find=ZAWRA_FIND_NEEDLE", f"http://127.0.0.1:{srv.port}/find-gate.html"],
                {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "find_hit")},
            )
            assert rc_hit == 0, f"find hit rc={rc_hit}"
            check_no_crash(out_hit, "find-hit")
            assert "[ZAWRA-FIND] found" in out_hit, f"expected [ZAWRA-FIND] found in output:\n{out_hit[-600:]}"

            rc_miss, out_miss, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=60", "--find=NO_SUCH_ZAWRA_TOKEN_999", f"http://127.0.0.1:{srv.port}/find-gate.html"],
                {"ZAWRA_PROFILE_DIR": os.path.join(scratch, "find_miss")},
            )
            assert rc_miss == 0, f"find miss rc={rc_miss}"
            check_no_crash(out_miss, "find-miss")
            assert "[ZAWRA-FIND] failed" in out_miss, f"expected [ZAWRA-FIND] failed in output:\n{out_miss[-600:]}"

        record("35. Find-in-Page ABI + runtime hit/miss (--find=)", test_find_in_page_runtime)

        def test_service_worker_register_and_persist():
            sw_profile = os.path.join(scratch, "sw_persist")
            with srv.lock:
                srv.events.clear()
            rc1, out1, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=80", f"http://127.0.0.1:{srv.port}/sw-test.html"],
                {"ZAWRA_PROFILE_DIR": sw_profile},
            )
            assert rc1 == 0, f"sw run1 rc={rc1}"
            check_no_crash(out1, "sw-run1")
            with srv.lock:
                sw_events1 = [e for e in srv.events if e.startswith("/sw-report")]
            assert any("status=registered" in p for p in sw_events1), f"SW registration did not succeed: {sw_events1}"

            # Cold restart verifying persisted registration via ZSWRegBridge / BrowserDB
            with srv.lock:
                srv.events.clear()
            rc2, out2, _ = run_zawra(
                run_sh,
                ["--headless", "--frames=80", f"http://127.0.0.1:{srv.port}/sw-check.html"],
                {"ZAWRA_PROFILE_DIR": sw_profile},
            )
            assert rc2 == 0, f"sw run2 rc={rc2}"
            check_no_crash(out2, "sw-run2")
            with srv.lock:
                sw_events2 = [e for e in srv.events if e.startswith("/sw-report")]
            assert any("persisted=1" in p for p in sw_events2), f"SW did not persist across restart: {sw_events2}"

        record("36. Service Worker registration & cold-restart persistence", test_service_worker_register_and_persist)

        print(f"\nALL {len(results)} REGRESSION GATES PASSED")
        return 0
    finally:
        srv.close()
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())

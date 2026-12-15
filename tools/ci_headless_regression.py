#!/usr/bin/env python3
"""
Zawra Browser Headless Release Regression Gate (r1-r16+ invariants).

Zero external Python dependencies; runs against an extracted zawra-linux-x86_64
bundle directory (containing run-zawra.sh, bin/, lib/, share/).

Usage:
    python3 tools/ci_headless_regression.py /path/to/zawra-linux-x86_64
"""

import base64
import hashlib
import json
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
    for marker in ("SIGSEGV", "SIGABRT", "SIGBUS", "SIGSYS", "panicked at"):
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


class TestServer:
    def __init__(self, payload_bytes):
        self.payload_bytes = payload_bytes
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self.stop = False
        self.paths = []
        self.events = []
        self.ws_methods = []
        self.cookies_seen = []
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
            with self.lock:
                self.paths.append(path)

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

            if path.startswith("/long/"):
                body = f"LEN={len(path)}".encode()
                conn.sendall(
                    f"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: {len(body)}\r\n\r\n".encode()
                    + body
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

        print(f"\nALL {len(results)} REGRESSION GATES PASSED")
        return 0
    finally:
        srv.close()
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())

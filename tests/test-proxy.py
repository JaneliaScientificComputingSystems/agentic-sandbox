#!/usr/bin/env python3
"""Regression tests for scripts/allowlist_proxy.py.

Unlike test-bwrap.sh / test-podman.sh these need no cluster, no bwrap and no
network: a throwaway HTTP "upstream" is started on 127.0.0.1, the proxy is
started on a Unix socket in a temp dir, and requests are sent to the proxy
directly (the same bytes relay.py would hand it from inside a sandbox); the
half-closed client goes through relay.py itself.

    python3 tests/test-proxy.py
"""
import asyncio
import importlib.util
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
PROXY = os.path.join(HERE, "..", "scripts", "allowlist_proxy.py")
RELAY = os.path.join(HERE, "..", "scripts", "relay.py")

spec = importlib.util.spec_from_file_location("allowlist_proxy", PROXY)
proxy_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy_mod)

PASS = 0
FAIL = 0


def check(label, actual, expected):
    global PASS, FAIL
    if actual == expected:
        print(f"PASS: {label} (got: {actual!r})")
        PASS += 1
    else:
        print(f"FAIL: {label} (expected: {expected!r}, got: {actual!r})")
        FAIL += 1


# --- pure-function checks -----------------------------------------------------------

check("allowlist lower-cased", proxy_mod.normalize_allowlist(["LiteLLM.INT.Janelia.org"]), ["litellm.int.janelia.org"])
check("allowlist leading dot stripped", proxy_mod.normalize_allowlist([".github.com"]), ["github.com"])
check("allowlist blank entries dropped", proxy_mod.normalize_allowlist(["", "  ", "a.b"]), ["a.b"])

AL = proxy_mod.normalize_allowlist(["github.com", ".Example.ORG", "*.Sub.Example.ORG", ".*.dotted.net"])
check("exact host allowed", proxy_mod.host_allowed("github.com", AL), True)
check("subdomain of plain entry denied", proxy_mod.host_allowed("api.github.com", AL), False)
check("mixed-case request host allowed", proxy_mod.host_allowed("GitHub.COM", AL), True)
check("trailing-dot FQDN allowed", proxy_mod.host_allowed("github.com.", AL), True)
check("leading-dot entry matches apex", proxy_mod.host_allowed("example.org", AL), True)
check("leading-dot entry does not match subdomain", proxy_mod.host_allowed("www.example.org", AL), False)
check("pattern matches one level", proxy_mod.host_allowed("a.sub.example.org", AL), True)
check("pattern matches many levels", proxy_mod.host_allowed("a.b.sub.example.org", AL), True)
check("pattern does not match its apex", proxy_mod.host_allowed("sub.example.org", AL), False)
check("pattern suffix lookalike denied", proxy_mod.host_allowed("notsub.example.org", AL), False)
check("leading dot before pattern stripped", proxy_mod.host_allowed("x.dotted.net", AL), True)
check("pattern does not match an address", proxy_mod.host_allowed("127.0.0.1", ["*.0.0.1"]), False)
check("address on the list itself allowed", proxy_mod.host_allowed("127.0.0.1", ["*.0.0.1", "127.0.0.1"]), True)
check("prefix lookalike denied", proxy_mod.host_allowed("evil-github.com", AL), False)
check("suffix lookalike denied", proxy_mod.host_allowed("github.com.evil.net", AL), False)
check("empty host denied", proxy_mod.host_allowed("", AL), False)

check("host only -> default port", proxy_mod.split_hostport("example.com", 443), ("example.com", 443))
check("host:port", proxy_mod.split_hostport("example.com:8443", 443), ("example.com", 8443))
check("[v6]:port", proxy_mod.split_hostport("[::1]:8080", 80), ("::1", 8080))
check("[v6] no port", proxy_mod.split_hostport("[::1]", 80), ("::1", 80))
check("bare v6 refused", proxy_mod.split_hostport("::1", 80), None)
check("non-numeric port refused", proxy_mod.split_hostport("example.com:http", 80), None)
check("out-of-range port refused", proxy_mod.split_hostport("example.com:70000", 80), None)
check("empty host refused", proxy_mod.split_hostport(":80", 80), None)
check("escape sequence in host refused", proxy_mod.split_hostport("\x1b]0;x\x07evil.test:443", 443), None)
check("control character in host refused", proxy_mod.split_hostport("evil\x00.example.com", 443), None)
check("non-hex in bracketed literal refused", proxy_mod.split_hostport("[evil host]:443", 443), None)
check("underscore and hyphen in host accepted", proxy_mod.split_hostport("my_host-1.example.com:443", 443), ("my_host-1.example.com", 443))

for addr, want in (("127.0.0.1", True), ("127.9.9.9", True), ("::1", True), ("169.254.169.254", True),
                   ("fe80::1", True), ("0.0.0.0", True), ("224.0.0.1", True), ("::ffff:127.0.0.1", True),
                   ("10.36.1.5", False), ("192.168.1.1", False), ("8.8.8.8", False), ("2606:4700::1111", False)):
    check(f"address {addr} refused for a name: {want}", proxy_mod.address_refused(addr), want)
check("an address literal is taken as meant", proxy_mod.name_taken_as_meant("127.0.0.1"), True)
check("localhost is taken as meant", proxy_mod.name_taken_as_meant("LocalHost."), True)
check("an ordinary name is checked", proxy_mod.name_taken_as_meant("api.github.com"), False)
check("a lookalike of localhost is checked", proxy_mod.name_taken_as_meant("localhost.evil.net"), False)
check("long logged value is cut", len(proxy_mod.short("a" * 5000)) < 260, True)


async def resolved_address_checks():
    loop = asyncio.get_running_loop()
    asked = []

    async def fake(host, port, **kw):
        asked.append(host)
        table = {"rebind.example.com.": ["127.0.0.1"], "meta.example.com.": ["169.254.169.254", "::1"]}
        return [(socket.AF_INET6 if ":" in a else socket.AF_INET, socket.SOCK_STREAM, 6, "", (a, port))
                for a in table[host]]

    loop.getaddrinfo = fake
    for name in ("rebind.example.com", "meta.example.com"):
        try:
            await proxy_mod.open_checked(name, 80)
            got = "connected"
        except PermissionError as e:
            got = "refused: " + str(e)
        check(f"allowed name {name} that resolves to a refused address is not connected",
              got.startswith("refused: "), True)
    check("names with a dot are looked up as written (trailing dot)", asked, ["rebind.example.com.", "meta.example.com."])
    del loop.getaddrinfo
    for name in ("a..example.com", "x" * 70 + ".example.com"):
        try:
            await proxy_mod.open_checked(name, 80)
            got = "connected"
        except OSError as e:
            got = "OSError"
        except Exception as e:  # anything else would escape the handler without an HTTP reply
            got = type(e).__name__
        check(f"a name that cannot resolve ({name[:16]}...) fails as an ordinary connection error", got, "OSError")


asyncio.run(resolved_address_checks())


# --- end-to-end through a real proxy process ------------------------------------------

async def start_upstream():
    async def handle(reader, writer):
        try:
            await reader.readuntil(b"\r\n\r\n")
        except asyncio.IncompleteReadError:
            # A CONNECT tunnel that the client closes without sending anything.
            writer.close()
            return
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nupstream")
        await writer.drain()
        writer.close()
    return await asyncio.start_server(handle, "127.0.0.1", 0)


def start_proxy(sock, allowlist):
    proc = subprocess.Popen([sys.executable, PROXY, sock, *allowlist],
                            stderr=subprocess.PIPE, text=True)
    for _ in range(100):
        if os.path.exists(sock):
            return proc
        if proc.poll() is not None:
            raise RuntimeError(f"proxy exited early: {proc.communicate()[1]}")
        time.sleep(0.05)
    raise RuntimeError("proxy socket never appeared")


def start_relay(sock):
    """relay.py in front of the proxy's socket, as a sandbox has it: the process and its port."""
    port = closed_port()
    proc = subprocess.Popen([sys.executable, RELAY, "127.0.0.1", str(port), sock])
    for _ in range(100):
        with socket.socket() as probe:
            if probe.connect_ex(("127.0.0.1", port)) == 0:
                return proc, port
        time.sleep(0.05)
    raise RuntimeError("relay never listened")


def dial(where):
    """A connection to the proxy: the path of its socket, or the port of a relay in front of it."""
    return asyncio.open_connection("127.0.0.1", where) if isinstance(where, int) else asyncio.open_unix_connection(where)


async def talk(sock, request: bytes) -> str:
    reader, writer = await dial(sock)
    writer.write(request)
    await writer.drain()
    try:
        data = await asyncio.wait_for(reader.read(4096), 3)
    except asyncio.TimeoutError:
        return "<timeout>"
    finally:
        writer.close()
    return data.decode("latin1", "replace").split("\r\n")[0]


async def tunnel(sock, hostport: str, request: bytes) -> str:
    """CONNECT, then send a request through the tunnel; the last line of what comes back."""
    reader, writer = await asyncio.open_unix_connection(sock)
    writer.write(f"CONNECT {hostport} HTTP/1.1\r\nHost: {hostport}\r\n\r\n".encode())
    await writer.drain()
    try:
        established = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
        if b" 200 " not in established:
            return established.decode("latin1", "replace").split("\r\n")[0]
        writer.write(request)
        await writer.drain()
        data = await asyncio.wait_for(reader.read(4096), 3)
    except (asyncio.TimeoutError, asyncio.IncompleteReadError):
        return "<timeout>"
    finally:
        writer.close()
    return data.decode("latin1", "replace").split("\r\n")[-1]


CUT = b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npart"


async def start_cutting_upstream(reset: bool):
    """An upstream that ends a response in the middle: it closes after CUT, or resets before any byte."""
    async def handle(reader, writer):
        try:
            await reader.readuntil(b"\r\n\r\n")
        except asyncio.IncompleteReadError:
            writer.close()
            return
        if reset:
            # Linger 0 makes the close a reset, not an orderly end.
            writer.get_extra_info("socket").setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            writer.transport.abort()
            return
        writer.write(CUT)
        await writer.drain()
        writer.close()
    return await asyncio.start_server(handle, "127.0.0.1", 0)


async def to_end(sock, hostport: str, request: bytes) -> int:
    """CONNECT, send a request through the tunnel and read until the proxy ends it: the bytes that came."""
    reader, writer = await asyncio.open_unix_connection(sock)
    writer.write(f"CONNECT {hostport} HTTP/1.1\r\nHost: {hostport}\r\n\r\n".encode())
    await writer.drain()
    try:
        await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
        writer.write(request)
        await writer.drain()
        return len(await asyncio.wait_for(reader.read(), 3))
    except (asyncio.TimeoutError, asyncio.IncompleteReadError):
        return -1
    finally:
        writer.close()


async def start_waiting_upstream(asked: asyncio.Event, release: asyncio.Event):
    """An upstream that answers only when told to, after the client has closed its sending side."""
    async def handle(reader, writer):
        await reader.read()             # the request, to the end of what the client sends
        asked.set()
        await release.wait()
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nlate")
        await writer.drain()
        writer.close()
    return await asyncio.start_server(handle, "127.0.0.1", 0)


async def half_closed(sock, hostport: str, request: bytes) -> str:
    """CONNECT, send a request, close the sending side only, read to the end: the last line that came."""
    reader, writer = await dial(sock)
    writer.write(f"CONNECT {hostport} HTTP/1.1\r\nHost: {hostport}\r\n\r\n".encode())
    await writer.drain()
    try:
        await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 3)
        writer.write(request)
        writer.write_eof()
        data = await asyncio.wait_for(reader.read(), 10)
    except (asyncio.TimeoutError, asyncio.IncompleteReadError):
        return "<timeout>"
    finally:
        writer.close()
    return data.decode("latin1", "replace").split("\r\n")[-1]


def closed_port() -> int:
    """A local port nothing listens on (bound once, then released)."""
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


async def e2e():
    upstream = await start_upstream()
    port = upstream.sockets[0].getsockname()[1]
    tmp = tempfile.mkdtemp(prefix="allowlist-proxy-test.")
    sock = os.path.join(tmp, "proxy.sock")

    def http(hostport):
        return f"GET http://{hostport}/ HTTP/1.1\r\nHost: {hostport}\r\n\r\n".encode()

    def connect(hostport):
        return f"CONNECT {hostport} HTTP/1.1\r\nHost: {hostport}\r\n\r\n".encode()

    ask = b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"    # a request sent through a tunnel

    # Allowlist given in mixed case with a leading dot: both must be normalized away.
    # A pattern is tried end to end with a name under .invalid, which never resolves: allowed by
    # the pattern, it gets as far as the lookup (502); not allowed, it is refused before (403).
    proc = start_proxy(sock, [".LocalHost", "127.0.0.1", "*.pat.invalid", "*.0.0.2"])
    try:
        check("e2e plain HTTP to non-80 port reaches upstream",
              await talk(sock, http(f"localhost:{port}")), "HTTP/1.1 200 OK")
        check("e2e CONNECT to allowed host",
              await talk(sock, connect(f"localhost:{port}")), "HTTP/1.1 200 Connection Established")
        check("e2e CONNECT to allowed host written with a trailing dot",
              await talk(sock, connect(f"localhost.:{port}")), "HTTP/1.1 200 Connection Established")
        check("e2e plain HTTP by IP literal reaches upstream",
              await talk(sock, http(f"127.0.0.1:{port}")), "HTTP/1.1 200 OK")
        check("e2e plain HTTP under pattern is let through to the lookup, and the 502 says it failed",
              (await talk(sock, http(f"x.pat.invalid:{port}"))).startswith("HTTP/1.1 502 Bad Gateway: lookup failed: "), True)
        check("e2e CONNECT under pattern is let through to the lookup, and the 502 says it failed",
              (await talk(sock, connect(f"a.b.pat.invalid:{port}"))).startswith("HTTP/1.1 502 Bad Gateway: lookup failed: "), True)
        check("e2e CONNECT to the apex of a pattern denied",
              await talk(sock, connect(f"pat.invalid:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e CONNECT to an address under a pattern denied",
              await talk(sock, connect(f"127.0.0.2:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e plain HTTP to subdomain of exact host denied",
              await talk(sock, http(f"sub.localhost:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e CONNECT to subdomain of exact host denied",
              await talk(sock, connect(f"sub.localhost:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e CONNECT to lookalike denied",
              await talk(sock, connect(f"evil-localhost:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e plain HTTP to lookalike denied",
              await talk(sock, http(f"localhost.evil:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e plain HTTP without Host header rejected",
              await talk(sock, b"GET / HTTP/1.1\r\n\r\n"), "HTTP/1.1 400 Bad Request")
        check("e2e CONNECT with bad port rejected",
              await talk(sock, connect("localhost:99999")), "HTTP/1.1 400 Bad Request")
        check("e2e oversized header section rejected",
              await talk(sock, b"GET / HTTP/1.1\r\nHost: localhost\r\n" + (b"X-Pad: " + b"a" * 1000 + b"\r\n") * 70 + b"\r\n"),
              "HTTP/1.1 400 Bad Request")
        check("e2e too many header lines rejected",
              await talk(sock, b"GET / HTTP/1.1\r\nHost: localhost\r\n" + b"X-A: b\r\n" * 250 + b"\r\n"),
              "HTTP/1.1 400 Bad Request")
        check("e2e CONNECT with an escape sequence in the host rejected, not logged raw",
              await talk(sock, b"CONNECT \x1b]0;pwned\x07evil.test:443 HTTP/1.1\r\n\r\n"), "HTTP/1.1 400 Bad Request")
        check("e2e CONNECT to IPv6 literal not on allowlist denied",
              await talk(sock, connect(f"[::1]:{port}")), "HTTP/1.1 403 Forbidden")
        check("e2e CONNECT tunnel carries a request and its response",
              await tunnel(sock, f"localhost:{port}", b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"), "upstream")
        dead = closed_port()
        refused = await talk(sock, connect(f"localhost:{dead}"))
        check("e2e CONNECT to an allowed host that does not answer is a 502 that says why",
              (refused.startswith("HTTP/1.1 502 Bad Gateway: "), "Connect call failed" in refused), (True, True))
        check("e2e plain HTTP to an allowed host that does not answer is a 502 that says why",
              (await talk(sock, http(f"localhost:{dead}"))).startswith("HTTP/1.1 502 Bad Gateway: "), True)
        # How a connection ended. The client reads to the end, so the side that ended it is not a race.
        cutting, resetting = await start_cutting_upstream(reset=False), await start_cutting_upstream(reset=True)
        cut, rst = cutting.sockets[0].getsockname()[1], resetting.sockets[0].getsockname()[1]
        check("e2e a response the upstream cut short reaches the client as far as it went",
              await to_end(sock, f"localhost:{cut}", ask), len(CUT))
        check("e2e a tunnel the upstream reset is ended for the client too",
              await to_end(sock, f"localhost:{rst}", ask), 0)
        check("e2e CONNECT the client gives up on",
              await talk(sock, connect(f"127.0.0.1:{cut}")), "HTTP/1.1 200 Connection Established")
        for server in (cutting, resetting):
            server.close()
            await server.wait_closed()
        # A client that has closed its sending side waits for its answer while other requests pass,
        # through the relay as a sandboxed client reaches the proxy.
        relay, hop = start_relay(sock)
        asked, release = asyncio.Event(), asyncio.Event()
        waiting = await start_waiting_upstream(asked, release)
        late = asyncio.ensure_future(half_closed(hop, f"localhost:{waiting.sockets[0].getsockname()[1]}", ask))
        await asyncio.wait_for(asked.wait(), 3)
        many = await asyncio.gather(*(talk(hop, http(f"localhost:{port}")) for _ in range(25)))
        check("e2e 25 requests at once all answered", sorted(set(many)), ["HTTP/1.1 200 OK"])
        release.set()
        check("e2e a client that closed its sending side still gets an answer that comes after other traffic",
              await late, "late")
        relay.terminate()
        relay.wait()
        waiting.close()
        await waiting.wait_closed()
        mixed = await asyncio.gather(*(talk(sock, connect(f"evil-localhost:{port}")) if i % 2 else
                                       talk(sock, http(f"localhost:{port}")) for i in range(20)))
        check("e2e allowed and denied requests interleaved keep their own answers",
              (mixed[0::2].count("HTTP/1.1 200 OK"), mixed[1::2].count("HTTP/1.1 403 Forbidden")), (10, 10))
    finally:
        proc.terminate()
        log = proc.communicate()[1]
        os.unlink(sock)
    check("proxy log holds no raw escape character", "\x1b" in log, False)
    # The wrappers build their denied-host summary from these lines.
    check("proxy log names the denied host", f"DENY CONNECT evil-localhost:{port}" in log, True)
    check("proxy log names the allowed host", f"ALLOW CONNECT localhost:{port}" in log, True)
    check("proxy log says why a connection failed", f"FAIL CONNECT localhost:{dead}: " in log, True)
    check("proxy log says the upstream closed, and the bytes each way",
          bool(re.search(rf"END CONNECT localhost:{cut}: remote closed; {len(CUT)} bytes down, {len(ask)} up, [0-9.]+ s$", log, re.M)), True)
    check("proxy log says the upstream reset the connection",
          bool(re.search(rf"END CONNECT localhost:{rst}: remote error: .*reset.*; 0 bytes down, {len(ask)} up, ", log)), True)
    check("proxy log says the client closed a tunnel it sent nothing through, and no connection in work was dropped",
          (bool(re.search(rf"END CONNECT 127\.0\.0\.1:{cut}: client closed; 0 bytes down, 0 up, ", log)), "Task was destroyed" in log), (True, False))
    check("proxy log says how a plain HTTP connection ended, the request among its bytes up",
          bool(re.search(rf"END HTTP localhost:{port}: (remote|client) closed; \d+ bytes down, {len(http(f'localhost:{port}'))} up, ", log)), True)
    upstream.close()
    await upstream.wait_closed()

    # Empty allowlist after normalization must refuse to start (fail closed).
    proc = subprocess.Popen([sys.executable, PROXY, sock, ".", " "], stderr=subprocess.PIPE, text=True)
    proc.wait(timeout=5)
    check("empty allowlist refuses to start", proc.returncode, 1)
    os.rmdir(tmp)


asyncio.run(e2e())
print(f"=== SUMMARY: {PASS} passed, {FAIL} failed ===")
sys.exit(1 if FAIL else 0)

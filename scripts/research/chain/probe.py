# SPDX-License-Identifier: Apache-2.0
"""Offline, fixed-question experiment. Run via client-ip/run.sh --chain only."""
from collections import Counter
from contextlib import contextmanager, ExitStack
import http.client
import json
import os
from pathlib import Path
import runpy
from select import select
import signal
import socket
import ssl
from statistics import median, quantiles
import struct
import subprocess
import time
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
dns = SimpleNamespace(**runpy.run_path(str(ROOT / "ingress/probe.py")))
agh = SimpleNamespace(**runpy.run_path(str(ROOT / "client-ip/probe.py")))
LO, A, B = dns.LO, agh.A, agh.B
BRIDGE, PLAIN, ISP = dns.DIRECT[1], 15335, 15338
NAME = "policy.test"


@contextmanager
def front(port, cache=150):
    with ExitStack() as stack:
        child = stack.enter_context(subprocess.Popen([
            "./dnsmasq-2.91/src/dnsmasq", "--keep-in-foreground", "--log-facility=-",
            "--conf-file=/dev/null",
            "--pid-file=", "--no-resolv", "--no-hosts", "--bind-interfaces",
            "--listen-address=127.0.0.1,::1", f"--port={dns.PORT}", f"--cache-size={cache}",
            "--strip-subnet", "--add-subnet=32,128", f"--server=/{NAME}/{LO}#{port}",
            f"--server={LO}#{dns.PROXY[1]}", "--address=/ready.test/198.51.100.99"],
            stderr=subprocess.PIPE))
        stack.callback(child.terminate)
        ready = dns.fixture(stack, (A, 0))
        for _ in range(100):
            if child.poll() is not None:
                raise RuntimeError(child.stderr.read())
            ready.sendto(dns.query("ready.test", False), (LO, dns.PORT))
            if select([ready], [], [], 0.025)[0]:
                dns.check(ready.recv(4096), None)
                break
        else:
            raise TimeoutError("dnsmasq did not start")
        yield child.pid


def send(stack, src, name=NAME, tcp=False, edns=True):
    sock = dns.fixture(stack, (src, 0), socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM)
    sock.connect(("::1" if ":" in src else LO, dns.PORT))
    packet = dns.query(name, edns)
    if tcp:
        dns.send_tcp(sock, packet)
    else:
        sock.send(packet)

    def receive(ip):
        data = dns.recv_tcp(sock) if tcp else sock.recv(4096)
        q = dns.question(name)
        ident, flags, qd, an, _, _ = struct.unpack("!6H", data[:12])
        assert (ident, flags & 15, qd, an) == (42, 0, 1, 1), data
        assert data[12:12 + len(q)].lower() == q
        answer = data[12 + len(q):]
        assert answer[:6] == b"\xc0\x0c\x00\x01\x00\x01" and answer[10:12] == b"\0\4", data
        assert socket.inet_ntoa(answer[12:16]) == ip, (src, ip, data)
        sock.close()

    return receive


def accept(stack, listener, name):
    if listener.type == socket.SOCK_STREAM:
        sock, peer = listener.accept()
        stack.enter_context(sock)
        sock.settimeout(dns.TIMEOUT)
        data = dns.recv_tcp(sock)

        def reply(answer):
            dns.send_tcp(sock, answer)
    else:
        data, peer = listener.recvfrom(4096)

        def reply(answer):
            listener.sendto(answer, peer)
    assert peer[0] == LO
    who = dns.identity(data, name)
    if listener.getsockname()[1] == BRIDGE:
        # Only this static fixture, with one full-width ECS. Discard the entire OPT.
        assert who in (A, B) and name == NAME
        assert struct.unpack("!4H", data[4:12]) == (1, 0, 0, 1)
    else:
        assert who is None, (name, who)
    return data, who, reply


def relay(entry, connection):
    data, who, reply = entry
    # Preserve the forwarder's ID and randomized question case. Accept A/IN only.
    packet = data[:10] + b"\0\0" + data[12:12 + len(dns.question(NAME))]
    assert packet[2:].lower() == agh.query("policy")[2:]
    reply(agh.forward(packet, (who,), connection, True))


def check(core, stack, pool):
    ctx = ssl.create_default_context(cafile="cert.pem")

    def connect(src):
        conn = http.client.HTTPSConnection(LO, 18443, context=ctx, timeout=agh.TIMEOUT,
                                            source_address=(src, 0))
        stack.callback(conn.close)
        for _ in range(100):
            assert core.poll() is None
            try:
                conn.connect()
                return conn
            except ConnectionRefusedError:
                time.sleep(0.04)
        raise TimeoutError("DoH not ready")

    admin, left, right = map(connect, [LO, agh.TRUSTED, agh.TRUSTED])

    def get(path):
        admin.request("GET", "/control/" + path)
        resp = admin.getresponse()
        body = resp.read()
        if path == "status" and resp.status in (404, 503):
            return {}
        assert resp.status == 200
        return json.loads(body)

    for _ in range(100):
        if get("status").get("running"):
            break
        time.sleep(0.04)
    else:
        raise TimeoutError("AGH DNS did not start")

    upstream = agh.udp(LO, agh.DIRECT)
    stack.enter_context(upstream)
    isp = dns.fixture(stack, (LO, ISP))
    expected = Counter()
    allowed, blocked, synthetic = agh.address("policy"), agh.BLOCKED, "198.51.100.99"

    def verify():
        records = get("querylog?limit=100")["data"]
        counts = get("stats")["top_clients"]
        actual = Counter((item["client"], item["client_proto"], item["cached"],
                          item["reason"] == "FilteredBlackList") for item in records)
        assert all(row["question"]["name"].rstrip(".") == NAME for row in records)
        assert actual == expected, (actual, expected)
        assert {k: v for row in counts for k, v in row.items()} == Counter(
            row[0] for row in expected.elements()), counts
        assert not select([upstream, isp, *proxy.values(), *bridge.values()], [], [], 0)[0]

    def sockets(addr):
        both = {tcp: dns.fixture(stack, addr, socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM)
                for tcp in (False, True)}
        both[True].listen(4)
        return both

    def other(listener, src, name, tcp=False):
        with ExitStack() as local:
            done = send(local, src, name, tcp)
            data, _, reply = accept(local, listener, name)
            reply(dns.answer(data, name, None))
            done(synthetic)

    bridge, proxy = sockets(dns.DIRECT), sockets(dns.PROXY)
    original = (left.sock, right.sock)
    with front(BRIDGE):
        verify()
        for i, tcp in enumerate([False, False, True, True]):
            with ExitStack() as local:
                # First hold the permitted request at AGH's own upstream.
                one = send(local, B, tcp=tcp, edns=i % 2 == 1)
                first = accept(local, bridge[tcp], NAME)
                assert first[1] == B
                pending = pool.submit(relay, first, left)

                def overlap():
                    two = send(local, A, tcp=tcp, edns=i % 2 == 1)
                    second = accept(local, bridge[tcp], NAME)
                    assert second[1] == A
                    relay(second, right)
                    two(blocked)
                    other(proxy[tcp], A if i % 2 else B, f"proxy{i}.test", tcp)

                if i == 0:
                    agh.respond(upstream, "policy", overlap)
                else:
                    overlap()
                pending.result(timeout=agh.TIMEOUT)
                one(allowed)
                expected[B, "doh", i != 0, False] += 1
                expected[A, "doh", False, True] += 1
                verify()
                left, right = right, left
        assert (left.sock, right.sock) == original

        # Same client, same question, different source ports. A local DNS answer
        # on the same listener serves as a FIFO barrier while the bridge waits.
        with ExitStack() as local:
            pair = [send(local, A) for _ in range(2)]
            send(local, A, "ready.test", edns=False)(synthetic)
            relay(accept(local, bridge[False], NAME), left)
            for finish in pair:
                finish(blocked)
            expected[A, "doh", False, True] += 1
            verify()

    # Deliberate cold switch after all requests complete, not failure detection.
    with front(PLAIN), ExitStack() as local:
        send(local, A)(allowed)
        expected[LO, "", True, False] += 1
        other(proxy[False], B, "plain.test")
        verify()
    core.send_signal(signal.SIGSTOP)
    try:
        with front(ISP):
            other(isp, A, NAME)
            other(proxy[False], B, "down.test")
    finally:
        core.send_signal(signal.SIGCONT)
    verify()
    with front(BRIDGE), ExitStack() as local:
        done = send(local, A)
        relay(accept(local, bridge[False], NAME), left)
        done(blocked)
        expected[A, "doh", False, True] += 1
        other(proxy[False], B, "restored.test")
        verify()
    print(f"ok {A} + {B}: UDP/TCP 4 blocked, 4 allowed, same IP 2 to 1, proxy 7, plain/ISP/restore verified")

    # Compare a single warm name, no outstanding work. Includes the test harness.
    def peak(pid):
        # "proc" inside the fixture is mounted in the private PID namespace.
        data = Path(f"proc/{pid}/status").read_text()
        return int(next(x for x in data.splitlines() if x.startswith("VmHWM:")).split()[1])

    cases = [(PLAIN, 150, 1), (PLAIN, 0, 330), (BRIDGE, 150, 330)]
    for endpoint, cache, hits in (reversed(cases) if ":" in B else cases):
        timings = []
        before = get("stats")["num_dns_queries"]
        with front(endpoint, cache) as pid:
            for i in range(330):
                with ExitStack() as local:
                    start = time.perf_counter_ns()
                    done = send(local, B, edns=False)
                    if endpoint == BRIDGE:
                        relay(accept(local, bridge[False], NAME), left)
                    done(allowed)
                    if i >= 30:
                        timings.append((time.perf_counter_ns() - start) / 1000)
            delta = get("stats")["num_dns_queries"] - before
            assert delta == hits, (delta, hits)
            rss = [peak(p) for p in (pid, core.pid, os.getpid())]
        print(f"port={endpoint} cache={cache} n=300 microseconds median={median(timings):.1f} "
              f"p95={quantiles(timings, n=20)[18]:.1f} AGH={delta} maxRSS_KiB(dns,AGH,test)={rss}")
        assert not select([upstream, isp, *proxy.values(), *bridge.values()], [], [], 0)[0]


if __name__ == "__main__":
    agh.main(check)

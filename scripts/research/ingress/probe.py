# SPDX-License-Identifier: Apache-2.0
"""Synthetic DNS only. Run in run.sh's private network namespace."""
from collections import Counter
from contextlib import ExitStack
from ipaddress import ip_address
from pathlib import Path
from select import select
from socket import AF_INET, AF_INET6, SOCK_DGRAM, SOCK_STREAM, SOL_SOCKET, SO_REUSEADDR, if_nameindex, socket
from struct import pack, unpack
from subprocess import Popen
import sys

LO, PORT = "127.0.0.1", 15330
DIRECT, PROXY, OTHER = (LO, 15331), (LO, 15332), ("198.51.100.200", 15331)
A, B, V6 = "192.0.2.11", "192.0.2.12", "2001:db8::12"
ANS = {A: 11, B: 12, V6: 13, "192.0.2.13": 14, "192.0.2.14": 15, None: 99}
TIMEOUT = 3


def fixture(stack, addr, kind=SOCK_DGRAM):
    sock = stack.enter_context(socket(AF_INET6 if ":" in addr[0] else AF_INET, kind))
    sock.settimeout(TIMEOUT)
    if kind == SOCK_STREAM:
        sock.setsockopt(SOL_SOCKET, SO_REUSEADDR, 1)
    sock.bind(addr)
    return sock


def question(name):
    return b"".join(bytes([len(x)]) + x.encode() for x in name.split(".")) + b"\0\0\1\0\1"


def query(name, edns):
    # Same transaction ID on every socket. Include an unrelated prefix as a control.
    opt = b""
    if edns:
        ecs = pack("!HHHBB4B", 8, 8, 1, 32, 0, 192, 0, 2, 99)
        opt = pack("!BHHIH", 0, 41, 1232, 0, len(ecs)) + ecs
    return pack("!6H", 42, 256, 1, 0, 0, int(edns)) + question(name) + opt


def identity(packet, name):
    q = question(name)
    assert packet[12:12 + len(q)].lower() == q
    extra = packet[12 + len(q):]
    if not extra:
        return None
    root, rr, _, _, size = unpack("!BHHIH", extra[:11])
    assert (root, rr, size) == (0, 41, len(extra) - 11)
    if size:
        code, length, family, prefix, scope = unpack("!HHHBB", extra[11:19])
        source = ip_address(extra[19:])
        assert (code, length, family, prefix, scope) == (
            8, size - 4, 1 if source.version == 4 else 2, len(source.packed) * 8, 0)
        return str(source)
    return None


def answer(packet, name, who):
    # Distinct answers make accidental fanout across clients visible.
    q = packet[12:12 + len(question(name))]
    rr = pack("!HHHIH4B", 0xC00C, 1, 1, 120, 4, 198, 51, 100, ANS[who])
    return packet[:2] + pack("!5H", 0x8180, 1, 1, 0, 0) + q + rr


def check(packet, who):
    qid, flags, qd, an, _, _ = unpack("!6H", packet[:12])
    assert (qid, flags & ~0x0400, qd, an) == (42, 0x8180, 1, 1), packet
    assert b"\xC6\x33\x64" + bytes([ANS[who]]) in packet, packet


def send_tcp(sock, data):
    sock.sendall(pack("!H", len(data)) + data)


def recv_tcp(sock):
    with sock.makefile("rb") as stream:
        n, = unpack("!H", stream.read(2))
        data = stream.read(n)
        assert len(data) == n
        return data


def run(binary, patched):
    if (not __debug__ or if_nameindex() != [(1, "lo")]
            or Path("/proc/net/route").read_text().splitlines()[1:]):
        raise SystemExit("requires run.sh's private, loopback-only namespace and enabled assertions")
    with ExitStack() as stack:
        upstream = [fixture(stack, addr) for addr in (DIRECT, PROXY, OTHER)]
        dns = stack.enter_context(Popen([
            binary, "--no-daemon", "--conf-file=/dev/null", "--pid-file=", "--no-resolv",
            "--no-hosts", "--bind-interfaces", "--listen-address=127.0.0.1,::1",
            f"--port={PORT}", "--all-servers", "--strip-subnet", "--add-subnet=32,128",
            "--dns-forward-max=4", "--server=/direct.test/127.0.0.1#15331",
            "--server=/other.test/198.51.100.200#15331",
            "--server=/mixed.test/127.0.0.1#15331", "--server=/mixed.test/127.0.0.1#15332",
            "--server=127.0.0.1#15332", "--address=/ready.test/198.51.100.99"]))
        stack.callback(dns.terminate)
        ready = fixture(stack, (A, 0))
        for _ in range(100):
            assert dns.poll() is None
            ready.sendto(query("ready.test", False), (LO, PORT))
            if select([ready], [], [], 0.03)[0]:
                check(ready.recv(4096), None)
                break
        else:
            raise TimeoutError("dnsmasq did not start")

        ready6 = fixture(stack, (V6, 0))

        def batch(name, sources, targets, edns=False, cached=False, refused=False):
            observed = []
            clients = []
            with ExitStack() as local:
                for src in sources:
                    client = fixture(local, (src, 0))
                    dest = ("::1" if ":" in src else LO, PORT)
                    client.connect(dest)
                    clients.append(client)
                    client.send(query(name, edns))
                    # A local answer on the same listener is a FIFO barrier. Hold all upstream
                    # replies until every client has sent its query, including merged requests.
                    gate = ready6 if ":" in src else ready
                    gate.sendto(query("ready.test", False), dest)
                    check(gate.recv(4096), None)
                for responder in upstream:
                    while select([responder], [], [], 0)[0]:
                        data, addr = responder.recvfrom(4096)
                        observed.append((responder, data, addr, identity(data, name)))
                if refused:
                    assert clients.pop().recv(4096)[3] & 15 == 5  # REFUSED
                    sources = sources[:-1]
                expected = Counter()
                for target in targets:
                    if not cached:
                        keys = set(sources) if patched and targets == [DIRECT] else {None if patched else sources[0]}
                        expected.update((target, key) for key in keys)
                actual = Counter((s.getsockname(), who) for s, _, _, who in observed)
                assert actual == expected, (name, actual, expected)
                for responder, packet, addr, who in reversed(observed):
                    responder.sendto(answer(packet, name, who), addr)
                for client, src in zip(clients, sources):
                    key = (src if targets == [DIRECT] else None) if patched else sources[0]
                    check(client.recv(4096), key)
                return len(observed)

        # Two queries from A use different local ports. B and V6 have distinct addresses.
        for edns in (False, True):
            prefix = ("ecs" if edns else "plain") + "."
            sources = [A, B, A, V6]
            direct = batch(prefix + "direct.test", sources, [DIRECT], edns)
            proxy = batch(prefix + "proxy.test", sources, [PROXY], edns)
            repeat = batch(prefix + "proxy.test", [B], [PROXY], edns, cached=patched)
            retry = batch(prefix + "direct.test", [B], [DIRECT], edns)
            batch(prefix + "mixed.test", [B], [DIRECT, PROXY], edns)
            batch(prefix + "other.test", [V6], [OTHER], edns)
            print(binary, prefix, "direct/proxy/next-direct/next-proxy", direct, proxy, retry, repeat)

        five = [A, B, V6, "192.0.2.13", "192.0.2.14"]
        active = batch("five.direct.test", five, [DIRECT], refused=patched)
        print(binary, "5 clients at limit 4, upstream/REFUSED", active, int(patched))
        batch("five.direct.test", five[-1:], [DIRECT])  # capacity recovers

        for target, name in [(DIRECT, "tcp.direct.test"), (PROXY, "tcp.proxy.test")]:
            listener = fixture(stack, target, SOCK_STREAM)
            listener.listen(1)
            client = fixture(stack, (V6, 0), SOCK_STREAM)
            client.connect(("::1", PORT))
            send_tcp(client, query(name, True))
            server = stack.enter_context(listener.accept()[0])
            server.settimeout(TIMEOUT)
            data = recv_tcp(server)
            key = identity(data, name)
            assert key == (V6 if not patched or target == DIRECT else None)
            send_tcp(server, answer(data, name, key))
            check(recv_tcp(client), key)
            client.close()
            server.close()
            print(binary, name, "client", key)


if __name__ == "__main__":
    run(sys.argv[1], False)
    run(sys.argv[2], True)

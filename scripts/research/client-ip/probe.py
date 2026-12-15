# SPDX-License-Identifier: Apache-2.0
"""Synthetic .test split and two fixed UDP responders. Run only via run.sh."""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import http.client
import json
from pathlib import Path
import select
import socket
import ssl
import struct
import subprocess
import sys
import time


LOCAL, TRUSTED, OTHER = "127.0.0.1", "127.0.0.9", "127.0.0.8"
DIRECT, PROXY = 15336, 15337
A, B = "192.0.2.11", {"4": "192.0.2.12", "6": "2001:db8::12"}[sys.argv[1]]
ANSWERS = {"alpha": 101, "beta": 102, "shared": 103, "control": 104, "policy": 105, "proxy": 106}
BLOCKED = "0.0.0.0"
TIMEOUT = 5


def udp(address, port=0):
    sock = socket.socket(socket.AF_INET6 if ":" in address else socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(TIMEOUT)
    sock.bind((address, port))
    return sock


def query(name):
    # Identical ID even across simultaneous clients. No client-supplied EDNS.
    return (struct.pack("!6H", 42, 0x0100, 1, 0, 0, 0)
            + bytes([len(name)]) + name.encode() + b"\x04test\0\0\1\0\1")


def address(name):
    return "198.51.100." + str(ANSWERS[name])


def respond(sock, expected, while_pending=None):
    packet, peer = sock.recvfrom(4096)
    question = query(expected)[12:]
    assert peer[0] == LOCAL and packet[12:12 + len(question)].lower() == question
    if expected == "proxy":
        # The whole datagram must be the original question, with no ECS or extra metadata.
        assert packet == query("proxy")
    else:
        # AGH may add an empty EDNS OPT. Never accept identity options here.
        tail = packet[12 + len(question):]
        assert not tail or (len(tail) == 11 and tail[:3] == b"\0\0\x29" and tail[-2:] == b"\0\0")
    if while_pending:
        while_pending()
    answer = struct.pack("!5H", 0x8180, 1, 1, 0, 0) + packet[12:12 + len(question)]
    answer += struct.pack("!HHHIH", 0xC00C, 1, 1, 120, 4) + socket.inet_aton(address(expected))
    sock.sendto(packet[:2] + answer, peer)


def forward(packet, peer, connection, send_ip):
    # Synthetic first hop: only the exact, option-free proxy.test fixture bypasses AGH.
    if packet == query("proxy"):
        with udp(LOCAL) as sock:
            sock.connect((LOCAL, PROXY))
            sock.send(packet)
            return sock.recv(4096)
    headers = {"Content-Type": "application/dns-message", "Accept": "application/dns-message"}
    if send_ip:
        headers["X-Real-IP"] = peer[0]
    connection.request("POST", "/dns-query", packet, headers)
    response = connection.getresponse()
    assert response.status == 200 and response.getheader("Content-Type") == "application/dns-message"
    return response.read()


def check(core, files, pool):
    ctx = ssl.create_default_context(cafile="cert.pem")

    def connect(source):
        conn = http.client.HTTPSConnection(
            LOCAL, 18443, source_address=(source, 0), timeout=TIMEOUT, context=ctx)
        files.callback(conn.close)
        for _ in range(100):
            assert core.poll() is None, "AGH exited"
            try:
                conn.connect()
                assert conn.sock.getsockname()[0] == source
                return conn
            except ConnectionRefusedError:
                time.sleep(0.04)
        raise TimeoutError("AGH HTTPS server did not start")

    admin, first, second, untrusted = map(connect, [LOCAL, TRUSTED, TRUSTED, OTHER])
    original = first.sock
    direct = files.enter_context(udp(LOCAL, DIRECT))
    proxy = files.enter_context(udp(LOCAL, PROXY))
    relays = {ip: files.enter_context(udp(ip)) for ip in (LOCAL, "::1")}
    expected = Counter()

    def get(url, startup=False):
        admin.request("GET", "/control/" + url)
        response = admin.getresponse()
        body = response.read()
        if startup and response.status in (404, 503):
            return {}
        assert response.status == 200, (url, response.status)
        return json.loads(body)

    def verify():
        data = get("querylog?limit=100")["data"]
        counts = get("stats")["top_clients"]
        actual = Counter((i["question"]["name"].rstrip("."), i["client"], i["client_proto"]) for i in data)
        assert actual == expected, (actual, expected)
        totals = Counter(client for _, client, _ in expected.elements())
        assert {ip: n for row in counts for ip, n in row.items()} == totals, counts
        return data

    def begin(src, name, conn=first, send_ip=True):
        client = files.enter_context(udp(src))
        relay = relays["::1" if ":" in src else LOCAL]
        client.connect(relay.getsockname())
        client.send(query(name))
        packet, peer = relay.recvfrom(4096)
        assert peer[0] == src and packet == query(name)
        if name != "proxy":
            identity = OTHER if conn is untrusted else src if send_ip else TRUSTED
            expected[name + ".test", identity, "doh"] += 1
        result = pool.submit(forward, packet, peer, conn, send_ip)

        def finish():
            relay.sendto(result.result(timeout=TIMEOUT), peer)
            reply = client.recv(4096)
            client.close()
            txid, flags, qd, an, _, _ = struct.unpack("!6H", reply[:12])
            assert (txid, flags & 15, qd, an) == (42, 0, 1, 1)
            ip = BLOCKED if (src, name) == (A, "policy") else address(name)
            assert socket.inet_ntoa(reply[-4:]) == ip, (src, name, ip)

        return finish

    # The HTTPS listener may accept connections before DNS is fully initialized.
    for _ in range(100):
        if get("status", startup=True).get("running"):
            break
        time.sleep(0.04)
    else:
        raise TimeoutError("AGH DNS did not start")
    verify()
    for ip, name in [(A, "alpha"), (B, "beta"), (A, "shared"), (B, "shared")]:
        finish = begin(ip, name)
        if (ip, name) != (B, "shared"):
            respond(direct, name)
        finish()
    assert first.sock is original
    verify()
    finish = begin(A, "control", untrusted)
    respond(direct, "control")
    finish()
    begin(B, "control", send_ip=False)()
    verify()

    # Leave the allowed query pending on AGH's upstream. The other client must
    # get its own blocked answer while that identical name/ID remains in flight.
    def overlap():
        blocked = begin(A, "policy", second)
        proxy_clients = [begin(ip, "proxy") for ip in (A, B)]
        for _ in proxy_clients:
            respond(proxy, "proxy")
        for done in proxy_clients:
            done()
        blocked()

    allowed = begin(B, "policy")
    respond(direct, "policy", overlap)
    allowed()

    # Warm cache, reverse which TLS connection serves each client.
    for _ in range(3):
        blocked = begin(A, "policy")
        allowed = begin(B, "policy", second)
        allowed()
        blocked()
    data = verify()
    policy = [item for item in data if item["question"]["name"].rstrip(".") == "policy.test"]
    assert Counter((i["client"], i["reason"], i["cached"]) for i in policy) == {
        (A, "FilteredBlackList", False): 4,
        (B, "NotFilteredNotFound", False): 1,
        (B, "NotFilteredNotFound", True): 3,
    }
    assert not select.select([direct, proxy], [], [], 0)[0], "unexpected duplicate upstream packet"
    assert first.sock is original
    print(f"ok {A} + {B}: DoH {len(data)}, 4 blocked, 4 allowed (3 cached), proxy 2, controls 2")


def main(test=check):
    if (not __debug__ or socket.if_nameindex() != [(1, "lo")]
            or Path("/proc/net/route").read_text().splitlines()[1:]):
        raise SystemExit("requires run.sh's private, loopback-only namespace and enabled assertions")
    work = "/work" + sys.argv[1]
    with open("agh.log", "w") as log:
        core = subprocess.Popen(["chroot", ".", "/AdGuardHome", "--no-check-update", "-w", work,
                                 "-c", work + "/AdGuardHome.yaml"], stdout=log, stderr=log)
        try:
            with ExitStack() as files, ThreadPoolExecutor(max_workers=4) as pool:
                test(core, files, pool)
        except Exception:
            if core.poll() is not None:
                print(Path("agh.log").read_text()[-1200:], file=sys.stderr)
            raise
        finally:
            if core.poll() is None:
                core.terminate()
                try:
                    core.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    core.kill()
                    core.wait()


if __name__ == "__main__":
    main()

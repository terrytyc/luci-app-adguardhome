# SPDX-License-Identifier: Apache-2.0
"""Compare a pending UDP retry with a fresh lookup after a servers-file reload."""
from contextlib import ExitStack
from ipaddress import ip_address
from pathlib import Path
from select import select
from signal import SIGHUP
from socket import if_nameindex
from subprocess import Popen
import sys

if not __debug__ or if_nameindex() != [(1, "lo")] or Path("/proc/net/route").read_text().splitlines()[1:]:
    raise SystemExit("requires run.sh's private, loopback-only namespace and enabled assertions")

# Python -I excludes the script directory. Use only the fixture copied into our private dir.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from probe import A, DIRECT, LO, PORT, PROXY, V6, answer, check, fixture, identity, query


def run(binary, checked, mixed):
    source = V6 if mixed else A
    name = "retry.direct.test"
    dest = ("::1" if mixed else LO, PORT)
    servers = Path("servers.txt").resolve()
    direct = f"server=/direct.test/{LO}#{DIRECT[1]}\n"
    proxy = f"server=/direct.test/{LO}#{PROXY[1]}\n"
    servers.write_text(direct)

    with ExitStack() as stack:
        local, other = (fixture(stack, endpoint) for endpoint in (DIRECT, PROXY))
        client = fixture(stack, (source, 0))
        dns = stack.enter_context(Popen([
            binary, "--no-daemon", "--conf-file=/dev/null", "--pid-file=", "--no-resolv",
            "--no-hosts", "--bind-interfaces", "--listen-address=127.0.0.1,::1",
            f"--port={PORT}", "--all-servers", "--strip-subnet", "--add-subnet=32,128",
            "--fast-dns-retry=420,3000", f"--servers-file={servers}",
            "--address=/ready.test/198.51.100.99"]))
        stack.callback(dns.terminate)
        for _ in range(100):
            assert dns.poll() is None
            client.sendto(query("ready.test", False), dest)
            if select([client], [], [], 0.03)[0]:
                check(client.recv(4096), None)
                break
        else:
            raise TimeoutError("dnsmasq did not start")

        # Hold the original answer. No client retransmission can cause the next packet.
        request = query(name, mixed)
        client.sendto(request, dest)
        original = local.recv(4096)
        assert identity(original, name) == source
        servers.write_text((direct if mixed else "") + proxy)
        dns.send_signal(SIGHUP)

        retry, peer = other.recvfrom(4096)
        assert retry[:2] == original[:2]
        assert identity(retry, name) == (None if checked else source)
        assert (retry == original) == (not checked)
        if mixed:
            assert local.recv(4096) == retry
        if checked:
            assert ip_address(source).packed not in retry
        other.sendto(answer(retry, name, None), peer)
        check(client.recv(4096), None)

        # Query the very same name again. A new lookup must use the reloaded group.
        client.sendto(request, dest)
        fresh, peer = other.recvfrom(4096)
        assert identity(fresh, name) is None
        if mixed:
            assert local.recv(4096) == fresh
        other.sendto(answer(fresh, name, None), peer)
        check(client.recv(4096), None)
        print(binary, "mixed" if mixed else "replaced", "retry/fresh ECS at second endpoint:",
              identity(retry, name), identity(fresh, name))


if __name__ == "__main__":
    original, candidate = sys.argv[1:]
    for both in (False, True):
        run(original, False, both)
        run(candidate, True, both)

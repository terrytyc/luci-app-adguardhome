# SPDX-License-Identifier: Apache-2.0
"""Cross-version controls for the stock DNS forwarding experiment."""
from contextlib import ExitStack
from pathlib import Path
from select import select
from socket import if_nameindex
from struct import pack
from subprocess import Popen
import sys

if [name for _, name in if_nameindex()] != ["lo"]:
    raise SystemExit("Use run.sh in a private loopback network namespace")
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ingress as dns

ADD = "--add-subnet=32,128"
STRIP = "--strip-subnet"
NOCACHE = "--cache-size=0"
DEST = (dns.LO, dns.PORT)
GIVEN = ["192.0.2.99", "192.0.2.98"]
dns.ANS.update({GIVEN[0]: 90, GIVEN[1]: 91})


def controls(binary, options):
    with ExitStack() as stack:
        direct, proxy = [dns.fixture(stack, addr) for addr in (dns.DIRECT, dns.PROXY)]
        clients = [dns.fixture(stack, (src, 0)) for src in (dns.A, dns.B)]
        gate = dns.fixture(stack, (dns.A, 0))
        proc = stack.enter_context(Popen([
            binary, "--no-daemon", "--conf-file=/dev/null", "--no-resolv", "--no-hosts",
            "--pid-file=", "--bind-interfaces", f"--listen-address={dns.LO}",
            f"--port={dns.PORT}", "--server=/direct.test/127.0.0.1#15331",
            "--server=127.0.0.1#15332", "--address=/ready.test/198.51.100.99", *options]))
        stack.callback(proc.terminate)

        def barrier():
            gate.sendto(dns.query("ready.test", False), DEST)
            if select([gate], [], [], 0.1)[0]:
                dns.check(gate.recv(4096), None)
                return True
            return False

        for _ in range(40):
            assert proc.poll() is None
            if barrier():
                break
        else:
            raise TimeoutError("dnsmasq did not start")

        for existing in (False, True):
            if existing and STRIP not in options:
                expected = GIVEN
            elif ADD in options:
                expected = [dns.A, dns.B]
            else:
                expected = [None, None]
            cached = expected[0] is None and NOCACHE not in options
            for branch, target in (("direct", direct), ("proxy", proxy)):
                name = f"control{int(existing)}.{branch}.test"

                def submit(i):
                    data = dns.query(name, existing)
                    if existing:
                        # Replace the last byte of the existing /32 option.
                        data = data[:-1] + bytes([99 - i])
                    clients[i].sendto(pack("!H", 701 + i) + data[2:], DEST)
                    assert barrier()

                def upstream(who):
                    # Both queries have been processed, neither has a reply yet.
                    assert select([direct, proxy], [], [], 0)[0] == [target]
                    data, addr = target.recvfrom(4096)
                    seen = dns.identity(data, name)
                    assert seen == who, (name, options, seen, who)
                    assert not select([direct, proxy], [], [], 0)[0]
                    target.sendto(dns.answer(data, name, seen), addr)
                    return seen

                def verify(i, who):
                    data = clients[i].recv(4096)
                    assert data[:2] == pack("!H", 701 + i)
                    dns.check(pack("!H", 42) + data[2:], who)

                submit(0)
                submit(1)
                first = upstream(expected[0])
                verify(0, first)
                verify(1, first)
                submit(1)
                if cached:
                    assert not select([direct, proxy], [], [], 0)[0]
                else:
                    upstream(expected[1])
                verify(1, expected[1])
                print(binary, options or "default", name, "concurrent=1", first,
                      "later=cache" if cached else f"later={expected[1]}")


if __name__ == "__main__":
    dns.run(sys.argv[1], patched=False)
    for cfg in ((), (ADD,), (STRIP,), (STRIP, ADD), (STRIP, ADD, NOCACHE)):
        controls(sys.argv[1], cfg)

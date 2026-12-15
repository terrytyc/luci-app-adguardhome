# SPDX-License-Identifier: Apache-2.0
"""Observe queries pending across a one-second synthetic local resolver outage."""
from collections import Counter
from contextlib import ExitStack
from pathlib import Path
from select import select
import socket
import subprocess
import time
import struct

from probe import ROOT, CLIENTS, LOCAL, REMOTE, FRONT, TUN, query, read_dns, events


def observe(app, kind):
    with ExitStack() as stack:
        def bind(endpoint):
            s = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            s.bind(endpoint)
            return s

        def launch(args):
            process = stack.enter_context(subprocess.Popen(
                ['chroot', 'root', *args], stderr=subprocess.DEVNULL, stdout=subprocess.DEVNULL))
            stack.callback(process.terminate)
            return process

        services = [bind(REMOTE)]
        if kind != 'closed':
            services.append(bind(LOCAL))
        core = launch(['/usr/bin/xray', 'run', '-c', f'/tmp/{app}/core.json'])
        front = launch(['/usr/sbin/dnsmasq', '--no-daemon', '--port=1053', '--user=root',
                        '--group=root', '--listen-address=127.0.0.1', '--bind-interfaces',
                        '--no-hosts', '--cache-size=0', f'--conf-file=/tmp/{app}/run.conf'])
        for _ in range(100):
            assert front.poll() is None and core.poll() is None
            udp = Path('root/proc/net/udp').read_text()
            if all(f'0100007F:{port:04X}' in udp for _, port in (FRONT, TUN)):
                break
            time.sleep(.02)
        else:
            raise TimeoutError('DNS sockets did not start')

        clients = {}
        pending = ['defined', 'list', 'proxy', 'ordinary', 'tunnel']
        sent = Counter()
        counts = Counter()
        reached = {k: [] for k in pending}
        replies = {k: [] for k in pending}
        start = time.monotonic()
        for i in range(14):
            if i == 2 and kind == 'closed':
                services.append(bind(LOCAL))
            for label in pending:
                if label == 'ordinary' and i < 2:
                    continue
                client = bind((CLIENTS[0], 0))
                client.connect(TUN if label == 'tunnel' else FRONT)
                data = query(label + '.example.org', 1, None)
                txid = (100 + i).to_bytes(2, 'big')
                client.send(txid + data[2:])
                clients[client] = (label, i, txid)
                sent[label] += 1
            end = start + (i + 1) * .5
            while time.monotonic() < end:
                ready = select(services + list(clients), [], [], max(0, end - time.monotonic()))[0]
                for sock in ready:
                    packet, peer = sock.recvfrom(4096)
                    elapsed = time.monotonic() - start
                    if sock in services:
                        remote = sock.getsockname() == REMOTE
                        response = read_dns(packet, 'mock', peer[0])
                        _, _, ecs, qname, typ = events.pop()
                        label = qname.split('.')[0].lower()
                        assert (label == 'proxy') == remote and ecs == '-' and typ == 1
                        reached[label].append(round(elapsed, 3))
                        if remote or i >= 2:
                            sock.sendto(response, peer)
                        elif kind == 'servfail':
                            # Keep the same question, supply a prompt failure without answer RRs.
                            question = response[12:12 + len(qname) + 6]
                            sock.sendto(response[:2] + struct.pack('!5H', 0x8182, 1, 0, 0, 0) + question, peer)
                    else:
                        label, index, txid = clients.pop(sock)
                        assert packet[:2] == txid
                        ok = (packet[3] & 15) == 0 and packet[6:8] == b'\0\1'
                        if ok and elapsed - .5 * index < .35:
                            counts[label] += 1
                        replies[label].append((index, round(elapsed, 3), ok))
        for k in pending:
            hits = [t for i, t, ok in replies[k] if ok]
            assert hits and reached[k], (app, kind, k, replies[k])
            if k in ('ordinary', 'proxy'):
                assert len(hits) == sent[k]
            print(app, kind, k, counts[k], '/', sent[k], 'first', min(hits, default=None),
                  'upstream', reached[k][:6], 'errors', sum(1 for _, _, ok in replies[k] if not ok), flush=True)


if __name__ == '__main__':
    if not __debug__ or not (ROOT / '.agh-routing-fixture').exists() or socket.if_nameindex() != [(1, 'lo')]:
        raise SystemExit('Requires the private loopback-only test environment')
    subprocess.run(['chroot', 'root', '/bin/busybox', 'ip', 'addr', 'add',
                    CLIENTS[0] + '/32', 'dev', 'lo'], check=True)
    subprocess.run(['chroot', 'root', '/bin/sh', '/tmp/generate.sh', 'direct'], check=True)
    for name in ('passwall', 'passwall2'):
        for state in ('closed', 'silent', 'servfail'):
            observe(name, state)

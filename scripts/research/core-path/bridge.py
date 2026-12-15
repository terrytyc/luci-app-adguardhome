# SPDX-License-Identifier: Apache-2.0
"""One generated front-end, a private per-request adapter, real Xray and AGH."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import http.client
import json
from pathlib import Path
from select import select
import socket
import ssl
import subprocess
import time

from probe import CLIENTS, FRONT, LOCAL, REMOTE, ROOT, TUN, events, peek, query, read_dns

LO = '127.0.0.1'
RECEIVER = (LO, 15331)
UPSTREAM = (LO, 15336)


def compile_front():
    subprocess.run(['tar', '--no-same-owner', '-xf', 'dnsmasq-2.91.tar.xz'], check=True)
    for patch in ('selective.patch', 'reload.patch'):
        with open(patch, 'rb') as f:
            subprocess.run(['patch', '-s', '--batch', '--fuzz=0', '-d', 'dnsmasq-2.91', '-p1'],
                           stdin=f, check=True)
    subprocess.run(['make', '-s', '-j2', '-C', 'dnsmasq-2.91'], check=True)
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1',
                    '-nodes', '-days', '1', '-subj', '/CN=doh.test', '-addext', 'subjectAltName=IP:127.0.0.1',
                    '-keyout', 'root/key.pem', '-out', 'root/cert.pem'], check=True, stderr=subprocess.DEVNULL)


def relay(conn, data, source):
    conn.request('POST', '/dns-query', data,
                 {'Content-Type': 'application/dns-message', 'X-Real-IP': source})
    response = conn.getresponse()
    assert response.status == 200
    return response.read()


def exercise(stack, app):
    log = stack.enter_context(open('bridge.log', 'w'))

    def service(*args):
        p = stack.enter_context(subprocess.Popen(args, stdout=log, stderr=log))
        stack.callback(p.terminate)
        return p

    def udp(addr):
        s = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
        s.bind(addr)
        return s

    def connect(source):
        conn = http.client.HTTPSConnection(LO, 18443, timeout=3, source_address=(source, 0),
                                           context=ssl.create_default_context(cafile='root/cert.pem'))
        stack.callback(conn.close)
        for _ in range(100):
            try:
                conn.connect()
                return conn
            except ConnectionRefusedError:
                time.sleep(.03)
        raise TimeoutError('AGH DoH not ready')

    # Only change the endpoint for local groups on the first hop.
    original = (ROOT / app / 'run.conf').read_text()
    Path('front.conf').write_text(original.replace('127.0.0.1#15353', '127.0.0.1#15331'))
    fixture = Path('fixture.yaml').read_text().replace('policy.test', 'example.org')
    tap = stack.enter_context(socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3)))
    tap.bind(('lo', 0))
    work = ROOT / ('agh-' + app)
    work.mkdir()
    (work / 'AdGuardHome.yaml').write_text(fixture.replace('port: 15335', f'port: {LOCAL[1]}'))
    listener, upstream, remote = map(udp, (RECEIVER, UPSTREAM, REMOTE))
    service('chroot', 'root', '/usr/bin/AdGuardHome', '--no-check-update',
            '-w', '/' + str(work.relative_to('root')), '-c', '/' + str(work.relative_to('root')) + '/AdGuardHome.yaml')
    admin, left, right = map(connect, (LO, '127.0.0.9', '127.0.0.9'))

    def get(route):
        admin.request('GET', '/control/' + route)
        res = admin.getresponse()
        data = res.read()
        if route == 'status' and res.status in (404, 503):
            return {}
        assert res.status == 200
        return json.loads(data)

    for _ in range(100):
        if get('status').get('running'):
            break
        time.sleep(.03)
    else:
        raise TimeoutError('AGH DNS not ready')
    core = service('chroot', 'root', '/usr/bin/xray', 'run', '-c', f'/tmp/{app}/core.json')
    front = service('dnsmasq-2.91/src/dnsmasq', '--no-daemon', '--port=1053', '--listen-address=127.0.0.1',
                    '--bind-interfaces', '--no-hosts', '--strip-subnet', '--add-subnet=32,128',
                    '--conf-file=front.conf')
    for _ in range(100):
        assert core.poll() is None and front.poll() is None
        text = Path('root/proc/net/udp').read_text()
        if all(f'0100007F:{p:04X}' in text for _, p in (FRONT, TUN)):
            break
        time.sleep(.02)
    else:
        raise TimeoutError('DNS sockets not ready')
    pool = stack.enter_context(ThreadPoolExecutor(max_workers=2))
    expected = Counter()
    legs = Counter()

    def pair(label, warm):
        name = label + '.example.org'
        attributed = label == 'node' or (app == 'passwall' and label in ('list', 'china'))
        clients, jobs, seen = {}, [], {}
        order = reversed(CLIENTS) if warm else CLIENTS
        for address in order:
            client = udp((address, 0))
            client.connect(FRONT)
            client.send(query(name, 1, '198.51.100.99' if warm or not attributed else None))
            clients[client] = address
        end = time.monotonic() + 3
        while clients:
            assert time.monotonic() < end, (app, label, seen)
            for s in select([listener, upstream, remote, *clients], [], [], .005)[0]:
                data, peer = s.recvfrom(4096)
                if s in clients:
                    source = clients.pop(s)
                    assert data[:2] == b'\x12\x34' and data[3] & 15 == 0 and data[6:8] == b'\0\1'
                    want = 0 if attributed and source == CLIENTS[0] else 88 if label == 'proxy' else 61
                    assert data[-1] == want, (app, label, source, data[-4:])
                    s.close()
                    continue
                answer = read_dns(data, 'lab', peer[0])
                _, _, ecs, domain, typ = events.pop()
                assert domain.lower() == name and typ == 1
                if s == listener:
                    who = ecs.removesuffix('/32')
                    assert attributed and ecs == who + '/32' and who in CLIENTS and who not in seen
                    seen[who] = peer
                    # Only the fixed A question is accepted. Drop the complete OPT before DoH.
                    question = query(name, 1, None)[12:-11]
                    assert data[12:12+len(question)].lower() == question
                    clean = data[:10] + b'\0\0' + data[12:12+len(question)]
                    conn = (left, right)[CLIENTS.index(who) ^ warm]
                    jobs.append((pool.submit(relay, conn, clean, who), peer))
                    legs['doh'] += 1
                else:
                    assert ecs == '-' and (s == remote) == (label == 'proxy'), (ecs, name)
                    legs['remote' if s == remote else 'local'] += 1
                    s.sendto(answer[:-1] + bytes([88 if s == remote else 61]), peer)
            for job, peer in jobs[:]:
                if job.done() and len(seen) == 2:
                    listener.sendto(job.result(), peer)
                    jobs.remove((job, peer))
        # Check the datagrams *before* Xray could rebuild and discard ECS itself.
        while select([tap], [], [], 0)[0]:
            peek(tap)
        assert bool(events) == (not attributed), (label, events)
        for hop, peer, ecs, domain, typ in events:
            assert (hop, peer, ecs, domain.lower(), typ) == ('tun', LO, '-', name, 1)
            legs['tun'] += 1
        events.clear()
        if attributed:
            assert set(seen) == set(CLIENTS)
            for address in CLIENTS:
                expected[name, address, 'doh', warm and address == CLIENTS[1]] += 1
        elif label != 'proxy':
            expected[name, LO, '', False] += 1

    for label in ('node', 'list', 'china', 'defined', 'ordinary', 'proxy'):
        pair(label, False)
        if label == 'node' or (app == 'passwall' and label in ('list', 'china')):
            pair(label, True)
    items = get('querylog?limit=80')['data']
    actual = Counter((r['question']['name'].rstrip('.'), r['client'], r['client_proto'], r['cached']) for r in items)
    assert actual == expected, (actual, expected)
    stats = {ip: n for row in get('stats')['top_clients'] for ip, n in row.items()}
    assert stats == Counter(addr for _, addr, _, _ in expected.elements()), stats
    assert legs['local'] == 5 and legs['remote'] == 1
    assert legs['doh'] == stats[CLIENTS[0]] + stats[CLIENTS[1]]
    print(app, 'AGH', stats, 'observed', dict(legs), flush=True)


def run():
    compile_front()
    for name in ('passwall', 'passwall2'):
        try:
            with ExitStack() as stack:
                exercise(stack, name)
        except Exception:
            print(Path('bridge.log').read_text()[-1500:])
            raise

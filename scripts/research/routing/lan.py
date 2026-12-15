# SPDX-License-Identifier: Apache-2.0
"""Private synthetic LAN, actual nftables, AGH, generated split DNS and Xray."""
import asyncio as aio
from collections import Counter
from contextlib import ExitStack, contextmanager
import http.client
import json
import os
from pathlib import Path
import socket
import statistics
import struct
import subprocess as sp
import sys

from probe import LOCAL, REMOTE, ROOT, TYPES, events, query, read_dns, tcp_peer

A, B, V6 = '192.0.2.11', '192.0.2.12', '2001:db8::12'
EXEMPT = '192.0.2.43'
# Unrelated fixtures share the private kernel. Do not accidentally inherit
# the previous fixture's zone-0 DNAT. Explicit reuse tests retain a socket
# across entry, withdrawal, crash, port change and recovery.
UDP_PORTS = iter(range(20000, 30000))
ADDRESSES = ('192.0.2.1', '2001:db8::1')
ANSWERS = {'local': '192.0.2.1', 'remote': '192.0.2.2', 'blocked': '0.0.0.0',
           'lan': '192.0.2.88'}
SERVICES = ('chroot', 'root')


class Backend(aio.DatagramProtocol):
    def __init__(self, tag):
        self.tag = tag

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, packet, peer):
        reply = read_dns(packet, self.tag, peer[0])
        if self.tag == 'remote' and events[-1][-1] == 1:
            reply = reply[:-4] + socket.inet_aton(ANSWERS['remote'])
        self.transport.sendto(reply, peer)


def lan_socket(client, tcp):
    # A socket remains in its original namespace after the thread switches back.
    # Do not await anything between the two setns calls.
    peer_ns = f'root/proc/{int(sys.argv[1])}/ns/net'
    with open('root/proc/self/ns/net', 'rb') as router, open(peer_ns, 'rb') as peer:
        os.setns(peer.fileno(), 0)
        try:
            sock = socket.socket(socket.AF_INET6 if ':' in client else socket.AF_INET,
                                 socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM)
            sock.setblocking(False)
            sock.bind((client, 0 if tcp else next(UDP_PORTS)))
            return sock
        finally:
            os.setns(router.fileno(), 0)


async def ask(client, name, typ='A', tcp=False, port=53, reuse=None):
    loop = aio.get_running_loop()
    data = query(name, TYPES[typ], None)
    sock = reuse or lan_socket(client, tcp)
    try:
        await loop.sock_connect(sock, (ADDRESSES[int(':' in client)], port))
        if tcp:
            reader, writer = await aio.open_connection(sock=sock)
            try:
                writer.write(struct.pack('!H', len(data)) + data)
                await writer.drain()
                n, = struct.unpack('!H', await reader.readexactly(2))
                reply = await reader.readexactly(n)
            finally:
                writer.close()
        else:
            await loop.sock_sendall(sock, data)
            reply = await loop.sock_recv(sock, 4096)
        ident, flags, qd, an, _, _ = struct.unpack('!6H', reply[:12])
        assert (ident, flags & 15, qd) == (0x1234, 0, 1), (client, name, reply[:12])
        assert an == int(typ != 'HTTPS'), (name, typ, reply)
        pos = 12 + len(name) + 6
        assert reply[12:pos] == data[12:pos], (name, typ, reply[12:pos])
        if typ == 'A':
            assert reply[pos:pos+2] == b'\xc0\x0c', reply
            return socket.inet_ntoa(reply[pos+12:pos+16])
    finally:
        if not reuse:
            sock.close()


def nft(rules):
    sp.run([*SERVICES, '/usr/sbin/nft', '-f', '-'], text=True, input=rules + '\n', check=True)


def activate(seconds):
    nft('flush set inet client_dns active\n'
        f'add element inet client_dns active {{ 53 timeout {seconds}s }}')


def get(path):
    conn = http.client.HTTPConnection('127.0.0.1', 18300, timeout=2)
    try:
        conn.request('GET', '/control/' + path)
        resp = conn.getresponse()
        body = resp.read()
        if path == 'status' and resp.status in (404, 503):
            return {}
        assert resp.status == 200, (path, resp.status)
        return json.loads(body)
    finally:
        conn.close()


@contextmanager
def process(*args):
    with sp.Popen([*SERVICES, *args], stdout=sp.DEVNULL, stderr=sp.DEVNULL) as p:
        try:
            yield p
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=3)
                except sp.TimeoutExpired:
                    p.kill()


async def ready(core, front, port):
    for _ in range(140):
        assert core.poll() is None and front.poll() is None
        udp = (Path('root/proc/net/udp')).read_text()
        if all(f'0100007F:{port:04X}' in udp for port in (1153, 53, port)):
            return
        await aio.sleep(.025)
    raise TimeoutError('missing native branch')


async def ready_agh(proc):
    for _ in range(140):
        assert proc.poll() is None, 'AGH stopped'
        try:
            if get('status').get('running'):
                return
        except ConnectionRefusedError:
            pass
        await aio.sleep(.025)
    raise TimeoutError('missing AGH')


def entry(zone, port, replace=False):
    # The UDP selection must only be made once. If the lease expires
    # between raw and dstnat the zone already assigned remains decisive.
    rules = '''table inet client_dns {
 set active { type inet_service; flags timeout; timeout 15s; }
 chain select_client {
  type filter hook prerouting priority raw; policy accept;
  iifname "lan0" ip saddr 192.0.2.40-192.0.2.49 return
  iifname "lan0" ip daddr 192.0.2.1 udp dport @active ct zone set $ZONE
  iifname "lan0" ip6 daddr 2001:db8::1 udp dport @active ct zone set $ZONE
 }
 chain reply_client {
  type filter hook output priority raw; policy accept;
  oifname "lan0" ip saddr 192.0.2.1 udp sport $PORT ct zone set $ZONE
  oifname "lan0" ip6 saddr 2001:db8::1 udp sport $PORT ct zone set $ZONE
 }
 chain dns {
  type nat hook prerouting priority -102; policy accept;
  iifname "lan0" ip saddr 192.0.2.40-192.0.2.49 return
  iifname "lan0" ip daddr 192.0.2.1 ct zone $ZONE udp dport 53 dnat ip to 192.0.2.1:$PORT
  iifname "lan0" ip6 daddr 2001:db8::1 ct zone $ZONE udp dport 53 dnat ip6 to [2001:db8::1]:$PORT
  iifname "lan0" ip daddr 192.0.2.1 tcp dport @active dnat ip to 192.0.2.1:$PORT
  iifname "lan0" ip6 daddr 2001:db8::1 tcp dport @active dnat ip6 to [2001:db8::1]:$PORT
 }
}'''
    nft(('delete table inet client_dns\n' if replace else '') +
        rules.replace('$ZONE', str(zone)).replace('$PORT', str(port)))


async def test(app, separate):
    port = 11400 if separate else 53
    marker = f'{app}-{port}'
    work = ROOT / marker
    work.mkdir()
    assert port in (53, 11400) and port != 15335
    (work / 'upstreams').write_text(f'127.0.0.1:{port}\n')
    yaml = Path('lan.yaml').read_text().replace('FRONT_DIR', marker)
    (work / 'AdGuardHome.yaml').write_text(yaml)
    if separate:
        nft('add rule inet native split iifname "lan0" ip saddr 192.0.2.40-192.0.2.49 '
            'meta l4proto { tcp, udp } th dport 53 redirect to :53\n'
            'add rule inet native split iifname "lan0" meta l4proto { tcp, udp } '
            'th dport 53 counter redirect to :11400')
    entry(3839, 15335)
    expected = Counter()

    async def check(client, label, where, typ='A', tcp=False, record=True, reuse=None):
        events.clear()
        name = label + ('.lan' if where == 'lan' else '.example.org')
        result = await aio.wait_for(ask(client, name, typ, tcp, reuse=reuse), 4)
        if typ == 'A':
            assert result == ANSWERS[where], (marker, name, client, where, result, events)
        target = [] if where in ('lan', 'blocked', 'empty') else [where]
        assert [e[0] for e in events] == target, (marker, name, where, events)
        assert all(src not in (A, B, V6) and ecs == '-' and q.lower() == name and t == TYPES[typ]
                   for _, src, ecs, q, t in events), events
        if record:
            expected[client, name, typ] += 1

    async def check_exemption():
        # In the dedicated layout only, the policy bypass sends even a
        # proxy label to the synthetic system resolver. It never hits AGH.
        for tcp in (False, True):
            await check(EXEMPT, 'proxy', 'local' if separate else 'remote', tcp=tcp, record=False)

    async def benchmark(sock):
        # Interleave the order of the two paths. One warmup per label per
        # block. Measure the synthetic round-trip, never a WAN latency.
        measurements = {(on, label): [] for on in (False, True) for label in ('defined', 'proxy')}
        prev = get('stats')['num_dns_queries']
        now = aio.get_running_loop().time
        for on in (False, True, True, False):
            if on:
                activate(15)
            else:
                nft('flush set inet client_dns active')
            for i in range(51):
                for label, dest in [('defined', 'local'), ('proxy', 'remote')]:
                    start = now()
                    await check(A, label, dest, record=False, reuse=sock)
                    if i:
                        measurements[on, label].append((now() - start) * 1000)
        assert get('stats')['num_dns_queries'] == prev + 204
        for (on, label), samples in measurements.items():
            print(marker, 'agh' if on else 'native', label, len(samples),
                  'median/p95 ms %.3f %.3f' % (statistics.median(samples), sorted(samples)[94]))

    def verify():
        data = get('querylog?limit=100')['data']
        seen = Counter((r['client'], r['question']['name'].rstrip('.'), r['question']['type'])
                       for r in data)
        assert seen == expected, (seen-expected, expected-seen)
        counts = {ip: n for row in get('stats')['top_clients'] for ip, n in row.items()}
        assert counts == Counter(ip for ip, _, _ in expected.elements()), counts
        assert sum(r['reason'] == 'FilteredBlackList' for r in data) == 2

    with ExitStack() as stack:
        core = stack.enter_context(process('/usr/bin/xray', 'run', '-c', f'/tmp/{app}/core.json'))
        args = ['/usr/sbin/dnsmasq', '--no-daemon', '--user=root', '--group=root',
                '--listen-address=127.0.0.1,192.0.2.1,2001:db8::1,192.0.2.254,2001:db8::254', '--bind-interfaces',
                '--no-hosts', '--cache-size=0', '--pid-file=', '--address=/host.lan/192.0.2.88']
        if separate:
            stack.enter_context(process(*args, '--port=53', '--conf-file=/dev/null',
                                        '--no-resolv', '--server=127.0.0.1#15353'))
        front = stack.enter_context(process(*args, f'--port={port}', f'--conf-file=/tmp/{app}/run.conf'))
        await ready(core, front, port)
        fixed = {addr: stack.enter_context(lan_socket(addr, False)) for addr in (A, V6)}
        for client, sock in fixed.items():
            await check(client, 'defined', 'local', record=False, reuse=sock)
        await check(V6, 'proxy', 'remote', tcp=True, record=False)
        await check_exemption()
        with process('/usr/bin/AdGuardHome', '--no-check-update', '-w', f'/tmp/{marker}',
                     '-c', f'/tmp/{marker}/AdGuardHome.yaml') as agh:
            await ready_agh(agh)
            # The entire upstream path must work before the LAN changes.
            events.clear()
            assert await aio.wait_for(ask(A, 'defined.example.org', port=15335), 3) == ANSWERS['local']
            assert [e[0] for e in events] == ['local']
            expected[A, 'defined.example.org', 'A'] += 1
            activate(15)
            for client, sock in fixed.items():
                await check(client, 'proxy', 'remote', reuse=sock)
            await check_exemption()
            for client in (A, B, V6):
                for tcp in (False, True):
                    await check(client, 'defined', 'local', tcp=tcp)
                    await check(client, 'proxy', 'remote', tcp=tcp)
                    await check(client, 'host', 'lan', tcp=tcp)
                    await check(client, 'proxy', 'remote', 'AAAA', tcp)
            for tcp, other in [(False, B), (True, V6)]:
                events.clear()
                name = 'policy.example.org'
                actual = await aio.wait_for(aio.gather(ask(A, name, tcp=tcp),
                                                       ask(other, name, tcp=tcp)), 4)
                assert actual == [ANSWERS['blocked'], ANSWERS['local']], actual
                assert len(events) == 1 and events[0][0] == 'local' and events[0][2] == '-', events
                for client in (A, other):
                    expected[client, name, 'A'] += 1
            for label in ('defined', 'proxy'):
                await check(B, label, 'rewrite' if app == 'passwall' else 'local', 'TXT')
                await check(B, label, 'rewrite' if app == 'passwall' else 'empty', 'HTTPS')
            for client, sock in fixed.items():
                await check(client, 'defined', 'local', reuse=sock)
            verify()
            nft('flush set inet client_dns active')
            for client, sock in fixed.items():
                await check(client, 'proxy', 'remote', record=False, reuse=sock)
            verify()
            activate(2)
            for client, sock in fixed.items():
                await check(client, 'defined', 'local', reuse=sock)
            verify()
            agh.kill()
            agh.wait(timeout=2)
        await aio.sleep(2.25)
        for tcp in (False, True):
            await check(A, 'proxy', 'remote', tcp=tcp, record=False)
            await check(V6, 'defined', 'local', tcp=tcp, record=False)
        for client, sock in fixed.items():
            await check(client, 'proxy', 'remote', record=False, reuse=sock)
        await check_exemption()
        assert core.poll() is None and front.poll() is None
        # The previous zone can retain old DNAT tuples. Use a fresh zone on
        # a port change and never flush other services' conntrack entries.
        (work / 'AdGuardHome.yaml').write_text(yaml.replace('port: 15335', 'port: 15336'))
        entry(3840, 15336, replace=True)
        # Restart after an unclean shutdown. Do not activate before a real answer.
        with process('/usr/bin/AdGuardHome', '--no-check-update', '-w', f'/tmp/{marker}',
                     '-c', f'/tmp/{marker}/AdGuardHome.yaml') as recovered:
            await ready_agh(recovered)
            assert await aio.wait_for(ask(B, 'proxy.example.org', port=15336), 3) == ANSWERS['remote']
            prev = get('stats')['num_dns_queries']
            activate(15)
            await check_exemption()
            for client, sock in fixed.items():
                await check(client, 'defined', 'local', record=False, reuse=sock)
            assert get('stats')['num_dns_queries'] == prev + 2
            nft('flush set inet client_dns active')
            for client, sock in fixed.items():
                await check(client, 'defined', 'local', record=False, reuse=sock)
            assert get('stats')['num_dns_queries'] == prev + 2
            await benchmark(fixed[A])
        # Model an explicit PW stop only after withdrawing our gate. Keep
        # the native system resolver or restore its default upstream.
        nft('flush chain inet native split')
        for daemon in (front, core):
            daemon.terminate()
            daemon.wait(timeout=4)
        if not separate:
            system = stack.enter_context(process(*args, '--port=53', '--conf-file=/dev/null',
                                                 '--no-resolv', '--server=127.0.0.1#15353'))
            for _ in range(140):
                assert system.poll() is None
                if '0100007F:0035' in Path('root/proc/net/udp').read_text():
                    break
                await aio.sleep(.025)
            else:
                raise TimeoutError('system dnsmasq')
        for tcp in (False, True):
            await check(B, 'ordinary', 'local', tcp=tcp, record=False)
        (work / 'upstreams').write_text('127.0.0.1:53\n')
        with process('/usr/bin/AdGuardHome', '--no-check-update', '-w', f'/tmp/{marker}',
                     '-c', f'/tmp/{marker}/AdGuardHome.yaml') as standalone:
            await ready_agh(standalone)
            assert await aio.wait_for(ask(B, 'ordinary.example.org', port=15336), 3) == ANSWERS['local']
            prev = get('stats')['num_dns_queries']
            activate(15)
            for client, sock in fixed.items():
                await check(client, 'ordinary', 'local', record=False, reuse=sock)
                await check(client, 'ordinary', 'local', tcp=True, record=False)
            assert get('stats')['num_dns_queries'] == prev + 4
            nft('flush set inet client_dns active')
            await check(B, 'ordinary', 'local', record=False)
            assert get('stats')['num_dns_queries'] == prev + 4
        print(marker, 'AGH records', sum(expected.values()), 'withdrawal, expiry, recovery, '
              'changed port, ACL bypass, reused UDP4/UDP6, PW off ok', flush=True)
    nft('flush chain inet native split\ndelete table inet client_dns')


async def system_peer(reader, writer):
    try:
        size = int.from_bytes(await reader.readexactly(2), 'big')
        answer = read_dns(await reader.readexactly(size), 'local', writer.get_extra_info('peername')[0])
        writer.write(struct.pack('!H', len(answer)) + answer)
        await writer.drain()
    finally:
        writer.close()


async def main():
    if (not __debug__ or len(sys.argv) != 2 or not (ROOT / '.agh-routing-fixture').exists() or
            set(n for _, n in socket.if_nameindex()) != {'lo', 'lan0'} or
            os.readlink('root/proc/1/ns/net') != os.readlink('root/proc/self/ns/net') or
            os.readlink('root/proc/self/ns/net') == os.readlink(f'root/proc/{int(sys.argv[1])}/ns/net')):
        raise SystemExit('requires the private LAN harness')
    nft('add table inet native\n'
        'add chain inet native split { type nat hook prerouting priority -101; policy accept; }')
    loop = aio.get_running_loop()
    with ExitStack() as endpoints:
        for tag, addr in [('local', LOCAL), ('remote', REMOTE)]:
            transport, _ = await loop.create_datagram_endpoint(lambda t=tag: Backend(t), local_addr=addr)
            endpoints.callback(transport.close)
        rewrite = next(o['settings'] for o in json.loads((ROOT / 'passwall/core.json').read_text())
                       ['outbounds'] if o['tag'] == 'dns-out')
        target = rewrite['rewriteAddress']
        sp.run([*SERVICES, '/bin/busybox', 'ip', 'addr', 'add', target + '/32', 'dev', 'lo'], check=True)
        async with (await aio.start_server(tcp_peer, target, 53),
                    await aio.start_server(system_peer, *LOCAL)):
            for app in ('passwall', 'passwall2'):
                for separate in (False, True):
                    await test(app, separate)


if __name__ == '__main__':
    aio.run(main())

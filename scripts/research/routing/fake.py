# SPDX-License-Identifier: Apache-2.0
"""Offline FakeDNS. Require the original domain at the second Xray, not just a DNS answer."""
import asyncio as aio
from collections import Counter
from contextlib import ExitStack
from ipaddress import ip_address, ip_network
import json
import os
from pathlib import Path
import socket
import struct

from lan import (A, B, V6, ADDRESSES, Backend, activate, ask, entry, get, lan_socket,
                 nft, process, ready, ready_agh, system_peer)
from probe import LOCAL, REMOTE, ROOT, TYPES, events, query

SINK = '127.0.0.42', 18443
ACCESS = ROOT / 'relay.log'
POOLS = {'A': ip_network('198.18.0.0/16'), 'AAAA': ip_network('2001:2::/48')}
WARM, COLD = 'warm.proxy.example.org', 'cold.proxy.example.org'


async def echo(reader, writer):
    try:
        writer.write(b'origin:' + await reader.readexactly(16))
        await writer.drain()
    finally:
        writer.close()


async def connect(client, address, name):
    # Opaque data has no Host or SNI to help the transparent inbound.
    offset = ACCESS.stat().st_size if ACCESS.exists() else 0
    assert any(ip_address(address) in pool for pool in POOLS.values())
    token = b'\x12\x01\xf0\x06' + os.urandom(12)
    expected = b'origin:' + token
    loop = aio.get_running_loop()
    with lan_socket(client, True) as sock:
        await loop.sock_connect(sock, (address, SINK[1]))
        await loop.sock_sendall(sock, token)
        data = b''
        while len(data) < len(expected):
            part = await loop.sock_recv(sock, len(expected))
            if not part:
                raise ConnectionError('origin unavailable')
            data += part
    assert data == expected, data
    for _ in range(50):
        if ACCESS.exists() and f'accepted tcp:{name}:{SINK[1]}' in ACCESS.read_text()[offset:]:
            return
        await aio.sleep(.02)
    raise AssertionError(('missing SOCKS destination', name, address))


async def resolve(client, name, typ='A'):
    # Read both address families and the TTL on the LAN side of the redirect.
    packet = query(name, TYPES[typ], None)
    loop = aio.get_running_loop()
    with lan_socket(client, False) as sock:
        await loop.sock_connect(sock, (ADDRESSES[int(':' in client)], 53))
        await loop.sock_sendall(sock, packet)
        reply = await aio.wait_for(loop.sock_recv(sock, 4096), 3)
    ident, flags, qd, an, _, _ = struct.unpack_from('!6H', reply)
    assert (ident, flags & 15, qd, an) == (0x1234, 0, 1, 1)
    pos = 12 + len(name) + 6
    assert reply[12:pos] == packet[12:pos] and reply[pos:pos+2] == b'\xc0\x0c'
    code, cls, ttl, size = struct.unpack_from('!HHIH', reply, pos+2)
    address = ip_address(reply[pos+12:pos+12+size])
    assert (code, cls) == (TYPES[typ], 1) and address in POOLS[typ] and not events
    return str(address), ttl


async def test(app, port, extend):
    marker = f'{app}-{port}-{"extended" if extend else "uncached"}'
    config = json.loads((ROOT / app / 'core.json').read_text())
    assert {p['ipPool'] for p in config['fakedns']} == set(map(str, POOLS.values()))
    assert any(s.get('address') == 'fakedns' and 'domain:proxy.example.org' in s.get('domains', [])
               for s in config['dns']['servers'])
    work = ROOT / marker
    work.mkdir()
    (work / 'upstreams').write_text(f'127.0.0.1:{port}\n')
    yaml = Path('lan.yaml').read_text().replace('FRONT_DIR', marker)
    if extend:
        yaml = yaml.replace('cache_enabled: false',
                            'cache_enabled: true\n  cache_size: 4194304\n  cache_ttl_min: 60')
    (work / 'AdGuardHome.yaml').write_text(yaml)
    if port != 53:
        nft('add rule inet native split iifname "lan0" meta l4proto { tcp, udp } '
            'th dport 53 redirect to :11400')
    entry(3839, 15335)
    with ExitStack() as stack:
        def launch():
            return stack.enter_context(process('/usr/bin/xray', 'run', '-c', f'/tmp/{app}/core.json'))

        core = launch()
        args = ['/usr/sbin/dnsmasq', '--no-daemon', '--user=root', '--group=root',
                '--listen-address=127.0.0.1,192.0.2.1,2001:db8::1,192.0.2.254,2001:db8::254',
                '--bind-interfaces', '--no-hosts', '--cache-size=0', '--pid-file=']
        if port != 53:
            stack.enter_context(process(*args, '--port=53', '--conf-file=/dev/null',
                                        '--no-resolv', '--server=127.0.0.1#15353'))
        front = stack.enter_context(process(*args, f'--port={port}', f'--conf-file=/tmp/{app}/run.conf'))
        await ready(core, front, port)
        agh = stack.enter_context(process('/usr/bin/AdGuardHome', '--no-check-update', '-w',
                                          f'/tmp/{marker}', '-c', f'/tmp/{marker}/AdGuardHome.yaml'))
        await ready_agh(agh)
        events.clear()
        assert await aio.wait_for(ask(A, 'defined.example.org'), 3) == '192.0.2.1'
        assert len(events) == 1 and events[0][0] == 'local'
        events.clear()
        assigned = {}
        if not extend:
            for phase in ('native', 'agh', 'withdraw'):
                if phase == 'agh':
                    activate(30)
                elif phase == 'withdraw':
                    nft('flush set inet client_dns active')
                for name in ([WARM] if phase == 'native' else [WARM, COLD]):
                    for typ, client in [('A', A), ('AAAA', V6)]:
                        address, ttl = await resolve(client, name, typ)
                        assert ttl == 1 and assigned.setdefault((name, typ), address) == address
                        await aio.wait_for(connect(client, address, name), 4)
                if phase == 'agh':
                    assert await aio.wait_for(ask(B, COLD, tcp=True), 3) == assigned[COLD, 'A']
            assert len(set(assigned.values())) == 4
            rows = get('querylog?limit=100')['data']
            expected = [(A, name, 'A') for name in (WARM, COLD)] + [(B, COLD, 'A')]
            expected += [(V6, name, 'AAAA') for name in (WARM, COLD)]
            seen = []
            for row in rows:
                name, typ = row['question']['name'], row['question']['type']
                seen.append((row['client'], name, typ))
                assert not row['cached'] and row['answer'][0]['value'] == assigned[name, typ]
            assert Counter(seen) == Counter(expected)
            counts = {ip: n for item in get('stats')['top_clients'] for ip, n in item.items()}
            assert counts == {A: 2, B: 1, V6: 2}
            print(marker, 'TTL=1', assigned, '5 AGH records, 10 verified SOCKS echoes', flush=True)

        # Restart the shunt Xray alone. AGH, dnsmasq and the SOCKS endpoint stay up.
        activate(30)
        old, ttl = await resolve(A, COLD)
        assert ttl == (60 if extend else 1)
        await aio.wait_for(connect(A, old, COLD), 4)
        core.terminate()
        core.wait(timeout=3)
        core = launch()
        await ready(core, front, port)
        await aio.sleep(1.1)
        new, ttl = await resolve(A, COLD)
        row = get('querylog?limit=100')['data'][0]
        assert row['cached'] == extend and row['client'] == A and row['question']['name'] == COLD
        if extend:
            assert new == old and ttl > 1
            try:
                await aio.wait_for(connect(A, new, COLD), 3)
            except (ConnectionError, TimeoutError):
                print(marker, 'cache hit after restart, stale', old, 'TTL', ttl, flush=True)
            else:
                raise AssertionError('stale address reached the origin')
            nft('flush set inet client_dns active')
            new, ttl = await resolve(A, COLD)
        assert ttl == 1
        await aio.wait_for(connect(A, new, COLD), 4)
        assert not events and core.poll() is None and agh.poll() is None
        print(marker, 'fresh after restart', old, '->', new, 'SOCKS echo ok', flush=True)
    nft('flush chain inet native split\ndelete table inet client_dns')


async def main():
    if (not __debug__ or not (ROOT / '.agh-routing-fixture').exists() or
            set(n for _, n in socket.if_nameindex()) != {'lo', 'lan0'}):
        raise SystemExit('requires the private LAN harness')
    nft('''table inet native {
 chain split { type nat hook prerouting priority -101; policy accept; }
 chain fakeproxy { type nat hook prerouting priority -100; policy accept;
  iifname "lan0" ip daddr 198.18.0.0/16 tcp dport 18443 redirect to :12345
  iifname "lan0" ip6 daddr 2001:2::/48 tcp dport 18443 redirect to :12345
 }
}''')
    # Only the receiving SOCKS fixture knows the address of the origin.
    path = ROOT / 'socks.json'
    relay = json.loads(path.read_text())
    relay['log']['access'] = '/tmp/relay.log'
    relay['dns'] = {'hosts': {'domain:proxy.example.org': SINK[0]},
                    'servers': [{'address': LOCAL[0], 'port': LOCAL[1]}]}
    relay['outbounds'][0]['settings'] = {'domainStrategy': 'UseIPv4'}
    path.write_text(json.dumps(relay))
    with ExitStack() as stack:
        for tag, addr in [('local', LOCAL), ('remote', REMOTE)]:
            transport, _ = await aio.get_running_loop().create_datagram_endpoint(
                lambda t=tag: Backend(t), local_addr=addr)
            stack.callback(transport.close)
        stack.enter_context(process('/usr/bin/xray', 'run', '-c', '/tmp/socks.json'))
        async with (await aio.start_server(system_peer, *LOCAL), await aio.start_server(echo, *SINK)):
            for app in ('passwall', 'passwall2'):
                for port in (53, 11400):
                    for extend in (False, True):
                        await test(app, port, extend)


if __name__ == '__main__':
    aio.run(main())

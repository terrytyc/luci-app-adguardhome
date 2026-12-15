# SPDX-License-Identifier: Apache-2.0
"""Check the kernel address sets, even when cached replies look correct."""
import asyncio as aio
from contextlib import ExitStack
import http.client
import ipaddress
import json
import os
from pathlib import Path
import signal
import socket
import subprocess as sp
import sys

import lan
from probe import LOCAL, REMOTE, ROOT, events, query, read_dns


PW = {'list': 'psw_white', 'china': 'psw_chn', 'node': 'psw_vps', 'defined': 'psw_shunt',
      'proxy': 'psw_shunt', 'other': 'psw_black', 'ordinary': None}


def address(label, v6):
    # Leave gaps so adjacent entries aren't displayed as a merged interval.
    n = 100 + 2 * list(PW).index(label)
    return ipaddress.ip_address(f'2001:db8:1::{n}' if v6 else f'198.51.100.{n}')


class Backend(lan.Backend):
    def respond(self, packet, peer):
        answer = read_dns(packet, self.tag, peer[0])
        _, _, _, name, typ = events[-1]
        ip = address(name.lower().split('.')[-3], typ == 28)
        return answer[:-len(ip.packed)] + ip.packed

    def datagram_received(self, packet, peer):
        self.transport.sendto(self.respond(packet, peer), peer)

    async def tcp(self, reader, writer):
        try:
            while True:
                size = int.from_bytes(await reader.readexactly(2), 'big')
                data = self.respond(await reader.readexactly(size), writer.get_extra_info('peername'))
                writer.write(len(data).to_bytes(2, 'big') + data)
                await writer.drain()
        except aio.IncompleteReadError:
            pass
        finally:
            writer.close()


def snapshot(app):
    raw = sp.check_output([*lan.SERVICES, '/usr/sbin/nft', '-j', 'list', 'table', 'inet', app])
    entries = set()
    for obj in json.loads(raw)['nftables']:
        if 'set' in obj:
            for item in obj['set'].get('elem', []):
                ip = item if isinstance(item, str) else item['elem']['val']
                entries.add((obj['set']['name'], ip))
    return entries


async def ask_aaaa(client, name):
    """The LAN helper checks A answers. Also verify the actual AAAA payload."""
    sock = lan.lan_socket(client, True)
    try:
        await aio.get_running_loop().sock_connect(sock, (lan.ADDRESSES[int(':' in client)], 53))
        reader, writer = await aio.open_connection(sock=sock)
        try:
            data = query(name, 28, None)
            writer.write(len(data).to_bytes(2, 'big') + data)
            await writer.drain()
            reply = await reader.readexactly(int.from_bytes(await reader.readexactly(2), 'big'))
            pos = 12 + len(name) + 6
            assert reply[:2] == data[:2] and reply[3] & 15 == 0 and reply[6:8] == b'\0\1'
            assert reply[12:pos] == data[12:pos] and reply[pos:pos+4] == b'\xc0\x0c\0\x1c'
            return socket.inet_ntop(socket.AF_INET6, reply[pos+12:pos+28])
        finally:
            writer.close()
    finally:
        sock.close()


async def exercise(app, port, white, cache):
    marker = f'{app}-{port}-{"white" if white else "default"}-{cache}'
    work = ROOT / marker
    work.mkdir()
    yaml = Path('lan.yaml').read_text().replace('FRONT_DIR', marker)
    yaml = yaml.replace('policy.example.org', 'example.org')
    if cache == 'agh':
        yaml = yaml.replace('cache_enabled: false', 'cache_enabled: true')
    (work / 'AdGuardHome.yaml').write_text(yaml)
    (work / 'upstreams').write_text(f'127.0.0.1:{port}\n')
    cfg = json.loads((ROOT / app / ('white.json' if white else 'core.json')).read_text())
    cfg['dns']['disableCache'] = cache != 'xray'
    (work / 'core.json').write_text(json.dumps(cfg))
    if port != 53:
        lan.nft('add rule inet native split iifname "lan0" ip saddr 192.0.2.40-192.0.2.49 '
                'meta l4proto { tcp, udp } th dport 53 redirect to :53\n'
                'add rule inet native split iifname "lan0" meta l4proto { tcp, udp } '
                f'th dport 53 redirect to :{port}')
    lan.entry(3839, 15335)
    groups = PW if app == 'passwall' else {
        k: 'psw2_vps' if k == 'node' else 'psw2_split_white' if white and k != 'proxy' else None
        for k in PW}
    full = {(group + ('6' if v6 else ''), str(address(label, v6)))
            for label, group in groups.items() if group for v6 in (False, True)}

    with ExitStack() as stack:
        def start(*cmd):
            return stack.enter_context(lan.process(*cmd))

        def xray():
            return start('/usr/bin/xray', 'run', '-c', f'/tmp/{marker}/core.json')

        args = ['/usr/sbin/dnsmasq', '--no-daemon', '--user=root', '--group=root',
                '--bind-interfaces', '--no-hosts', '--pid-file=']
        if white:
            start(*args, '--listen-address=127.0.0.1', '--conf-file=/tmp/passwall2/direct.conf')
        args.append('--listen-address=127.0.0.1,192.0.2.1,2001:db8::1,192.0.2.254,2001:db8::254')
        core = xray()
        if port != 53:
            start(*args, '--port=53', '--no-resolv', '--server=127.0.0.1#15353', '--conf-file=/dev/null')
        front = start(*args, f'--port={port}', f'--cache-size={150 if cache == "front" else 0}',
                      f'--conf-file=/tmp/{app}/run.conf')
        await lan.ready(core, front, port)
        agh = start('/usr/bin/AdGuardHome', '--no-check-update', '-w', f'/tmp/{marker}',
                    '-c', f'/tmp/{marker}/AdGuardHome.yaml')
        await lan.ready_agh(agh)

        def clear_sets():
            lan.nft('\n'.join(f'flush set inet {app} {group}' for group in sorted({s for s, _ in full})))
            assert not snapshot(app)

        summary = {}
        for phase in ('native', 'cold', 'repeat', 'deny', 'deny_empty', 'refill', 'recovered'):
            if phase == 'recovered':
                if cache == 'agh':
                    conn = http.client.HTTPConnection('127.0.0.1', 18300, timeout=3)
                    try:
                        conn.request('POST', '/control/cache_clear', body=b'')
                        assert conn.getresponse().status == 200
                    finally:
                        conn.close()
                elif cache == 'front':
                    front.send_signal(signal.SIGHUP)
                    await aio.sleep(.08)
                    assert front.poll() is None
                elif cache == 'xray':
                    core.terminate()
                    core.wait(timeout=3)
                    core = xray()
                    await lan.ready(core, front, port)
            if phase != 'native':
                lan.activate(15)
            if phase in ('native', 'cold', 'deny_empty', 'recovered'):
                clear_sets()
            denied = phase.startswith('deny')
            hits = 0
            for label in PW:
                for v6 in (False, True):
                    events.clear()
                    src = lan.A if denied else lan.V6 if v6 else lan.B
                    name = ('native.' if phase == 'native' else '') + label + '.example.org'
                    result = await aio.wait_for((ask_aaaa if v6 else lan.ask)(src, name), 3)
                    want = ('::' if v6 else '0.0.0.0') if denied else str(address(label, v6))
                    assert result == want, (marker, phase, name, result, want)
                    hot = phase in ('repeat', 'refill') and cache != 'off'
                    direct = label == 'node' or (app == 'passwall' and label in ('list', 'china'))
                    cached = hot and (cache != 'xray' or not direct)
                    route = [] if denied or cached else ['remote' if label == 'proxy' else 'local']
                    assert [e[0] for e in events] == route, (marker, phase, name, route, events)
                    hits += len(events)
            expected = full
            if phase == 'deny_empty' or (phase == 'refill' and cache in ('agh', 'front')):
                expected = set()
            elif phase == 'refill' and white and cache == 'xray':
                expected = {item for item in full if item[0].startswith('psw2_vps')}
            actual = snapshot(app)
            assert actual == expected, (marker, phase, actual - expected, expected - actual)
            summary[phase] = (len(actual), hits)

        clear_sets()
        for tcp in (False, True):
            events.clear()
            name = ('tcp.' if tcp else 'udp.') + 'exempt.proxy.example.org'
            answer = await aio.wait_for(lan.ask(lan.EXEMPT, name, tcp=tcp), 3)
            assert answer == str(address('proxy', False))
            assert [e[0] for e in events] == ['local' if port != 53 else 'remote']
            written = {('psw_shunt', answer)} if app == 'passwall' and port == 53 else set()
            assert snapshot(app) == written
        data = lan.get('querylog?limit=100')['data']
        assert len(data) == lan.get('stats')['num_dns_queries'] == 84
        totals = {ip: n for row in lan.get('stats')['top_clients'] for ip, n in row.items()}
        assert totals == {lan.A: 28, lan.B: 28, lan.V6: 28}, totals
        assert sum(r['reason'] == 'FilteredBlackList' for r in data) == 28
        assert sum(r['cached'] for r in data) == (28 if cache == 'agh' else 0)
        print(marker, summary, '100 ok', flush=True)
        lan.nft('flush set inet client_dns active')
    lan.nft('flush chain inet native split\ndelete table inet client_dns')


async def main():
    if (not __debug__ or not (ROOT / '.agh-routing-fixture').exists() or
            {n for _, n in socket.if_nameindex()} != {'lo', 'lan0'} or
            os.readlink('root/proc/1/ns/net') != os.readlink('root/proc/self/ns/net') or
            os.readlink('root/proc/self/ns/net') == os.readlink(f'root/proc/{int(sys.argv[1])}/ns/net')):
        raise SystemExit('requires assertions and private LAN namespaces')
    version = sp.check_output([*lan.SERVICES, '/usr/sbin/dnsmasq', '--version'], text=True)
    if 'nftset' not in version.split():
        raise SystemExit('the test resolver requires nftset support')
    sp.run([*lan.SERVICES, '/bin/sh', '/tmp/generate.sh', 'sets'], check=True)
    sp.run([*lan.SERVICES, '/bin/sh', '/tmp/sets.sh'], check=True)
    lan.nft('add table inet native\nadd chain inet native split { type nat hook prerouting priority -101; policy accept; }')
    loop = aio.get_running_loop()
    with ExitStack() as stack:
        for tag, addr in [('local', LOCAL), ('remote', REMOTE)]:
            backend = Backend(tag)
            udp, _ = await loop.create_datagram_endpoint(lambda b=backend: b, local_addr=addr)
            stack.callback(udp.close)
            stream = await aio.start_server(backend.tcp, *addr)
            stack.callback(stream.close)
        for app, white in [('passwall', False), ('passwall2', False), ('passwall2', True)]:
            for port in (53, 11400):
                for cache in ('off', 'agh', 'front', 'xray'):
                    await exercise(app, port, white, cache)


if __name__ == '__main__':
    aio.run(main())

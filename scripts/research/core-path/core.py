# SPDX-License-Identifier: Apache-2.0
"""Compare source matching and in-flight DNS state using generated Xray policies."""
from collections import Counter
from contextlib import ExitStack, contextmanager
import json
from pathlib import Path
from select import select
import socket
import subprocess
import time

from probe import CLIENTS, FRONT, TUN, LOCAL, REMOTE, ROOT, query, read_dns, events

BACKENDS = [('127.0.0.1', 15361), ('127.0.0.1', 15362)]
SPLIT = [TUN, (TUN[0], TUN[1] + 1)]
MARK = {'local': 1, 'remote': 2, 'A': 11, 'B': 12}
APPS = ('passwall', 'passwall2')


def configure(app, placement, cache, idx):
    cfg = json.loads((ROOT / app / 'core.json').read_text())
    assert len(cfg['inbounds']) == 1 and cfg['inbounds'][0]['tag'] == 'dns-in'
    cfg['dns']['disableCache'] = not cache
    cfg['inbounds'][0]['port'] = SPLIT[idx][1]
    local = dict(network='udp', ip=[LOCAL[0] + '/32'], port=str(LOCAL[1]))
    rules = []
    backends = () if placement == 'native' else BACKENDS
    for client, (address, port), tag in zip(CLIENTS, backends, 'AB'):
        cfg['outbounds'].append(dict(tag=tag, protocol='freedom',
                                     settings={'redirect': f'{address}:{port}'}))
        src = dict(sourceIP=[client + '/32'])
        if placement == 'before':
            rules.append(dict(inboundTag=['dns-in'], outboundTag=tag, **src))
        elif placement == 'after':
            rules.append(dict(outboundTag=tag, **local, **src))
    if placement in ('target', 'split'):
        rules.append(dict(outboundTag='AB'[idx], **local))
    cfg['routing']['rules'][:0] = rules
    path = f'case{idx}.json'
    (ROOT / path).write_text(json.dumps(cfg))
    return '/tmp/' + path


@contextmanager
def start(app, placement, cache):
    with ExitStack() as stack:
        log = stack.enter_context(open('run.log', 'w'))

        def launch(*args):
            p = stack.enter_context(subprocess.Popen(['chroot', 'root', *args], stdout=log, stderr=log))
            stack.callback(p.terminate)
            return p

        count = 2 if placement == 'split' else 1
        cores = [launch('/usr/bin/xray', 'run', '-c', configure(app, placement, cache, i))
                 for i in range(count)]
        front = launch('/usr/sbin/dnsmasq', '--no-daemon', '--port=1053', '--user=root',
                       '--group=root', '--listen-address=127.0.0.1', '--bind-interfaces',
                       '--no-hosts', '--cache-size=0', f'--conf-file=/tmp/{app}/run.conf')
        for _ in range(100):
            if any(p.poll() is not None for p in cores + [front]):
                raise RuntimeError(Path('run.log').read_text()[-640:])
            udp = Path('root/proc/net/udp').read_text()
            if all(f'0100007F:{port:04X}' in udp for _, port in SPLIT[:count] + [FRONT]):
                break
            time.sleep(.02)
        else:
            raise TimeoutError('DNS sockets not ready')
        yield cores


def collect(servers, dest, name, family, who):
    # A second client joins only after the first query reaches a backend.
    with ExitStack() as stack:
        peers, replies, pending, sent = {}, {}, [], Counter()
        waiting = iter(who)

        def submit(idx):
            sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            sock.bind((CLIENTS[idx], 0))
            sock.connect(SPLIT[idx] if dest == 'split' else dest)
            sock.send(query(name, family, None))
            peers[sock] = idx

        submit(next(waiting))
        end = time.monotonic() + 2
        until = 0
        while peers or pending:
            now = time.monotonic()
            if now >= end:
                raise TimeoutError((name, family, dest, sent, replies))
            if pending and now >= until:
                for s, payload, peer in pending:
                    s.sendto(payload, peer)
                pending.clear()
            ready = select(list(servers) + list(peers), [], [], max(0, (until if pending else end) - now))[0]
            for s in ready:
                packet, peer = s.recvfrom(8192)
                if s in servers:
                    tag = servers[s]
                    answer = read_dns(packet, tag, peer[0])
                    _, _, ecs, domain, typ = events.pop()
                    assert ecs == '-' and domain == name and typ == family, (domain, name, typ, ecs)
                    sent[tag] += 1
                    pending.append((s, answer[:-1] + bytes([MARK[tag]]), peer))
                    second = next(waiting, None)
                    if second is not None:
                        submit(second)
                        until = time.monotonic() + .04
                else:
                    assert packet[:2] == b'\x12\x34' and (packet[3] & 15) == 0 and packet[6:8] == b'\0\1'
                    replies[peers.pop(s)] = packet[-1]
        return sent, replies


def matrix(app, profile, servers):
    checks = 0
    for placement in ('native', 'before', 'after', 'target'):
        with start(app, placement, False):
            for dest in (TUN, FRONT):
                for label in ('defined', 'ordinary', 'proxy'):
                    direct = label == 'defined' or (label == 'ordinary' and profile == 'direct')
                    for family in (1, 28):
                        for idx in range(2):
                            tag = 'local' if direct else 'remote'
                            if placement == 'before' and dest == TUN:
                                tag = 'AB'[idx]
                            if placement == 'target' and direct:
                                tag = 'A'
                            seen, got = collect(servers, dest, label + '.example.org', family, [idx])
                            assert (seen, got) == ({tag: 1}, {idx: MARK[tag]}), (placement, seen, got)
                            checks += 1
    print(app, profile, 'serial', checks, 'ok', flush=True)


def concurrent(app, servers):
    for placement in ('native', 'split'):
        for cache in (False, True):
            with start(app, placement, cache) as cores:
                for dest in (('split',) if placement == 'split' else (TUN, FRONT)):
                    requests = Counter()
                    for family in (1, 28):
                        tag = 'A' if placement == 'split' else 'local'
                        second = 'B' if placement == 'split' else 'local'
                        group = 'split' if dest == 'split' else str(dest[1])
                        warm = f'warm-{group}.defined.example.org'
                        assert collect(servers, dest, warm, family, [0]) == ({tag: 1}, {0: MARK[tag]})
                        seen, got = collect(servers, dest, warm, family, [1])
                        hit = cache and placement != 'split'
                        assert seen == ({} if hit else {second: 1}) and got == {1: MARK[second]}
                        if placement == 'split':
                            for idx, backend in enumerate('AB'):
                                repeat = collect(servers, dest, warm, family, [idx])
                                assert repeat == ({} if cache else {backend: 1}, {idx: MARK[backend]})
                        for i in range(5):
                            name = f'pair-{i}-{group}.defined.example.org'
                            seen, got = collect(servers, dest, name, family, [i % 2, 1 - i % 2])
                            assert got == {0: MARK[tag], 1: MARK[second]}, (seen, got)
                            if placement == 'split':
                                assert seen == {'A': 1, 'B': 1}, seen
                            else:
                                assert seen == {'local': 1}, seen
                            requests.update(seen)
                    if placement == 'split':
                        assert collect(servers, dest, 'proxy.example.org', 1, [0, 1]) == (
                            {'remote': 2}, {0: MARK['remote'], 1: MARK['remote']})
                    # Snapshot after the warm-up. Shared file-backed pages can inflate RSS.
                    pss = []
                    for p in cores:
                        stats = Path(f'root/proc/{p.pid}/smaps_rollup').read_text().splitlines()
                        pss.append(int(next(s for s in stats if s.startswith('Pss:')).split()[1]))
                    print(app, dest, 'cache', cache, '10 pairs', dict(requests), 'PSS KiB', pss, flush=True)


def main():
    if not __debug__ or socket.if_nameindex() != [(1, 'lo')] or not (ROOT / '.agh-routing-fixture').exists():
        raise SystemExit('requires the private routing fixture and assertions')
    for client in CLIENTS:
        subprocess.run(['chroot', 'root', '/bin/busybox', 'ip', 'addr', 'add',
                        client + '/32', 'dev', 'lo'], check=True)
    with ExitStack() as stack:
        servers = {}
        for addr, label in zip([LOCAL, REMOTE] + BACKENDS, MARK):
            s = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
            s.bind(addr)
            servers[s] = label
        for profile in ('remote', 'direct'):
            subprocess.run(['chroot', 'root', '/bin/sh', '/tmp/generate.sh', profile], check=True)
            for app in APPS:
                matrix(app, profile, servers)
                if profile == 'direct':
                    concurrent(app, servers)
    import bridge
    bridge.run()


if __name__ == '__main__':
    main()

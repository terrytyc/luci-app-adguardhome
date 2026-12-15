#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the generated DNS rules in a private loopback namespace."""
import asyncio as aio
import json
import socket
import struct
import subprocess as sp
from pathlib import Path

ROOT = Path('root/tmp')
CLIENTS = ('192.0.2.11', '192.0.2.12')
LOCAL, REMOTE = ('127.0.0.1', 15353), ('127.0.0.2', 15453)
FRONT, TUN = ('127.0.0.1', 1053), ('127.0.0.1', 1153)
NAMES = ('list', 'defined', 'ordinary', 'proxy', 'node', 'china', 'other')
TYPES = {'A': 1, 'AAAA': 28, 'TXT': 16, 'HTTPS': 65}
events = []


def query(name, typ, ecs):
    qname = b''.join(bytes([len(s)]) + s.encode() for s in name.split('.')) + b'\0'
    opt = struct.pack('!HHHBB4s', 8, 8, 1, 32, 0, socket.inet_aton(ecs)) if ecs else b''
    return (struct.pack('!6H', 0x1234, 0x100, 1, 0, 0, 1) + qname + struct.pack('!HH', typ, 1)
            + struct.pack('!BHHIH', 0, 41, 1232, 0, len(opt)) + opt)


def read_dns(packet, hop, src):
    offset = 12
    labels = []
    while packet[offset]:
        length = packet[offset]
        labels.append(packet[offset + 1:offset + 1 + length].decode())
        offset += length + 1
    typ = int.from_bytes(packet[offset + 1:offset + 3], 'big')
    end = offset + 5
    ecs = '-'
    if packet[10:12] == b'\x00\x01' and packet[end:end+3] == b'\x00\x00)':
        p = end + 11
        while p + 4 <= len(packet):
            code, size = struct.unpack_from('!HH', packet, p)
            if code == 8:
                family, prefix = struct.unpack_from('!HB', packet, p+4)
                net = socket.AF_INET if family == 1 else socket.AF_INET6
                value = packet[p+8:p+4+size].ljust(4 if family == 1 else 16, b'\0')
                ecs = socket.inet_ntop(net, value) + '/' + str(prefix)
            p += 4 + size
    events.append([hop, src, ecs, '.'.join(labels), typ])
    data = {1: socket.inet_aton('192.0.2.1'), 28: socket.inet_pton(socket.AF_INET6, '2001:db8::1'),
            16: b'\x04test'}.get(typ)
    rr = (struct.pack('!HHHIH', 0xc00c, typ, 1, 10, len(data)) + data) if data else b''
    return packet[:2] + struct.pack('!5H', 0x8180, 1, bool(rr), 0, 0) + packet[12:end] + rr


class Resolver(aio.DatagramProtocol):
    def __init__(self, label):
        self.label = label

    def connection_made(self, transport):
        self.transport = transport

    def datagram_received(self, data, peer):
        self.transport.sendto(read_dns(data, self.label, peer[0]), peer)


async def tcp_peer(reader, writer):
    try:
        while True:
            length = int.from_bytes(await reader.readexactly(2), 'big')
            pkt = await reader.readexactly(length)
            answer = read_dns(pkt, 'rewrite', writer.get_extra_info('peername')[0])
            writer.write(struct.pack('!H', len(answer)) + answer)
            await writer.drain()
    except aio.IncompleteReadError:
        pass
    finally:
        writer.close()


def peek(sock):
    data, meta = sock.recvfrom(8192)
    if meta[2] != socket.PACKET_OUTGOING or data[12:14] != b'\x08\0' or data[23] != 17:
        return
    udp = 14 + (data[14] & 15) * 4
    if struct.unpack_from('!H', data, udp + 2)[0] == TUN[1]:
        read_dns(data[udp+8:], 'tun', socket.inet_ntoa(data[26:30]))


def check(profile, app, mode, client, label, typ, name, reply):
    expected = []
    ecs = {'plain': '-', 'incoming': '198.51.100.218/32', 'rebuild': client + '/32'}[mode]
    if label == 'node' or (app == 'passwall' and label in ('list', 'china')):
        expected.append(('local', ecs))
    else:
        expected.append(('tun', ecs))
        if typ in ('A', 'AAAA'):
            remote = label == 'proxy' or (profile == 'remote' and label != 'defined')
            fixed = profile == 'fixed' and app == 'passwall'
            expected.append(('remote' if remote else 'local', '198.51.100.0/24' if fixed else '-'))
        elif app == 'passwall':
            expected.append(('rewrite', ecs))
        elif typ == 'TXT':
            expected.append(('local', ecs))
    actual = [(hop, value) for hop, _, value, _, _ in events]
    source_ok = all((peer not in CLIENTS if hop == 'rewrite' else peer == '127.0.0.1')
                    and qname == name and qtype == TYPES[typ]
                    for hop, peer, _, qname, qtype in events)
    status_ok = (reply[:2] == b'\x12\x34' and (reply[3] & 15) == 0 and
                 int.from_bytes(reply[6:8], 'big') == (typ != 'HTTPS'))
    # The packet tap and the userspace resolver can run in either callback order.
    if not source_ok or not status_ok or sorted(actual) != sorted(expected):
        raise ValueError((profile, app, mode, client, name, typ, expected, events, reply[:12].hex()))


async def run(profile, app, mode):
    args = ['chroot', 'root', '/usr/sbin/dnsmasq', '--no-daemon', '--port=1053',
            '--user=root', '--group=root', '--listen-address=127.0.0.1', '--bind-interfaces', '--no-hosts', '--cache-size=0',
            f'--conf-file=/tmp/{app}/run.conf']
    if mode == 'rebuild':
        args += ['--strip-subnet', '--add-subnet=32,128']
    with sp.Popen(['chroot', 'root', '/usr/bin/xray', 'run', '-c', f'/tmp/{app}/core.json'],
                  stdout=sp.DEVNULL) as core, sp.Popen(args, stderr=sp.DEVNULL) as front:
        try:
            for _ in range(100):
                if front.poll() is not None or core.poll() is not None:
                    raise RuntimeError(('startup failed', core.poll(), front.poll()))
                sockets = Path('root/proc/net/udp').read_text()
                if all('0100007F:%04X' % port in sockets for _, port in (FRONT, TUN)):
                    break
                await aio.sleep(.02)
            else:
                raise TimeoutError('DNS sockets did not start')
            for client in CLIENTS:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                    s.setblocking(False)
                    s.bind((client, 0))
                    s.connect(FRONT)
                    for typ, tid in TYPES.items():
                        for label in NAMES:
                            name = label + '.example.org'
                            events.clear()
                            forged = '198.51.100.218' if mode != 'plain' else None
                            s.send(query(name, tid, forged))
                            reply = await aio.wait_for(aio.get_running_loop().sock_recv(s, 4096), 2)
                            await aio.sleep(.004)
                            check(profile, app, mode, client, label, typ, name, reply)
            print(profile, app, mode, len(CLIENTS) * len(NAMES) * len(TYPES), 'ok', flush=True)
        finally:
            front.terminate()
            core.terminate()


async def main():
    if not (ROOT / '.agh-routing-fixture').exists() or socket.if_nameindex() != [(1, 'lo')]:
        raise SystemExit('Requires a private loopback-only network namespace')
    for client in CLIENTS:
        sp.run(['chroot', 'root', '/bin/busybox', 'ip', 'addr', 'add', client + '/32', 'dev', 'lo'], check=True)
    loop = aio.get_running_loop()
    for label, addr in [('local', LOCAL), ('remote', REMOTE)]:
        await loop.create_datagram_endpoint(lambda label=label: Resolver(label), local_addr=addr)
    sp.run(['chroot', 'root', '/bin/sh', '/tmp/generate.sh', 'direct'], check=True)
    # The stock generator supplies this TCP destination. Bind it to private lo.
    rewrite = next(o for o in json.loads((ROOT / 'passwall/core.json').read_text())['outbounds']
                   if o['tag'] == 'dns-out')['settings']
    if rewrite['rewriteNetwork'] != 'tcp' or rewrite['rewritePort'] != 53:
        raise ValueError('unexpected PassWall non-address query transport')
    target = rewrite['rewriteAddress']
    sp.run(['chroot', 'root', '/bin/busybox', 'ip', 'addr', 'add', target + '/32', 'dev', 'lo'], check=True)
    server = await aio.start_server(tcp_peer, target, rewrite['rewritePort'])
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3)) as tap:
        tap.bind(('lo', 0))
        tap.setblocking(False)
        loop.add_reader(tap, peek, tap)
        try:
            for profile in ('direct', 'remote', 'fixed'):
                if profile != 'direct':
                    sp.run(['chroot', 'root', '/bin/sh', '/tmp/generate.sh', profile], check=True)
                for app in ('passwall', 'passwall2'):
                    for mode in ('plain', 'rebuild', 'incoming'):
                        await run(profile, app, mode)
        finally:
            loop.remove_reader(tap)
            server.close()


if __name__ == '__main__':
    aio.run(main())

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Only loopback exists here. Exercise the packaged helper, real nft rewrites
# and OpenWrt's dnsmasq without touching the host resolver or its locks.
set -Eeuo pipefail
[[ $# == 1 && -f $1/rootfs.tar.gz ]] || { echo "usage: $0 TEST_RUNTIME" >&2; exit 1; }
root=$(mktemp -d /var/tmp/agh-retry.XXXXXX)
trap 'rmdir "$root"' EXIT
export root
unshare -mn --fork --kill-child bash -eu -s -- "$1" <<'NS'
mount --make-rprivate /
mount -t tmpfs -o size=128m tmpfs "$root"
tar -xzf "$1/rootfs.tar.gz" -C "$root"
sed -e 's|^/usr/sbin/dnsmasq |chroot "$root" /usr/sbin/dnsmasq |' \
    -e 's|ucode -e |chroot "$root" /usr/bin/ucode -e |g' \
    luci-app-adguardhome/root/usr/share/luci-app-adguardhome/dns-retry.sh >"$root/retry.sh"
mount --bind /dev "$root/dev"
mount --bind /proc "$root/proc"
mount --bind "$root/tmp" /tmp
mount -t tmpfs tmpfs /var/lock
busybox ifconfig lo up
rm -f "$root/etc/resolv.conf"
echo 'nameserver 127.0.0.1' >"$root/etc/resolv.conf"
echo '192.0.2.99 demo405.test' >>"$root/etc/hosts"

python3 - <<'PY'
import os, select, socket, subprocess, time
from pathlib import Path

host, port = '127.0.0.1', 53335
cmd = ['setsid', 'busybox', 'ash', os.environ['root'] + '/retry.sh', str(port)]
query = bytes.fromhex('005801000001000000000000') + b'\x07demo405\x04test\0\0\1\0\1'

def udp(number=0):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((host, number))
    sock.settimeout(4)
    return sock

def tables():
    return subprocess.check_output(['nft', 'list', 'tables'], text=True)

def udp_ports():
    return sorted(row.split()[1] for row in Path('/proc/net/udp').read_text().splitlines()[1:])

def reject_overlap():
    other = subprocess.run(cmd, stdout=subprocess.PIPE, timeout=3)
    assert other.returncode == 1 and not other.stdout, 'overlapping helper accepted'

def untouched(target):
    with udp() as client:
        client.sendto(query, target.getsockname())
        assert target.recvfrom(512) == (query, client.getsockname()), 'unexpected redirect'

def finish(path):
    with os.fdopen(os.open(path / 'done', os.O_WRONLY | os.O_NONBLOCK), 'w') as done:
        done.write('done\n')

def answer(core, request, peer, client):
    reply = request[:2] + bytes.fromhex('81800001000100000000') + request[12:len(query)]
    core.sendto(reply + bytes.fromhex('c00c000100010000003c0004c0000209'), peer)
    assert select.select([client], [], [], 1)[0], 'in-flight DNS answer lost'
    response = client.recv(512)
    assert response[:2] == query[:2] and response[-4:] == socket.inet_aton('192.0.2.9')

fallback = udp(53)
baseline = udp_ports()
for mode in ('inflight', 'expired', 'done', 'timeout', 'kill'):
    job = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    assert select.select([job.stdout], [], [], 4)[0], 'helper startup stalled'
    path = Path(job.stdout.readline().decode().strip())
    assert (path / 'done').is_fifo() and 'agh_dns_retry_' in tables(), 'not armed'
    if mode == 'done':
        reject_overlap()
        with udp(port + 1) as other:
            untouched(other)
        with udp() as client:
            client.connect((host, port))
            client.send(query)  # No retransmission by the client.
            time.sleep(.6)
            assert not select.select([client, fallback], [], [], 0)[0], 'early reply or bypass'
            with udp(port) as core:
                request, peer = core.recvfrom(512)
                assert peer != client.getsockname() and request[12:len(query)].lower() == query[12:]
                answer(core, request, peer, client)
        finish(path)
    elif mode in ('inflight', 'expired'):
        # The listener is ready before the first upstream answer. Only the
        # old query should still need the helper after the coordinator exits.
        with udp(port) as core, udp() as pending, udp() as fresh:
            if mode == 'expired':
                time.sleep(2)
            pending.connect((host, port))
            pending.send(query)
            request, peer = core.recvfrom(512)
            assert peer != pending.getsockname() and request[12:len(query)].lower() == query[12:]
            if mode == 'expired':
                time.sleep(.65)  # the request mapping has already expired
            finish(path)
            time.sleep(.25)
            fresh.sendto(query, (host, port))
            # dnsmasq may have retransmitted the pending request meanwhile.
            while True:
                packet, source = core.recvfrom(512)
                if source != peer:
                    break
            assert (packet, source) == (query, fresh.getsockname()), 'new query still redirected'
            answer(core, request, peer, pending)
        if mode == 'inflight':
            # An immediate second restart may wait for the first drain, but
            # must neither skip protection nor activate two sets of rules.
            second = subprocess.Popen(cmd, stdout=subprocess.PIPE)
            assert job.wait(timeout=3) == 0 and not path.exists()
            assert select.select([second.stdout], [], [], 3)[0]
            job = second
            path = Path(job.stdout.readline().decode().strip())
            assert (path / 'done').is_fifo() and tables().count('agh_dns_retry_') == 1
            finish(path)
    elif mode == 'kill':
        job.kill()
        assert job.wait(timeout=2) == -9
        reject_overlap()  # The deadline process must still own the lock.
        time.sleep(3)
        with udp(port) as core:
            untouched(core)  # Kernel expiry precedes watchdog cleanup.
        deadline = time.monotonic() + 8
        while (path.exists() or udp_ports() != baseline) and time.monotonic() < deadline:
            time.sleep(.1)
    if mode != 'kill':
        assert job.wait(timeout=10 if mode == 'timeout' else 3) == 0
    assert not path.exists() and 'agh_dns_retry_' not in tables(), 'stale retry state'
    assert udp_ports() == baseline, 'orphan UDP socket'
    subprocess.run(['flock', '-n', '/var/lock/AdGuardHome-dns-retry.lock', 'true'], check=True)
    with udp(port) as core:
        untouched(core)
    assert not select.select([fallback], [], [], 0)[0], 'system resolver queried'
    print('DNS retry:', mode, 'OK')
PY
NS

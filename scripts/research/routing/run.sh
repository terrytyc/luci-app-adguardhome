#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Offline fixture. No downloads or host service changes.
set -euo pipefail
case "$#:${3-}" in
    2:) fixture=probe.py ;;
    3:--timing) fixture=timing.py ;;
    *) echo "usage: bash $0 TEST_RUNTIME ASSET_DIR [--timing]" >&2; exit 2 ;;
esac
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d /tmp/agh-routing.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$1/rootfs.tar.gz" "$1/apk/sbin/apk.static" "$work/"
while read -r _ file; do
    [[ $file == rootfs.tar.gz || $file == apk.static ]] && continue
    cp -- "$2/$file" "$work/"
done < "$here/SHA256SUMS"
cp -- "$here"/{SHA256SUMS,generate.sh,probe.py,timing.py} "$work/"
cd "$work"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
    timeout -k 3s 90s unshare --user --map-root-user --net --mount --pid --fork --kill-child bash -eu -s "$fixture" <<'LAB'
mount --make-rprivate /
sha256sum --check --status SHA256SUMS
mkdir root
tar --no-same-owner -xzf rootfs.tar.gz -C root
# All unsigned packages are pinned by SHA256SUMS.
./apk.static extract --allow-untrusted --destination "$PWD/root" ./*.apk >/dev/null
for suffix in '' 2; do
    name=passwall$suffix
    mkdir "pw$suffix"
    tar --no-same-owner -xzf "pw$suffix.tar.gz" --strip-components=1 -C "pw$suffix"
    src="pw$suffix/luci-app-$name"
    cp -R "$src/root/usr/share/$name" root/usr/share/
    cp -R "$src/luasrc/$name" root/usr/lib/lua/luci/
done
mount -t proc proc root/proc
mount -t tmpfs tmpfs root/dev
for f in null zero random urandom; do
    touch "root/dev/$f"
    mount --bind "/dev/$f" "root/dev/$f"
done
chroot root /bin/busybox ip link set lo up
chroot root /bin/busybox mkdir -p /var/run/ubus
chroot root /sbin/ubusd &
for n in {1..100}; do
    chroot root /bin/ubus list >/dev/null 2>&1 && break
    sleep .03
done
chroot root /sbin/rpcd &
for n in {1..100}; do
    if chroot root /bin/ubus list uci 2>/dev/null | grep -qx uci; then break; fi
    sleep .03
done
chroot root /bin/ubus list uci | grep -qx uci
cp generate.sh root/tmp/
touch root/tmp/.agh-routing-fixture
# Local SOCKS endpoint for the synthetic default proxy node.
cat >root/tmp/socks.json <<'JSON'
{"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":1080,"protocol":"socks","settings":{"auth":"noauth","udp":true,"ip":"127.0.0.1"}}],"outbounds":[{"protocol":"freedom"}]}
JSON
chroot root /usr/bin/xray run -c /tmp/socks.json >socks.log &
python3 -B "$1"
LAB

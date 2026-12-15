#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Build stock releases only. No network access, installation or target changes.
set -eu
umask 077
[ "$#" -eq 2 ] || { echo "usage: sh $0 dnsmasq-2.91.tar.xz dnsmasq-2.93.tar.xz" >&2; exit 2; }
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d /tmp/agh-versions.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$1" "$work/2.91.tar.xz"
cp -- "$2" "$work/2.93.tar.xz"
cp "$here/../ingress/probe.py" "$work/ingress.py"
cp "$here/probe.py" "$work"
cd "$work"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
    timeout -k 2s 180s unshare --user --map-root-user --net --pid --fork --kill-child sh -eu <<'LAB'
# OpenWrt release hashes, v25.12.0 and v25.12.5 respectively.
sha256sum -c - <<'HASH'
f622682848b33677adb2b6ad08264618a2ae0a01da486a93fd8cd91186b3d153  2.91.tar.xz
0c00d4e5c97c8306e5fb932b348b34269c9c29a0e7df0e8e82958b407092bc19  2.93.tar.xz
HASH
busybox ip link set lo up
for addr in 192.0.2.11/32 192.0.2.12/32 192.0.2.13/32 192.0.2.14/32 2001:db8::12/128 198.51.100.200/32; do
    busybox ip addr add "$addr" dev lo
done
for version in 2.91 2.93; do
    tar --no-same-owner -xf "$version.tar.xz"
    make -s -j2 -C "dnsmasq-$version"
    python3 -I -B probe.py "dnsmasq-$version/src/dnsmasq"
done
LAB

#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Use a pristine local release archive. This fixture does not install a resolver.
set -eu
umask 077
[ "$#" -eq 1 ] || { echo "usage: sh $0 /path/to/dnsmasq-2.91.tar.xz" >&2; exit 2; }
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d /tmp/agh-ingress.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$1" "$work/release.tar.xz"
cp "$here/probe.py" "$here/reload.py" "$work"
tr -d '\r' <"$here/selective.patch" >"$work/selective.patch"
tr -d '\r' <"$here/reload.patch" >"$work/reload.patch"
cd "$work"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
    timeout -k 2s 180s unshare --user --map-root-user --net --pid --fork --kill-child sh -eu <<'LAB'
echo 'f622682848b33677adb2b6ad08264618a2ae0a01da486a93fd8cd91186b3d153  release.tar.xz' | sha256sum -c -
tar --no-same-owner -xf release.tar.xz
cp -a dnsmasq-2.91 variant
patch --batch --fuzz=0 -d variant -p1 <selective.patch
cp -a variant checked
patch --batch --fuzz=0 -d checked -p1 <reload.patch
for dir in dnsmasq-2.91 variant checked; do
    make -s -j2 -C "$dir"
done
size dnsmasq-2.91/src/dnsmasq variant/src/dnsmasq checked/src/dnsmasq
busybox ip link set lo up
for addr in 192.0.2.11/32 192.0.2.12/32 192.0.2.13/32 192.0.2.14/32 2001:db8::12/128 198.51.100.200/32; do
    busybox ip addr add "$addr" dev lo
done
python3 -I probe.py dnsmasq-2.91/src/dnsmasq variant/src/dnsmasq
python3 -I probe.py dnsmasq-2.91/src/dnsmasq checked/src/dnsmasq
python3 -I reload.py variant/src/dnsmasq checked/src/dnsmasq
LAB

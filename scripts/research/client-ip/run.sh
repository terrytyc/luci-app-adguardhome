#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Offline fixture only. Never source an installed configuration or join a live network.
set -eu
umask 077
: "${TARGET_ROOT:?set TARGET_ROOT to the prepared x86_64 OpenWrt runtime root}"
[ "$(id -u)" = 0 ] || { echo 'requires Linux root for unshare and chroot' >&2; exit 1; }
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
jail=$(mktemp -d /tmp/agh-client-ip.XXXXXXXX)
trap 'rm -rf -- "$jail"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
case "$#:${1-}" in
	0:) ;;
	2:--chain)
		cp -- "$2" "$jail/release.tar.xz"
		tr -d '\r' <"$here/../ingress/selective.patch" >"$jail/selective.patch" ;;
	*) echo "usage: sh $0 [--chain /path/to/dnsmasq-2.91.tar.xz]" >&2; exit 2 ;;
esac
mkdir -p "$jail/lib" "$jail/etc/ssl/certs" "$jail/proc" "$jail/tmp"
cp "$TARGET_ROOT/usr/bin/AdGuardHome" "$jail/"
cp "$TARGET_ROOT/lib/libc.so" "$TARGET_ROOT/lib/libgcc_s.so.1" "$jail/lib/"
ln -s libc.so "$jail/lib/ld-musl-x86_64.so.1"
cd "$jail"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
	timeout -k 2s 120s unshare --net --mount --pid --fork --kill-child sh -eu -s "$here" <<'ISOLATED'
mount --make-rprivate /
mount -t proc proc proc
busybox ip link set lo up
for addr in 192.0.2.11/32 192.0.2.12/32 2001:db8::12/128; do
	busybox ip addr add "$addr" dev lo
done
printf '127.0.0.1 localhost\n' >etc/hosts
printf 'nameserver 127.0.0.1\n' >etc/resolv.conf
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -sha256 -nodes \
	-days 1 -subj /CN=doh.test -addext 'subjectAltName=IP:127.0.0.1,DNS:doh.test' \
	-keyout key.pem -out cert.pem
cp cert.pem etc/ssl/certs/ca-certificates.crt
chroot . /AdGuardHome --version
test="$1/probe.py"
if [ -f release.tar.xz ]; then
	echo 'f622682848b33677adb2b6ad08264618a2ae0a01da486a93fd8cd91186b3d153  release.tar.xz' | sha256sum -c -
	tar --no-same-owner -xf release.tar.xz
	patch --batch --fuzz=0 -d dnsmasq-2.91 -p1 <selective.patch
	make -s -j2 -C dnsmasq-2.91
	test="$1/../chain/probe.py"
fi
for family in 4 6; do
	mkdir "work$family"
	cp "$1/fixture.yaml" "work$family/AdGuardHome.yaml"
	python3 -I "$test" "$family"
done
ISOLATED

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Fetch only the pinned x86_64 test runtime; no SDK or host package installation.
set -Eeuo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ $# == 1 && $1 == /* && ! -e $1 && ! -L $1 ]] ||
	die 'usage: scripts/prepare-test-runtime.sh /absolute/new-directory'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'Linux x86_64 is required'
runtime=$1
umask 077
mkdir -- "$runtime"
mkdir -- "$runtime/root" "$runtime/apk"

fetch() {
	local name=$1 checksum=$2 url=$3
	wget -q --https-only --timeout=30 --tries=3 -O "$runtime/$name" "$url"
	printf '%s  %s\n' "$checksum" "$runtime/$name" | sha256sum --check --status ||
		die "checksum mismatch: $name"
}

# Rootfs checksum: https://downloads.openwrt.org/releases/25.12.0/targets/x86/64/
fetch rootfs.tar.gz 11c2f26b9d48c02cbdb3b63d499e1f6413ed62bcdbbea78937b12279b95acb1e \
	https://downloads.openwrt.org/releases/25.12.0/targets/x86/64/openwrt-25.12.0-x86-64-rootfs.tar.gz
fetch apk-tools-static.apk fcae260cc4d023fa49bb1f525e9acfd784fdce79d1f32aaf2d794835ada02932 \
	https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/apk-tools-static-3.0.12-r0.apk
fetch digest.apk 0748956f7fc2198c7bba9f8426894b8fa97a83e1c25b438c36ac9cc30dcaa9f8 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/ucode-mod-digest-2026.07.09~b885dd0f-r5.apk
# OpenWrt rebuilt 1.0.1-r2 in place. Verified against the signed 25.12 packages
# index (APK identity fcd0ef3b703fb6fcf7fcb136850b35b15b740d65b8d9878b2d451d39c9325aeb).
fetch adguardhome.apk a6f3efafcdd631a68a08c2c595e78303fef0495aed21fa5ec660b9f28d33276b \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/adguardhome-1.0.1-r2.apk
fetch flock.apk 2beb095dd74e47e6545af914d4a19d3f575fa1dd597882aa31624055050d82f3 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/flock-2.41.5-r1.apk
fetch rsync.apk fc889afa7da50a09e392d7afb7d8b495a380620623b3595b49797eb4ad54530f \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/rsync-3.5.2-r1.apk
fetch libacl.apk ca84a01c017e088f8ab7ff485a85b09f7f86b72acd755234a96a53bdce91c008 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libacl-2.3.2-r2.apk
fetch libattr.apk 3706aa111273afe0f5c0da25cc1a26b429eb8e3ee3f3646c017a6902c344a4ea \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libattr-2.5.2-r3.apk
fetch libpopt0.apk 3d8af4d033c1842ca0e50101c7a968c3a8c12381afeb016d5135b17fad1f51c8 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libpopt0-1.19-r1.apk

# Preserve target permissions even when the caller is unprivileged.
tar -xpzf "$runtime/rootfs.tar.gz" -C "$runtime/root" \
	./lib ./usr/lib ./usr/bin/ucode ./sbin/uci \
	./sbin/procd ./sbin/ubusd ./bin/ubus ./bin/busybox ./usr/bin/jshn ./usr/share/libubox/jshn.sh \
	./etc/rc.common ./etc/hosts ./etc/config/firewall ./etc/config/dhcp \
	./sbin/ujail ./sbin/validate_data ./usr/bin/jsonfilter
tar --warning=no-unknown-keyword -xpzf "$runtime/apk-tools-static.apk" -C "$runtime/apk" sbin/apk.static
# The exact downloaded bytes were checked above; extraction executes no package scripts.
"$runtime/apk/sbin/apk.static" extract --allow-untrusted \
	--destination "$runtime/root" "$runtime/digest.apk"
"$runtime/apk/sbin/apk.static" extract --allow-untrusted \
	--destination "$runtime/root" "$runtime/adguardhome.apk"
"$runtime/apk/sbin/apk.static" extract --allow-untrusted \
	--destination "$runtime/root" "$runtime/flock.apk"
for name in rsync libacl libattr libpopt0; do
	"$runtime/apk/sbin/apk.static" extract --allow-untrusted \
		--destination "$runtime/root" "$runtime/$name.apk"
done
"$runtime/apk/sbin/apk.static" --version
"$runtime/root/lib/ld-musl-x86_64.so.1" \
	--library-path "$runtime/root/lib:$runtime/root/usr/lib" \
	"$runtime/root/usr/bin/ucode" -L "$runtime/root/usr/lib/ucode" \
	-e 'import { sha256 } from "digest"; import * as fs from "fs"; import * as uloop from "uloop"; if (sha256("test") != "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08") exit(1);'
printf 'TEST_RUNTIME_OK root=%s/root apk=%s/apk/sbin/apk.static\n' "$runtime" "$runtime"

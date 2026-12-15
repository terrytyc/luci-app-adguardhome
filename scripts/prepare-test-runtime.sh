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
# In-place rebuilds verified against the signed 25.12 base and packages
# indexes on 2026-12-15. Pin the exact bytes as well as the versions.
fetch digest.apk 764c06ed947eff921367378f61e91343ac8b5458acad8c95b19a4d511984791c \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/ucode-mod-digest-2026.07.09~b885dd0f-r5.apk
fetch adguardhome.apk f4460bec8a90903465838a2297290dfe3b05b975240e0c336f2d6fa4158da6e2 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/adguardhome-1.0.1-r2.apk
fetch flock.apk 2b48f79b0116eae1574da43db5a84f70da1cc8e4a6821c05ee5b8b8f94b3c4d5 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/flock-2.41.5-r1.apk
fetch rsync.apk aa7b67f8ac678ce9d3257053da1c51520669f012f3d2e08ee7e5f8b36d4c80ab \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/rsync-3.5.2-r1.apk
fetch libacl.apk 18f5994bbce9b12671e6f8dad03043b01b8a3a95c53104f38b672c73478a230f \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libacl-2.3.2-r2.apk
fetch libattr.apk fb2b138a434060b8543c72320a58f6ecbf77670ea45822eeb26d48665c7cbd68 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libattr-2.5.2-r3.apk
fetch libpopt0.apk 17577be80f4e0a3fb3671fbc1aba30d002e6d55f776363957265a6edba05e512 \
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

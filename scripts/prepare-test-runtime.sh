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
# Alpine package, binary and index verified with the official 6165ee59 key.
fetch apk-tools-static.apk 3c82b5702b799eae126d4d4f5a794fa46e17d98d35512ef19f104593102994ca \
	https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/apk-tools-static-3.0.15-r0.apk
# In-place rebuilds verified against the signed 25.12 base and packages
# indexes on 2026-12-24. Pin the exact bytes as well as the versions.
fetch digest.apk 0748956f7fc2198c7bba9f8426894b8fa97a83e1c25b438c36ac9cc30dcaa9f8 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/ucode-mod-digest-2026.07.09~b885dd0f-r5.apk
fetch adguardhome.apk 9dd013481881ef01a4344c5bdf8dcfeafc964fa57adb627a2b564995e736266d \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/adguardhome-1.0.3-r1.apk
fetch flock.apk 2beb095dd74e47e6545af914d4a19d3f575fa1dd597882aa31624055050d82f3 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/flock-2.41.5-r1.apk
fetch rsync.apk 908290341f136014e989bd45e7fbacc320948f66b851ec6f3d912a284ecbe0f0 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/rsync-3.5.2-r1.apk
fetch libacl.apk 19d0ab445790efc58ff179678a601c16a72cf5389ad100895d2ebad48ba84ff2 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libacl-2.3.2-r2.apk
fetch libattr.apk 3113d597f688c5b0554d3f2b9a37bae35b631f4818eaf4ae0cbf10f2a2c2faf0 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libattr-2.5.2-r3.apk
fetch libpopt0.apk 3d8af4d033c1842ca0e50101c7a968c3a8c12381afeb016d5135b17fad1f51c8 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libpopt0-1.19-r1.apk

mkdir "$runtime/extra"
fetch extra/libncurses6-6.4-r3.apk af3e1e63bcbcf897b147f9f0d2f4cf60b43dc4ed2e871997f5f54fdfbc561dd5 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libncurses6-6.4-r3.apk
fetch extra/libreadline8-8.3-r1.apk cdee342037951936da230e43b3b38c708f8ec869a76251a433db391f7910da48 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/libreadline8-8.3-r1.apk
fetch extra/terminfo-6.4-r3.apk 6e4518c6fd8b5b81eeef8d2cb9140eec36018d81078dc85bf86553749da740f9 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/base/terminfo-6.4-r3.apk
fetch extra/curl-8.23.0-r1.apk ecac30d9a6ce7eced003b0c8d4c83c12a7b256c13ac2490994af2771f82a7494 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/curl-8.23.0-r1.apk
fetch extra/gpgv2-2.4.8-r1.apk b677895a20631d1f3e5628bc0bfac6bb5b14e4c08050688b9851a6b0bcc3a300 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/gpgv2-2.4.8-r1.apk
fetch extra/libassuan-3.0.2-r1.apk 44ad21bfe3370952e068a3f0cd9de679f0ddaf3d450b03de981bb41e08a75202 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libassuan-3.0.2-r1.apk
fetch extra/libcurl4-8.23.0-r1.apk 4d74add31f022389cc55b9a403f669a05207f1b1019e24fdc0bf42051de527bf \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libcurl4-8.23.0-r1.apk
fetch extra/libgcrypt-1.11.1-r1.apk 701fa023471e32d671e949dc29a62942a6ea61631a4ef9905ac1e6c5c3b02636 \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libgcrypt-1.11.1-r1.apk
fetch extra/libgpg-error-1.55-r1.apk 50c703f3c090d5996ce94442eae120e75ec047c59321c33d90f18f7dc60de45b \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libgpg-error-1.55-r1.apk
fetch extra/libksba-1.6.7-r1.apk 1801c1bad0cc8ba15ce2521fae9d9b808a96898710b43d1df691193b5f05c27e \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libksba-1.6.7-r1.apk
fetch extra/libnghttp2-14-1.70.0-r1.apk f77f9c74732bc333f964f92ba55229f1f5f165dd6bee74b8792a1bd822e9a7bc \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libnghttp2-14-1.70.0-r1.apk
fetch extra/libnpth-1.8-r1.apk a2203aeacb591e75035b48f4dbcf5543dafbc5497ded103cb3f83c71b8804bff \
	https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/packages/libnpth-1.8-r1.apk
fetch oldcore.tar.gz 5e5fefff5b3126b38d5669d8a3b60b3f65d5ad94ba7464f84dd9737d8c3cc2f4 \
	https://github.com/AdguardTeam/AdGuardHome/releases/download/v1.0.1/AdGuardHome_linux_amd64.tar.gz
fetch core.tar.gz a0c599480f511178abec1fe1c05a7a7656a9772611618f1968243bd62ccabd2e \
	https://github.com/AdguardTeam/AdGuardHome/releases/download/v1.0.3/AdGuardHome_linux_amd64.tar.gz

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
# Keep the vendor APK for the explicit coexistence test only.
tar -xOzf "$runtime/core.tar.gz" ./AdGuardHome/AdGuardHome >"$runtime/root/usr/bin/AdGuardHome"
chmod 0755 "$runtime/root/usr/bin/AdGuardHome"
echo "a77f1155d11ca90c36e9f60989952560526cb723a4726bc5cebcacc726f23af5  $runtime/root/usr/bin/AdGuardHome" | sha256sum -c -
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

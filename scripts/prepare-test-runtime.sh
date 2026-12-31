#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Prepare the x86_64 test runtime or replay the verified release inputs offline.
set -Eeuo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ ( $# == 1 || $# == 2 ) && $1 == /* && ! -e $1 && ! -L $1 ]] ||
	die 'usage: scripts/prepare-test-runtime.sh /absolute/new-directory [offline-input]'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || die 'Linux x86_64 is required'
scripts=$(cd -- "$(dirname -- "$0")" && pwd -P)
. "$scripts/openwrt-download.sh"
runtime=$1
snapshot=
if [[ $# == 2 ]]; then
	snapshot=$(cd -- "${2:?}" && pwd -P)
fi
umask 077
mkdir -- "$runtime"
mkdir -- "$runtime/root" "$runtime/apk"

fetch() {
	local name=$1 checksum=$2 url=$3
	if [[ -n $snapshot ]]; then
		cp "$snapshot/$name" "$runtime/$name"
	elif [[ $url == https://downloads.openwrt.org/* ]]; then
		download_openwrt "${url#https://downloads.openwrt.org/}" "$runtime/$name" "$checksum" ||
			die "OpenWrt download or checksum failed: $name"
		return
	else
		wget -q --https-only --timeout=30 --tries=3 -O "$runtime/$name" "$url" ||
			die "download failed: $name ($url)"
	fi
	printf '%s  %s\n' "$checksum" "$runtime/$name" | sha256sum --check --status ||
		die "checksum mismatch: $name"
}

# Rootfs checksum: https://downloads.openwrt.org/releases/25.12.0/targets/x86/64/
fetch rootfs.tar.gz 11c2f26b9d48c02cbdb3b63d499e1f6413ed62bcdbbea78937b12279b95acb1e \
	https://downloads.openwrt.org/releases/25.12.0/targets/x86/64/openwrt-25.12.0-x86-64-rootfs.tar.gz
# Alpine package, binary and index verified with the official 6165ee59 key.
fetch apk-tools-static.apk 3c82b5702b799eae126d4d4f5a794fa46e17d98d35512ef19f104593102994ca \
	https://dl-cdn.alpinelinux.org/alpine/v3.23/main/x86_64/apk-tools-static-3.0.15-r0.apk
if [[ -z $snapshot ]]; then
	fetch oldcore.tar.gz 5e5fefff5b3126b38d5669d8a3b60b3f65d5ad94ba7464f84dd9737d8c3cc2f4 \
		https://github.com/AdguardTeam/AdGuardHome/releases/download/v1.0.1/AdGuardHome_linux_amd64.tar.gz
fi
fetch core.tar.gz a0c599480f511178abec1fe1c05a7a7656a9772611618f1968243bd62ccabd2e \
	https://github.com/AdguardTeam/AdGuardHome/releases/download/v1.0.3/AdGuardHome_linux_amd64.tar.gz

# Preserve target permissions even when the caller is unprivileged.
tar -xpzf "$runtime/rootfs.tar.gz" -C "$runtime/root" \
	./lib ./usr/lib ./usr/bin/ucode ./sbin/uci \
	./sbin/procd ./sbin/ubusd ./bin/ubus ./bin/busybox ./usr/bin/jshn ./usr/share/libubox/jshn.sh \
	./etc/rc.common ./etc/hosts ./etc/config/firewall ./etc/config/dhcp \
	./sbin/ujail ./sbin/validate_data ./usr/bin/jsonfilter
tar --warning=no-unknown-keyword -xpzf "$runtime/apk-tools-static.apk" -C "$runtime/apk" sbin/apk.static
apk=$runtime/apk/sbin/apk.static
sh "$scripts/openwrt-deps.sh" "$apk" "$runtime/deps" "$runtime/rootfs.tar.gz" "$snapshot"
# OpenWrt signs the index. The files were authenticated by apk fetch above.
if [[ -z $snapshot ]]; then
	mkdir "$runtime/vendor"
	mv "$runtime/deps/packages"/adguardhome-*.apk "$runtime/vendor/"
	# Lifecycle tests use the vendor service, UCI and capabilities files.
	"$apk" extract --allow-untrusted --destination "$runtime/root" "$runtime"/vendor/adguardhome-*.apk
fi
for file in "$runtime"/deps/base/{ucode-mod-digest,flock,libpopt0}-*.apk \
	"$runtime"/deps/packages/{rsync,libacl,libattr}-*.apk; do
	"$apk" extract --allow-untrusted --destination "$runtime/root" "$file"
done
tar -xOzf "$runtime/core.tar.gz" ./AdGuardHome/AdGuardHome >"$runtime/root/usr/bin/AdGuardHome"
chmod 0755 "$runtime/root/usr/bin/AdGuardHome"
echo "a77f1155d11ca90c36e9f60989952560526cb723a4726bc5cebcacc726f23af5  $runtime/root/usr/bin/AdGuardHome" | sha256sum -c -
"$apk" --version
"$runtime/root/lib/ld-musl-x86_64.so.1" \
	--library-path "$runtime/root/lib:$runtime/root/usr/lib" \
	"$runtime/root/usr/bin/ucode" -L "$runtime/root/usr/lib/ucode" \
	-e 'import { sha256 } from "digest"; import * as fs from "fs"; import * as uloop from "uloop"; if (sha256("test") != "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08") exit(1);'
printf 'TEST_RUNTIME_OK root=%s/root apk=%s/apk/sbin/apk.static\n' "$runtime" "$runtime"

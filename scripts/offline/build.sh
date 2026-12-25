#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Usage: APK_SIGNING_KEY_B64=... build.sh APK PUBLIC_KEY SIGNED_FEED INPUTS OUTPUT VERSION
set -eu
apk=$1 pub=$2 feed=$3 input=$4 output=$5 version=$6
scripts=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM HUP
base=adguardhome-manager-$version-linux-amd64-offline
dest=$tmp/$base
repo=$dest/packages
mkdir -p "$repo" "$dest/keys" "$output"
chmod 0755 "$output"
printf '%s' "$APK_SIGNING_KEY_B64" | base64 -d >"$tmp/private.pem"
unset APK_SIGNING_KEY_B64
cp "$pub" "$dest/keys/public-key.pem"
cp "$feed"/luci-*-"$version".apk "$repo/"
"$apk" --keys-dir "$dest/keys" verify "$repo/"*.apk >/dev/null
# Re-establish trust from source pins, never from an artifact-supplied key.
awk '$1=="fetch" && ($2=="rootfs.tar.gz" || $2=="core.tar.gz" || $2=="apk-tools-static.apk") {
	print $3 "  " $2
}' "$scripts/prepare-test-runtime.sh" >"$tmp/hashes"
[ "$(wc -l <"$tmp/hashes")" -eq 3 ]
(cd "$input" && sha256sum -c "$tmp/hashes" >/dev/null)
input=$(cd "$input" && pwd -P)
# Alpine 3.23's original apk cannot fetch version constraints. Replay with
# the exact verified resolver used in CI, independently of the signing tool.
tar -xzf "$input/apk-tools-static.apk" -C "$tmp" sbin/apk.static
sh "$scripts/openwrt-deps.sh" "$tmp/sbin/apk.static" "$tmp/deps" "$input/rootfs.tar.gz" "$input"
cp "$tmp/deps/base/"*.apk "$tmp/deps/packages/"*.apk "$repo/"
cp "$input/core.tar.gz" "$dest/AdGuardHome_linux_amd64.tar.gz"
# System dependencies retain their original bytes. The signed index binds
# them to this isolated repository, never to the normal two-package feed.
"$apk" mkndx --allow-untrusted --sign-key "$tmp/private.pem" --output "$repo/packages.adb" "$repo/"*.apk
"$apk" --keys-dir "$dest/keys" verify "$repo/packages.adb"
sed "s/@VERSION@/$version/g" "$scripts/offline/install.sh" >"$dest/install.sh"
cp "$scripts/offline/README.md" "$dest/README.md"
(cd "$dest" && sha256sum install.sh keys/* packages/* AdGuardHome_linux_amd64.tar.gz >SHA256SUMS)
chmod 0755 "$dest" "$dest/keys" "$repo" "$dest/install.sh"
chmod 0644 "$dest/keys/"* "$repo/"* "$dest/README.md" "$dest/SHA256SUMS" "$dest/"*.gz
tar -C "$tmp" -czf "$output/$base.tar.gz" "$base"
(cd "$output" && sha256sum "$base.tar.gz" >"$base.tar.gz.sha256")
chmod 0644 "$output/$base.tar.gz" "$output/$base.tar.gz.sha256"

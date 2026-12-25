#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Fetch from signed 25.12 indexes, or replay the same indexes without a network.
# The caller has already checked the rootfs archive against the source pin.
set -eu
apk=$1 dest=$2 rootfs=$3 snapshot=${4:-}
umask 077
mkdir "$dest"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM HUP
mkdir "$work/root" "$work/keys"
tar -xOzf "$rootfs" ./etc/apk/keys/openwrt-25.12.pem >"$work/keys/openwrt-25.12.pem"

fetch() {
	"$apk" --root "$work/root" --arch x86_64 --keys-dir "$work/keys" \
		--repositories-file /dev/null --timeout 30 "$@"
}

feed() {
	repo=$1
	shift
	if [ -n "$snapshot" ]; then
		# Always fetch to an empty directory. Existing files of the same
		# size can otherwise satisfy apk fetch without a content check.
		mkdir "$dest/$repo"
		fetch --no-network --repository "$snapshot/$repo/packages.adb" \
			fetch -o "$dest/$repo" "$@"
		return
	fi

	url=https://downloads.openwrt.org/releases/25.12.0/packages/x86_64/$repo/packages.adb
	for attempt in 1 2 3; do
		stage=$work/$repo-$attempt
		mkdir -p "$stage/cache" "$stage/files"
		if fetch --cache-dir "$stage/cache" --repository "$url" fetch -o "$stage/files" "$@"; then
			# Keep exactly the signed index used to verify these packages.
			cp "$stage/cache"/APKINDEX.* "$stage/files/packages.adb"
			mv "$stage/files" "$dest/$repo"
			return
		fi
		[ "$attempt" -lt 3 ] || return 1
		echo "Refreshing OpenWrt $repo index and retrying in a clean directory" >&2
		sleep "$((attempt * 2))"
	done
}

# Minimum tested versions. Only named packages from their original feed
# are eligible. A dependency or ABI change still has to pass the solver.
feed base 'ucode-mod-digest>=2026.07.09~b885dd0f-r5' 'flock>=2.41.5-r1' \
	'libpopt0>=1.19-r1' 'libncurses6>=6.4-r3' 'libreadline8>=8.3-r1' 'terminfo>=6.4-r3'
set -- 'rsync>=3.5.2-r1' 'libacl>=2.3.2-r2' 'libattr>=2.5.2-r3' \
	'curl>=8.23.0-r1' 'gpgv2>=2.4.8-r1' 'libassuan>=3.0.2-r1' 'libcurl4>=8.23.0-r1' \
	'libgcrypt>=1.11.1-r1' 'libgpg-error>=1.55-r1' 'libksba>=1.6.7-r1' \
	'libnghttp2-14>=1.70.0-r1' 'libnpth>=1.8-r1'
# Only lifecycle and coexistence tests need the distribution's AdGuard Home.
[ -n "$snapshot" ] || set -- "$@" 'adguardhome>=1.0.3-r1'
feed packages "$@"

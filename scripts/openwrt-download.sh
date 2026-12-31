#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Shared by the Linux test setup only. Keep the same OpenWrt release path
# across mirrors. Trust comes from the pinned hashes or signed APK indexes.
openwrt_hosts='downloads.openwrt.org mirrors.tuna.tsinghua.edu.cn/openwrt mirrors.ustc.edu.cn/openwrt'

download_openwrt() {
	for host in $openwrt_hosts; do
		echo "Fetching ${1##*/} from $host" >&2
		if timeout 300 wget -q --https-only --timeout=30 --tries=1 -O "$2" "https://$host/$1" &&
		   printf '%s  %s\n' "$3" "$2" | sha256sum --check --status; then
			return 0
		fi
	done
	return 1
}

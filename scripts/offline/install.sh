#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# One-time, network-free installation on a matching 25.12 x86_64 base.
set -eu
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
die() { echo "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] && [ "$(uname -m)" = x86_64 ] || die 'Requires root on x86_64.'
cd -P "$(dirname "$0")"
dir=$PWD
main=luci-app-adguardhome-manager
locale=luci-i18n-adguardhome-manager-zh-cn
version='@VERSION@'
share=/usr/share/luci-app-adguardhome
[ -r /etc/openwrt_release ] && grep -Eq "^DISTRIB_RELEASE=['\"]?25\.12([.'\"-]|$)" /etc/openwrt_release ||
	die 'Requires a 25.12 x86_64 OpenWrt or ImmortalWrt base.'
sha256sum -cs SHA256SUMS || die 'Damaged installation bundle.'
[ -z "$(uci -q changes || echo error)" ] || die 'Apply or revert pending UCI changes first.'
if apk --network=no --repositories-file /dev/null info -e luci-app-adguardhome >/dev/null 2>&1; then
	die 'Back up and remove the legacy LuCI plugin before installing.'
fi
# Trust the verified bundle key only for this temporary, local repository.
local_apk() {
	apk --network=no --repositories-file /dev/null --keys-dir "$dir/keys" \
		--repository "$dir/packages/packages.adb" "$@"
}
local_apk verify packages/packages.adb "packages/$main-$version.apk" "packages/$locale-$version.apk" >/dev/null
if apk --network=no --repositories-file /dev/null info -e "$main" >/dev/null 2>&1; then
	[ "$(cat "$share/version")" = "$version" ] || die 'Use the signed feed to update an existing manager.'
fi
# Do not replace system packages to satisfy a mismatched dependency set.
plan=$(local_apk --simulate add "$main" "$locale" 2>&1) || die "$plan"
echo "$plan"
if echo "$plan" | grep -Eq '(Upgrading|Downgrading|Replacing|Purging|Reinstalling) '; then
	die 'Installation would replace existing packages. Install matching dependencies first.'
fi
if [ ! -e /usr/libexec/agh-manager/AdGuardHome ]; then
	[ "$(df -Pk /usr | awk 'END {print $4}')" -ge 61440 ] || die 'Insufficient space for extraction and installation.'
fi
local_apk add "$main" "$locale"
[ "$(cat "$share/version")" = "$version" ] || die 'Unexpected installed manager version.'
/bin/sh "$share/core-manager.sh" seed "$dir/AdGuardHome_linux_amd64.tar.gz" ||
	die 'Unable to install the verified core. Check logread before retrying.'
/etc/init.d/AdGuardHome install_check
printf 'Offline installation verified. Manager %s, core ' "$version"
/bin/sh "$share/core-manager.sh" version

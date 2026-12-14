#!/bin/sh /etc/rc.common
# SPDX-License-Identifier: Apache-2.0
# Invoked only by the coordinator under its writer lock. Keep the packaged
# service, identity, limits, capabilities and jail, but never commit a /tmp
# work_dir to UCI. rc.common must register the ordinary lowercase service.
[ "$action" = start_ram ] || exit 1
initscript=/etc/init.d/adguardhome
. "$initscript" || exit 1
EXTRA_COMMANDS=start_ram

start_ram() {
	local expected="$1" configured=0
	# rc.common sources procd.sh after reading this file. Scope the override
	# to this one validation call. Keep the platform's own validation rules.
	uci_validate_section() {
		[ "$1:$2:$3" = adguardhome:adguardhome:config ] || exit 1
		unset -f uci_validate_section
		. /lib/functions/procd.sh || exit 1
		uci_validate_section "$@" || exit 1
		[ -z "$config$workdir" ] && [ "$config_file" = "$expected" ] &&
			[ "$work_dir/AdGuardHome.yaml" = "$expected" ] &&
			[ "$user:$group" = adguardhome:adguardhome ] || exit 1
		work_dir=/tmp/luci-app-adguardhome-memory/work
		configured=1
	}
	start
}

# A direct reload of the lowercase service would use the persistent UCI
# work_dir. Only the coordinator may reload a live RAM generation.
service_triggers() {
	[ "$configured" = 1 ] || exit 1
}

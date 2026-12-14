#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The harness owns a fresh PID namespace. ns_last_pid includes threads.
# These budgets catch runaway loops, not differences in CPU scheduling.
service=/etc/init.d/AdGuardHome
budget_start() {
	first=$(cat /proc/sys/kernel/ns_last_pid)
}
budget_end() {
	last=$(cat /proc/sys/kernel/ns_last_pid)
	delta=$((last - first))
	echo "profile $1 pidDelta=$delta budget=$2"
	[ "$delta" -ge 0 ] && [ "$delta" -le "$2" ] || fail "PID budget exceeded for $1"
}

uci set adguardhome.config.enabled=1
uci set adguardhome.luci.redirect=none
uci set adguardhome.luci.memory_writeback_interval=0
uci commit adguardhome
for mode in 0 1; do
	uci set adguardhome.luci.run_from_memory="$mode"
	uci commit adguardhome
	budget_start
	"$service" start || fail 'Profile startup'
	budget_end "start-$mode" 930
	"$service" install_check && "$service" memory_status | grep -qx "active=$mode" ||
		fail "Storage mode $mode did not start"
	ubus -t 5 call luci.adguardhome get_overview >/dev/null || fail 'Initial overview'
	budget_start
	for round in 1 2 3 4 5; do
		ubus -t 5 call luci.adguardhome get_overview '{"poll":true}' >/dev/null || fail "Poll $round"
	done
	budget_end "poll-$mode" 40
	if [ "$mode" = 1 ]; then
		budget_start
		"$service" memory_writeback || fail 'Profile write-back'
		budget_end writeback 155
	fi
	budget_start
	"$service" restart || fail 'Profile restart'
	budget_end "restart-$mode" 950
	"$service" install_check || fail 'Restart health'
	budget_start
	"$service" stop || fail 'Profile stop'
	budget_end "stop-$mode" 545
done
echo 'PROFILE_OK local,ram'

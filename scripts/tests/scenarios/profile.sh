#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# The harness owns a fresh PID namespace. ns_last_pid includes threads.
# These budgets catch runaway loops, not differences in CPU scheduling.
service=/etc/init.d/AdGuardHome
budget_start() {
	if [ -x /test/peak ]; then
		echo 1 >/tmp/profile-active
		/test/peak &
		observer=$!
	fi
	first=$(cat /proc/sys/kernel/ns_last_pid)
}
budget_end() {
	last=$(cat /proc/sys/kernel/ns_last_pid)
	if [ -x /test/peak ]; then
		printf 'peak %s ' "$1"
		: >/tmp/profile-active
		wait "$observer" || fail "Unable to sample $1"
	fi
	delta=$((last - first))
	echo "profile $1 pidDelta=$delta budget=$2"
	[ "$delta" -ge 0 ] && [ "$delta" -le "$2" ] || fail "PID budget exceeded for $1"
}

uci set adguardhome.config.enabled=1
if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
	# Synthetic 11 MiB tree with the same shape as the measured workload.
	# Exercise resolver hand-off as well as verifying a changed file on disk.
	data=/etc/AdGuardHome/data
	mkdir -p "$data/filters"
	dd if=/dev/zero of="$data/filters/991.txt" bs=1024 count=5676 2>/dev/null
	dd if=/dev/zero of="$data/querylog.json.1" bs=1024 count=5320 2>/dev/null
	dd if=/dev/zero of="$data/stub" bs=1024 count=100 2>/dev/null
	touch "$data/note1" "$data/note2"
	chown -R 853:853 "$data"
	uci set 'dhcp.@dnsmasq[0].port=5053'
	uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
	uci commit dhcp
	uci set adguardhome.luci.redirect=dnsmasq-upstream
	uci set adguardhome.luci.memory_writeback_interval=120
	set -- 1
	start_limit=1150 restart_limit=1450 stop_limit=800
else
	uci set adguardhome.luci.redirect=none
	uci set adguardhome.luci.memory_writeback_interval=0
	set -- 0 1
	start_limit=810 restart_limit=810 stop_limit=440
fi
uci commit adguardhome
for mode do
	uci set adguardhome.luci.run_from_memory="$mode"
	uci commit adguardhome
	budget_start
	"$service" start || fail 'Profile startup'
	budget_end "start-$mode" "$start_limit"
	"$service" install_check || fail "Health check failed in storage mode $mode"
	check_storage_mode "$mode" || fail "Storage mode $mode did not start"
	ubus -t 5 call luci.adguardhome get_overview >/dev/null || fail 'Initial overview'
	budget_start
	for round in 1 2 3 4 5; do
		ubus -t 5 call luci.adguardhome get_overview '{"poll":true}' >/dev/null || fail "Poll $round"
	done
	budget_end "poll-$mode" 40
	if [ "$mode" = 1 ]; then
		if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
			nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'dnsmasq lookup'
			nslookup localhost. 127.0.0.1:53335 >/dev/null || fail 'Core lookup'
			echo updated >/tmp/luci-app-adguardhome-memory/work/data/note1
		fi
		budget_start
		"$service" memory_writeback || fail 'Profile write-back'
		budget_end writeback 130
		[ "${AGH_PROFILE_DNS:-0}" != 1 ] || [ "$(cat "$data/note1")" = updated ] || fail 'Missing checkpoint'
	fi
	budget_start
	"$service" restart || fail 'Profile restart'
	budget_end "restart-$mode" "$restart_limit"
	"$service" install_check || fail 'Restart health'
	budget_start
	"$service" stop || fail 'Profile stop'
	budget_end "stop-$mode" "$stop_limit"
done
if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then echo 'PROFILE_OK ram,dnsmasq'; else echo 'PROFILE_OK local,ram'; fi

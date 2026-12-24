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

uci set aghmanager.config.enabled=1
if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
	# Synthetic 11 MiB tree with the same shape as the measured workload.
	# Exercise resolver hand-off as well as verifying a changed file on disk.
	data=/etc/AdGuardHome/data
	mkdir -p "$data/filters"
	# All-zero fixtures become holes under --sparse and hide most I/O.
	dd if=/dev/zero bs=1024 count=5676 2>/dev/null | tr '\0' ' ' >"$data/filters/991.txt"
	dd if=/dev/zero bs=1024 count=5320 2>/dev/null | tr '\0' ' ' >"$data/querylog.json.1"
	dd if=/dev/urandom of="$data/stub" bs=1024 count=100 2>/dev/null
	touch "$data/note1" "$data/note2"
	chown -R 853:853 "$data"
	uci set 'dhcp.@dnsmasq[0].port=5053'
	uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
	uci commit dhcp
	uci set aghmanager.luci.redirect=dnsmasq-upstream
	uci set aghmanager.luci.memory_writeback_interval=120
	set -- 1
	start_limit=1150 restart_limit=1450 stop_limit=800
else
	uci set aghmanager.luci.redirect=none
	uci set aghmanager.luci.memory_writeback_interval=0
	set -- 0 1
	start_limit=810 restart_limit=810 stop_limit=440
fi
uci commit aghmanager
for mode do
	uci set aghmanager.luci.run_from_memory="$mode"
	uci commit aghmanager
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
	# Test the very first Apply, before an explicit restart can hide a
	# missing baseline after the core canonicalizes the packaged YAML.
	[ -s /var/run/luci-app-adguardhome/applied-runtime ] ||
		fail "No verified runtime baseline after first startup in storage mode $mode"
	initial_core=$(core_pid)
	budget_start
	apply_luci_settings false
	budget_end "first-apply-$mode" 360
	[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
		[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] &&
		[ "$(core_pid)" = "$initial_core" ] || fail 'First Apply restarted the core'
	if [ "$mode" = 1 ]; then
		if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
			[ "$(du -sk /tmp/luci-app-adguardhome-memory/work/data | awk '{print $1}')" -ge 11000 ] ||
				fail 'RAM test did not allocate the expected data'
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
	# A CLI restart and the two LuCI actions take different paths.
	# Use a normalized YAML baseline and verify actual procd process IDs.
	if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
		for force in false true; do
			old_core=$(core_pid)
			old=$(ubus -S call service list '{"name":"AdGuardHome"}')
			case "$force" in
				false) label=apply limit=360 ;;
				true) label=force-apply limit=1850 ;;
			esac
			budget_start
			apply_luci_settings "$force"
			budget_end "$label" "$limit"
			[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
				[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = "$force" ] ||
				fail "Wrong result for $label"
			new=$(ubus -S call service list '{"name":"AdGuardHome"}')
			for name in core monitor querylog_monitor; do
				if [ "$name" = core ]; then
					previous="$old_core"
					current=$(core_pid)
				else
					key="@.AdGuardHome.instances.$name.pid"
					previous=$(jsonfilter -s "$old" -e "$key")
					current=$(jsonfilter -s "$new" -e "$key")
				fi
				[ -n "$previous" ] && [ -n "$current" ] || fail "Missing $name during $label"
				changed=false
				[ "$previous" = "$current" ] || changed=true
				[ "$changed" = "$force" ] || fail "Unexpected PID change for $name during $label"
			done
			"$service" install_check && nslookup localhost. 127.0.0.1:5053 >/dev/null &&
				nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "DNS health after $label"
		done
	fi
	budget_start
	"$service" stop || fail 'Profile stop'
	budget_end "stop-$mode" "$stop_limit"
done
if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then
	# Reproduce a 1.0.1 workdir after the managed binary moves to 1.0.3.
	# Exercise the real serializer with a non-template TLS port.
	yaml=/etc/AdGuardHome/AdGuardHome.yaml
	awk '
		/^tls:$/ { tls=1; print; next }
		tls && /^  [a-z_]+:/ { lines[$1]=$0; next }
		tls {
			tls=0
			lines["port_https:"]="  port_https: 10443"
			n=split("enabled server_name force_https port_https port_dns_over_tls port_dns_over_quic port_dnscrypt dnscrypt_config_file certificate_chain private_key certificate_path private_key_path strict_sni_check", order, " ")
			for (i=1;i<=n;i++) print lines[order[i] ":"]
		}
		{ print }
	' "$yaml" >/test/legacy
	cat /test/legacy >"$yaml"
	"$service" start && "$service" install_check || fail 'Custom TLS startup'
	! cmp -s /test/legacy "$yaml" && grep -Fqx '  port_https: 10443' "$yaml" ||
		fail 'TLS fixture did not trigger reordering'
	initial_core=$(core_pid)
	apply_luci_settings false
	[ "$(core_pid)" = "$initial_core" ] && [ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
		[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] || fail 'TLS reorder restarted the core'
	sed -i 's/^  port_https: 10443$/  port_https: 10444/' "$yaml"
	chown 853:853 "$yaml"
	apply_luci_settings false
	[ "$(core_pid)" != "$initial_core" ] && [ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
		[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = true ] && grep -Fqx '  port_https: 10444' "$yaml" ||
		fail 'Real TLS change was ignored'
	"$service" stop || fail 'Custom TLS stop'
fi
if [ "${AGH_PROFILE_DNS:-0}" = 1 ]; then echo 'PROFILE_OK ram,dnsmasq'; else echo 'PROFILE_OK local,ram'; fi

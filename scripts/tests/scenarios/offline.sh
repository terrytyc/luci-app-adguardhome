#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced by the isolated driver with no access to external networks.
base=/etc/luci-app-adguardhome-core
run=/var/run/luci-app-adguardhome-core
bin=/usr/libexec/agh-manager/AdGuardHome
share=/usr/share/luci-app-adguardhome
op=/etc/init.d/AdGuardHome
[ "$(sh "$share/core-manager.sh" version)" = 1.0.3 ] &&
	[ "$(uci get aghmanager.config.enabled)" = 0 ] && ! core_pid || fail 'First install state'
sha256sum "$bin" "$base/active" /etc/AdGuardHome/AdGuardHome.yaml >/test/offline.hash
old_inode=$(ls -i "$bin" | awk '{print $1}')
sh /test/offline/install.sh >>/tmp/apk.log 2>&1 &&
	[ "$old_inode" = "$(ls -i "$bin" | awk '{print $1}')" ] &&
	sha256sum -c /test/offline.hash || fail 'Repeat install overwrote managed state'
# A corrupted local archive must fail the manager's own check as well.
mkdir -m 0700 /test/rejected
bad=/test/offline/AdGuardHome_linux_amd64.tar.gz
printf X |dd of="$bad" conv=notrunc bs=1 count=1 2>/dev/null
if sh "$share/core-release.sh" offline v1.0.3 /test/rejected "$bad" || [ -e /test/rejected/AdGuardHome ]; then
	fail 'Modified local core was accepted'
fi
# Simulate the automatic checker holding its worker lock during a single click.
exec 7>>"$run/worker.lock"
flock -xn 7 || fail 'busy fixture'
reply=$(ubus -S call luci.adguardhome core_action '{"action":"auto_off","version":""}')
token=$(jsonfilter -s "$reply" -e '@.token')
for n in 1 2 3 4; do
	state=$(ubus -S call luci.adguardhome get_core_state)
	[ "$(jsonfilter -s "$state" -e '@.busy')" = true ] || break
	sleep 1
done
exec 7>&-
[ "${#token}" = 32 ] && [ "$(jsonfilter -s "$state" -e '@.token')" = "$token" ] &&
	[ "$(jsonfilter -s "$state" -e '@.result')" = busy ] && [ ! -e "$base/no-auto" ] ||
	fail "Busy worker returned unrelated result $state"
sh "$share/core-manager.sh" auto_off || fail 'CLI operation after contention failed'
state=$(ubus -S call luci.adguardhome get_core_state)
[ "$(jsonfilter -s "$state" -e '@.result')" = ok ] &&
	[ "$(jsonfilter -s "$state" -e '@.auto_check')" = false ] ||
	fail 'Rejected operation shadowed a newer CLI result'
# A reused PID with the same start tick still does not own the worker lock.
sleep 15 &
other=$!
tick=$(awk '{print $22}' "/proc/$other/stat")
printf '%s install switching - - %s stale\n' "$other" "$tick" >"$run/state"
state=$(ubus -S call luci.adguardhome get_core_state)
kill "$other"
wait "$other" 2>/dev/null || :
[ "$(jsonfilter -s "$state" -e '@.busy')" = false ] &&
	[ "$(jsonfilter -s "$state" -e '@.result')" = interrupted ] ||
	fail 'Reused PID held the UI in a busy state'
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.redirect=none
uci commit aghmanager
"$op" start && "$op" install_check && nslookup localhost. 127.0.0.1:53335 >/dev/null || fail 'Offline DNS'
before=$(core_pid)
apply_luci_settings false
[ "$(core_pid)" = "$before" ] && [ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] ||
	fail 'First offline Apply restarted the new core'
"$op" stop || fail 'Offline stop'
echo 'OFFLINE_OK no-network signature idempotence stale-worker first-apply dns'

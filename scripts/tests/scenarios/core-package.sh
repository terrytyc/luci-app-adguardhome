#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced by target-apk.integration.sh inside the private OpenWrt root.
coordinator=/etc/init.d/AdGuardHome
ram=/tmp/luci-app-adguardhome-memory
work="$ram/work"
live="$work/data/upgrade-sentinel"
disk=/etc/AdGuardHome/data/upgrade-sentinel
yaml=/etc/AdGuardHome/AdGuardHome.yaml

reinstall() {
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no fix --reinstall "$@" >/tmp/core.log 2>&1
}

require_success() {
	reinstall "$@" || fail "APK failed to reinstall $*"
	# Some APK versions return zero even if post-commit failed.
	if grep -Eq '^ERROR:|exited with error' /tmp/core.log; then
		fail "APK script failure while reinstalling $*"
	fi
	grep -q 'Reinstalling ' /tmp/core.log || fail 'APK did not reinstall a package'
}

writer() {
	IFS='|' read -r process rest </var/run/luci-app-adguardhome/querylog-runtime
	printf '%s\n' "$process"
}

check_running() {
	"$coordinator" install_check || fail "Installation check after $1"
	[ -s "$ram/state" ] && [ ! -e "$ram/mount-mismatch" ] &&
		[ ! "$work/data" -ef /etc/AdGuardHome/data ] || fail "RAM mismatch after $1"
	instance=$(writer)
	pid=${instance%%:*}
	[ "/proc/$pid/exe" -ef /usr/bin/AdGuardHome ] &&
		tr '\0' '\n' <"/proc/$pid/cmdline" | grep -Fxq "$work" ||
		fail "The supervised writer is not using RAM after $1"
	[ "$(sha256sum "$yaml")" = "$saved_yaml" ] || fail "YAML drift after $1"
	uci -q get 'dhcp.@dnsmasq[0].server' | grep -Fq '127.0.0.1#53335' ||
		fail "Lost DNS takeover after $1"
	nslookup localhost. 127.0.0.1:5053 >/dev/null &&
		nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "DNS failed after $1"
}

uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set adguardhome.config.enabled=1
uci set adguardhome.luci.run_from_memory=1
uci set adguardhome.luci.memory_writeback_interval=120
uci set adguardhome.luci.redirect=dnsmasq-upstream
uci commit adguardhome
"$coordinator" start || fail 'Initial RAM startup'
saved_yaml=$(sha256sum "$yaml")
check_running startup
echo initial >"$live"
chown 853:853 "$live"
original=$(writer)
exec 173<"$work/data"
require_success luci-i18n-adguardhome-zh-cn
[ "$original" = "$(writer)" ] && [ ! -e "$disk" ] ||
	fail 'Locale-only transaction stopped or checkpointed RAM'
require_success luci-app-adguardhome
check_running plugin
logread | grep -F 'Verified stopped RAM checkpoint from package upgrade' >/dev/null ||
	fail 'Unchanged stopped checkpoint was copied twice'
[ /proc/self/fd/173 -ef "$work/data" ] && [ "$(cat "$disk")" = initial ] ||
	fail 'Plugin-only reinstall lost the RAM handoff'
exec 173<&-
echo 'ok - locale preserved the writer and main package reused the RAM directory'

# An unsafe RAM file must abort APK before the official post-upgrade
# starts a second generation on disk. The original files must survive.
ln -s /dev/null "$work/data/unsafe-test"
if reinstall adguardhome; then fail 'Unsafe RAM retirement did not abort APK'; fi
grep -q 'Core update blocked' /tmp/core.log && [ -f "$ram/state" ] &&
	[ "$(cat "$live")" = initial ] || fail 'Failed retirement lost the RAM generation'
rm "$work/data/unsafe-test"
"$coordinator" start || fail 'Recovery from rejected transaction'
check_running recovery
echo 'ok - failed RAM retirement blocked core replacement and retained recoverable data'

for mode in standalone batch; do
	echo "$mode" >"$live"
	[ "$(cat "$disk")" != "$mode" ] || fail 'Test edit was not confined to RAM'
	if [ "$mode" = standalone ]; then
		require_success adguardhome
	else
		require_success luci-i18n-adguardhome-zh-cn adguardhome
	fi
	grep -q 'Reinstalling adguardhome ' /tmp/core.log || fail 'Core was not replaced'
	check_running "$mode"
	[ "$(cat "$live")" = "$mode" ] && [ "$(cat "$disk")" = "$mode" ] ||
		fail 'Missing checkpoint after official core reinstall'
	echo "ok - $mode official core transaction restored RAM, DNS and YAML"
done
"$coordinator" memory_writeback || fail 'Live write-back after core reinstall'
"$coordinator" stop || fail 'Manual stop'
logger -t agh-test manual-stop-before-reinstall
require_success luci-app-adguardhome
# A final stopped state used to hide a complete start/stop in the middle
# of the transaction. The existing procd and core both report startup.
logread | awk '
	/agh-test: manual-stop-before-reinstall/ { seen = 1; next }
	seen && /AdGuard Home coordinator start|dnsproxy: listening to/ { started = 1 }
	END { exit !(seen && !started) }
' || fail 'Plugin reinstall transiently started the manually stopped service'
if /etc/init.d/adguardhome running || [ -e "$ram" ] || uci -q get 'dhcp.@dnsmasq[0].luci_adguardhome_owner'; then
	fail 'Plugin reinstall overrode a manual stop'
fi
require_success adguardhome
if /etc/init.d/adguardhome running || [ -e "$ram" ]; then
	fail 'Official post-upgrade overrode a manual stop'
fi
[ "$(uci get adguardhome.config.enabled)" = 1 ] || fail 'Manual stop disabled autostart'
"$coordinator" network_ready || fail 'Interface callback after manual stop'
if /etc/init.d/adguardhome running; then fail 'A stale monitor undid the manual stop'; fi
peak=/var/run/luci-app-adguardhome/core-peak-kib
[ -s "$peak" ] && [ "$(cat "$peak")" -gt 0 ] || fail 'Missing prior core peak'

uci set adguardhome.luci.run_from_memory=0
uci commit adguardhome
"$coordinator" start || fail 'Local startup'
require_success adguardhome
"$coordinator" install_check && [ ! -e "$ram" ] &&
	check_storage_mode 0 &&
	[ "$(cat "$disk")" = batch ] && [ "$(sha256sum "$yaml")" = "$saved_yaml" ] &&
	nslookup localhost. 127.0.0.1:5053 >/dev/null &&
	nslookup localhost. 127.0.0.1:53335 >/dev/null || fail 'Local core replacement'
"$coordinator" stop || fail 'Local shutdown'
uci set adguardhome.luci.run_from_memory=1
uci commit adguardhome
echo 'ok - local core replacement retained data, configuration and DNS'

# Simulate a missing package after APK has selected a valid repository
# entry. Some APK versions prefetch, others fail after the pre-stop.
"$coordinator" start || fail 'Resume before unavailable package test'
check_running resume
for path in /test/adguardhome-*.apk; do mv "$path" "$path.unavailable"; done
if reinstall adguardhome; then fail 'Missing package unexpectedly succeeded'; fi
sleep 2
check_running download
[ "$(cat "$live")" = batch ] || fail 'Failed APK download lost RAM data'
echo 'CORE_PACKAGE_OK reinstall=standalone,batch stop=manual,failed handoff=plugin unrelated=locale download=failed'

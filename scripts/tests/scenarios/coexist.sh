#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced in an isolated OpenWrt install after the vendor APK has been disabled.
check_vendor() {
	apk info -e adguardhome >/dev/null && sha256sum -c /test/official.sha256 ||
		fail "Vendor package or settings changed during $1"
	if /etc/init.d/adguardhome enabled || /etc/init.d/adguardhome running; then
		fail "Vendor service active during $1"
	fi
}
check_vendor install
apk --allow-untrusted --network=no --repositories-file /dev/null \
	--repository /test/packages.adb --sync=no fix --reinstall adguardhome >/tmp/vendor.log 2>&1 ||
	fail "Vendor APK reinstall failed"
if grep -Eq "^ERROR:|exited with error" /tmp/vendor.log; then fail "Vendor hook failed"; fi
check_vendor reinstall
[ "$(uci get aghmanager.config.enabled)" = 0 ] &&
	[ "$(uci get aghmanager.config.verbose)" = 0 ] ||
	fail 'Unexpected inherited vendor settings'
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.redirect=none
uci commit aghmanager
for action in start restart; do
	/etc/init.d/AdGuardHome "$action" && /etc/init.d/AdGuardHome install_check &&
		[ "/proc/$(core_pid)/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] &&
		nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "Independent core $action"
	check_vendor "$action"
done
/etc/init.d/AdGuardHome stop || fail 'Manager stop'
check_vendor stop
echo 'COEXIST_OK vendor=preserved,disabled manager=isolated'

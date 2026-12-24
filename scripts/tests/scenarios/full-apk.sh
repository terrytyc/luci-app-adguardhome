#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced in target-apk's private OpenWrt root after a signed local install.
name=luci-app-adguardhome-manager
bin=/usr/libexec/agh-manager/AdGuardHome
active=/etc/luci-app-adguardhome-core/active
share=/usr/share/luci-app-adguardhome
yaml=/etc/AdGuardHome/AdGuardHome.yaml
op=/etc/init.d/AdGuardHome
seed() { /bin/sh "$share/core-manager.sh" seed "$share/bootstrap.tar.gz"; }
full_apk list --installed | grep -F "$name-$version-r1 x86_64 " >/dev/null ||
	fail 'Unexpected full package name, version or architecture'
[ -s /usr/lib/lua/luci/i18n/AdGuardHome-full.zh-cn.lmo ] &&
	[ ! -e /usr/lib/lua/luci/i18n/AdGuardHome.zh-cn.lmo ] &&
	[ -n "$(uci -q get luci.languages.zh_cn)" ] &&
	[ -s "$share/bootstrap.tar.gz" ] && sha256sum -c /test/core.sha256 &&
	[ "$(sh "$share/core-manager.sh" version)" = 1.0.3 ] &&
	[ "$(uci get aghmanager.config.enabled)" = 0 ] && ! core_pid ||
	fail 'Full APK missing bundled locale, trusted core or initial opt-out'

# The isolated machine has no upstream network. Hold the scheduled check's
# lock explicitly during reinstall instead of racing a real offline timeout.
sh "$share/core-manager.sh" auto_off || fail 'Unable to disable scheduled checks'
# Offline image assembly skips postinst. Reproduce the target at first boot.
rm "$bin" "$active"
rmdir "${bin%/*}"
mv "${active%/*}" /test/saved-core-metadata
"$op" boot && sha256sum -c /test/core.sha256 && ! core_pid &&
	[ "$(sh "$share/core-manager.sh" version)" = 1.0.3 ] ||
	fail 'First offline boot did not provision a disabled trusted core'
inode=$(ls -i "$bin" | awk '{print $1}')
"$op" boot && [ "$inode" = "$(ls -i "$bin" | awk '{print $1}')" ] && ! core_pid ||
	fail 'Repeated boot replaced the firmware core or enabled the service'
sh "$share/core-manager.sh" auto_off || fail 'Unable to disable checks after boot'
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.redirect=none
uci commit aghmanager
# This migrates from schema 34 with an upstream that differs from the
# shipped template. Startup must still distinguish a later real edit.
sed -i 's/114\.114\.114\.114/192.0.2.12/' "$yaml"
grep -q '192\.0\.2\.12' "$yaml" || fail 'Missing test upstream'
"$op" start && "$op" install_check && nslookup localhost. 127.0.0.1:53335 >/dev/null ||
	fail 'Bundled core failed DNS startup'
before=$(core_pid)
apply_luci_settings false
[ -n "$before" ] && [ "$(core_pid)" = "$before" ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] ||
	fail 'First ordinary Apply did not reuse the bundled core'
sed -i 's/192\.0\.2\.12/192.0.2.13/' "$yaml"
apply_luci_settings false
[ -n "$(core_pid)" ] && [ "$(core_pid)" != "$before" ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = true ] ||
	fail 'A real upstream edit was mistaken for startup normalization'
"$op" stop && ! core_pid || fail 'Full APK stop'

# A second add of the same file is a no-op. Remove and install it again
# to run the real package hooks against existing user data and a trusted core.
uci set aghmanager.config.enabled=0
uci set aghmanager.config.verbose=1
uci commit aghmanager
echo '# retained custom YAML' >>"$yaml"
inode=$(ls -i "$bin" | awk '{print $1}')
sha256sum "$bin" "$active" "$yaml" >/test/installed.sha256
full_apk del "$name" >/tmp/reinstall.log 2>&1 &&
	[ ! -e "$share/bootstrap.tar.gz" ] || fail 'Failed to remove full APK before reinstall'
exec 7>>/var/run/luci-app-adguardhome-core/worker.lock
flock -xn 7 || fail 'Could not simulate concurrent scheduled check'
full_apk add /tmp/upload.apk 7>&- >>/tmp/reinstall.log 2>&1 || fail 'Trusted core blocked by scheduled checker'
exec 7>&-
if grep -Eq 'exited with error|^ERROR:' /tmp/reinstall.log; then fail 'Full APK reinstall hook failed'; fi
[ -n "$(uci -q get luci.languages.zh_cn)" ] &&
	[ "$(uci get aghmanager.config.verbose)" = 1 ] &&
	[ "$(uci get aghmanager.config.enabled)" = 0 ] && ! core_pid &&
	[ "$(ls -i "$bin" | awk '{print $1}')" = "$inode" ] &&
	sha256sum -c /test/installed.sha256 && "$op" install_check ||
	fail 'Reinstall replaced the managed core or user settings'

# Simulate an interruption between binary publication and receipt creation.
# Only a missing receipt and a byte-identical verified binary can be adopted.
rm "$active"
seed && sha256sum -c /test/installed.sha256 || fail 'Missing receipt not repaired'
printf 'invalid\n' >"$active"
if seed || [ "$(cat "$active")" != invalid ]; then fail 'Replaced invalid receipt'; fi
rm "$active"
mv "$bin" /test/trusted
printf '#!/bin/sh\ntouch /test/executed\n' >"$bin"
chmod 0755 "$bin"
sha256sum "$bin" >/test/unknown.sha256
if seed || [ -e /test/executed ] || [ -e "$active" ]; then fail 'Accepted or ran unknown core'; fi
sha256sum -c /test/unknown.sha256 || fail 'Overwrote unknown core'
mv /test/trusted "$bin"
seed && sha256sum -c /test/installed.sha256 && "$op" install_check || fail 'Recovery failed'
echo 'FULL_APK_OK signed upload, bundled locale, offline DNS, first apply, reinstall, receipt recovery, unknown core refusal'

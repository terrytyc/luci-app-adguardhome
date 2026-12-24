#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced by target-apk.integration.sh inside the private OpenWrt root.
coordinator=/etc/init.d/AdGuardHome
ram=/tmp/luci-app-adguardhome-memory
live="$ram/work/data"
disk=/etc/AdGuardHome/data
yaml=/etc/AdGuardHome/AdGuardHome.yaml

writer() {
	IFS='|' read -r process rest </var/run/luci-app-adguardhome/querylog-runtime
	printf '%s\n' "$process"
}

check_dns() {
	uci -q get 'dhcp.@dnsmasq[0].server' | grep -Fq '127.0.0.1#53335' &&
		nslookup localhost. 127.0.0.1:5053 >/dev/null &&
		nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "DNS failed after $1"
}

edit_statistics() {
	sed "/^statistics:$/,+1s|dir_path: \"\"|$1|" /test/known-good >"$yaml.candidate"
	grep -Fqx "  $1" "$yaml.candidate" || fail 'Missing statistics fixture'
	chmod 0600 "$yaml.candidate"
	chown 853:853 "$yaml.candidate"
	mv "$yaml.candidate" "$yaml"
}

uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set aghmanager.config.enabled=1
# Preserve an unrelated, user-managed jail entry across RAM and local modes.
echo user >/etc/agh-fixture
uci add_list aghmanager.config.jail_mount=/etc/agh-fixture
uci set aghmanager.luci.run_from_memory=1
uci set aghmanager.luci.memory_writeback_interval=120
uci set aghmanager.luci.redirect=dnsmasq-upstream
uci commit aghmanager
"$coordinator" start || fail 'Initial RAM startup'
"$coordinator" install_check || fail 'Initial RAM verification'
original=$(writer)
pid=${original%%:*}
[ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] && [ -s "$ram/state" ] &&
	[ -s "$live/stats.db" ] && [ ! "$live" -ef "$disk" ] || fail 'Missing live RAM database'
check_dns startup
# Inspect the actual writer's namespace. No bind on the host can provide
# this guarantee without also interfering with write-back.
awk -v disk="$disk" '$5 == disk && $6 ~ /^ro(,|$)/ { found=1 } END { exit !found }' \
	"/proc/$pid/mountinfo" && ! grep -Fq " $disk " /proc/self/mountinfo &&
	[ "$(uci get aghmanager.luci.managed_jail_mount)" = "$disk" ] ||
	fail 'Persistent data is not private and read-only inside the RAM jail'
cp -p "$yaml" /test/known-good
"$coordinator" memory_writeback || fail 'Initial RAM checkpoint'
[ -s "$disk/stats.db" ] || fail 'Missing checkpoint database'
checkpoint=$(sha256sum "$disk/stats.db")
echo fresh >"$live/ram-only"
echo retained >"$disk/disk-only"
chown 853:853 "$live/ram-only" "$disk/disk-only"

# A file can be readable by uid 853 but fail the stopped-copy and startup
# checks. Reject the transition while the original writer still serves DNS.
echo retained >"$live/manual"
chmod 0644 "$live/manual"
for action in reload stop shutdown; do
	if "$coordinator" "$action" >/tmp/ram-paths.log 2>&1; then
		fail "$action accepted foreign RAM data"
	fi
	grep -Fq 'check RAM data ownership' /tmp/ram-paths.log ||
		fail "Missing RAM preflight on $action"
	[ "$(writer)" = "$original" ] && [ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] &&
		[ -O "$live/manual" ] && [ "$(cat "$live/manual")" = retained ] &&
		[ ! -e "$disk/manual" ] && [ "$(sha256sum "$disk/stats.db")" = "$checkpoint" ] ||
		fail "$action changed the writer, ownership or disk data"
	check_dns "$action with foreign RAM data"
done
# Group ownership is significant even if uid 853 has read and write access.
chown 853:0 "$live/manual"
snapshot=$(ubus -S call luci.adguardhome get_settings)
for change in force local; do
	case "$change" in
		force) request=$(printf '%s\n' "$snapshot" | sed 's/}$/,"force_restart":true}/') ;;
		local) request=$(printf '%s\n' "$snapshot" | sed 's/"run_from_memory":true/"run_from_memory":false/') ;;
	esac
	[ "$request" != "$snapshot" ] || fail "Missing $change settings fixture"
	token=$(ubus call luci.adguardhome set_settings "$request" | jsonfilter -e '@.token')
	[ "${#token}" = 32 ] || fail "Missing $change job"
	for attempt in 1 2 3 4 5; do
		result=$(ubus call luci.adguardhome get_settings_update "{\"token\":\"$token\"}")
		[ "$(jsonfilter -s "$result" -e '@.state')" != done ] || break
		sleep 1
	done
	[ "$(jsonfilter -s "$result" -e '@.state')" = done ] &&
		[ "$(jsonfilter -s "$result" -e '@.ok')" = false ] &&
		[ "$(ubus -S call luci.adguardhome get_settings)" = "$snapshot" ] &&
		[ "$(ls -ln "$live/manual" | awk '{print $3 ":" $4}')" = 853:0 ] &&
		[ "$(writer)" = "$original" ] && [ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] ||
		fail "$change did not preserve the original RAM configuration and writer"
	check_dns "$change with wrong RAM group"
done
chown 853:853 "$live/manual"

# Simulate an external edit while the RAM writer is still serving DNS.
# Neither a direct path nor a YAML merge may authorize copying or pruning.
for field in "dir_path: $disk" "<<: {dir_path: $disk}"; do
	edit_statistics "$field"
	edited=$(sha256sum "$yaml")
	for action in reload memory_writeback install_check stop; do
		if "$coordinator" "$action" >/tmp/ram-paths.log 2>&1; then
			fail "$action accepted $field"
		fi
		if [ "$action" = install_check ]; then
			grep -Fq 'unverified RAM data paths' /tmp/ram-paths.log ||
				fail "Unexpected verification failure for $field"
		fi
		[ "$(writer)" = "$original" ] && [ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] &&
			[ -s "$ram/state" ] &&
			[ "$(sha256sum "$yaml")" = "$edited" ] &&
			[ "$(sha256sum "$disk/stats.db")" = "$checkpoint" ] &&
			[ "$(cat "$live/ram-only")" = fresh ] && [ ! -e "$disk/ram-only" ] &&
			[ "$(cat "$disk/disk-only")" = retained ] ||
			fail "$action disturbed live or persistent state for $field"
	done
	check_dns "$field"
done
cp -p /test/known-good "$yaml.candidate"
mv "$yaml.candidate" "$yaml"
"$coordinator" memory_writeback && [ "$(cat "$disk/ram-only")" = fresh ] ||
	fail 'Restoring the YAML did not unlock RAM write-back'
# The internal service must not allow an uncoordinated default disk restart.
checkpoint=$(sha256sum "$disk/stats.db" "$disk/sessions.db")
if /usr/share/luci-app-adguardhome/aghmanager restart; then fail 'Internal restart bypassed coordinator'; fi
[ "$(writer)" = "$original" ] && [ "$(sha256sum "$disk/stats.db" "$disk/sessions.db")" = "$checkpoint" ] ||
	fail 'An internal restart changed the RAM writer or disk databases'
"$coordinator" restart && "$coordinator" install_check || fail 'Coordinated restart'
check_dns 'coordinated recovery'
"$coordinator" stop && [ ! -e "$ram" ] || fail 'Stop after YAML recovery'
[ "$(uci get aghmanager.config.jail_mount)" = /etc/agh-fixture ] &&
	! uci -q get aghmanager.luci.managed_jail_mount ||
	fail 'RAM guard survived retirement or removed a user mount'
echo 'ok - conflicting hot edits preserved the RAM writer, DNS and both data trees'

# An already present, user-owned read-only path is not ours to remove.
uci add_list "aghmanager.config.jail_mount=$disk"
uci commit aghmanager
"$coordinator" start && "$coordinator" install_check || fail 'Existing read-only jail entry'
pid=$(core_pid)
snapshot=$(ubus -S call luci.adguardhome get_settings)
local_request=$(printf '%s\n' "$snapshot" | sed 's/"run_from_memory":true/"run_from_memory":false/')
reply=$(ubus -S call luci.adguardhome set_settings "$local_request")
printf '%s\n' "$reply" | grep -Fq 'read-only jail_mount' &&
	[ "$(core_pid)" = "$pid" ] && [ "$(ubus -S call luci.adguardhome get_settings)" = "$snapshot" ] ||
	fail 'Local mode with user read-only data should be refused without stopping RAM'
check_dns 'local mode refusal'
"$coordinator" stop &&
	[ "$(uci get aghmanager.config.jail_mount)" = "/etc/agh-fixture $disk" ] ||
	fail 'Removed a user-owned jail mount'
uci del_list "aghmanager.config.jail_mount=$disk"
uci commit aghmanager

# The handoff comparison must see bytes beyond NUL and the 64 KiB boundary.
compare() { ucode /usr/share/luci-app-adguardhome/ram-runtime.uc same /tmp/check; }
mkdir -p "$ram/work/data" /tmp/check/data
dd if=/dev/zero of="$ram/work/data/blob" bs=65536 count=1 2>/dev/null
printf '\0a' >>"$ram/work/data/blob"
cp "$ram/work/data/blob" /tmp/check/data/blob
chown -R 853:853 "$ram" /tmp/check
compare || fail 'Identical binary files were rejected'
printf 'b' | dd of=/tmp/check/data/blob bs=1 seek=65537 conv=notrunc 2>/dev/null
if compare; then fail 'Same-size binary drift escaped the checkpoint comparison'; fi
cp "$ram/work/data/blob" /tmp/check/data/blob
touch /tmp/check/data/extra
if compare; then fail 'Unmatched destination was accepted'; fi
rm -r "$ram" /tmp/check

# With no prior stats.db, a misclassified merge would put the new file
# only on disk and stopped RAM pruning would then delete it.
mv "$disk/stats.db" /test/previous-stats.db
edit_statistics "<<: {dir_path: $disk}"
"$coordinator" start && "$coordinator" install_check || fail 'Local fallback on cold start'
[ ! -e "$ram" ] && [ "$(uci get aghmanager.luci.run_from_memory)" = 1 ] &&
	grep -Fqx "  dir_path: $disk" "$yaml" && [ -s "$disk/stats.db" ] ||
	fail 'Expected normalized statistics path and a new local database'
check_dns 'cold fallback'
# The merged mapping has been expanded by the core. Once those bytes
# have a trusted baseline, another Apply must preserve the local writer.
apply_luci_settings false
fallback=$(writer)
apply_luci_settings false
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] &&
	[ "$(writer)" = "$fallback" ] && [ ! -e "$ram" ] || fail 'Repeated local fallback restart'
uci set aghmanager.config.verbose=1
"$coordinator" stop && [ -s "$disk/stats.db" ] || fail 'Lost local database on stop'
[ -n "$(uci changes aghmanager)" ] || fail 'Stop consumed pending edits'
uci revert aghmanager

# Preserve a healthy local fallback only while RAM is still unavailable.
cp -p /test/known-good "$yaml"
mount -t tmpfs -o remount,size=6m tmpfs /tmp
"$coordinator" start && "$coordinator" install_check && [ ! -e "$ram" ] || fail 'Low RAM fallback'
fallback=$(writer)
apply_luci_settings false
[ "$(writer)" = "$fallback" ] && [ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] ||
	fail 'Low RAM restarted a healthy local writer'
mount -t tmpfs -o remount,size=128m tmpfs /tmp
apply_luci_settings false
[ "$(writer)" != "$fallback" ] && [ -s "$ram/state" ] && "$coordinator" install_check ||
	fail 'RAM mode not retried after capacity recovered'
check_dns 'RAM restored'
# A CLI mode switch has already been committed when the transfer fails.
# Leave the request intact, run only the retained generation and retry
# the switch once the backing store accepts writes again.
echo retained >"$live/late-write"
chown 853:853 "$live/late-write"
uci set aghmanager.luci.run_from_memory=0
uci commit aghmanager
mv /usr/bin/rsync /usr/bin/rsync.real
printf '#!/bin/sh\nexit 1\n' >/usr/bin/rsync
chmod 0755 /usr/bin/rsync
rc=0
"$coordinator" restart >/tmp/ram-switch.log 2>&1 || rc=$?
mv /usr/bin/rsync.real /usr/bin/rsync
[ "$rc" != 0 ] && [ -s "$ram/state" ] && [ ! -e "$disk/late-write" ] &&
	[ "$(uci get aghmanager.luci.run_from_memory)" = 0 ] &&
	grep -Fq 'write-back, pruning or sync failed' /tmp/ram-switch.log &&
	"$coordinator" install_check || fail 'Late RAM failure did not restore the verified writer'
check_dns 'failed CLI storage switch'
"$coordinator" restart && "$coordinator" install_check && [ ! -e "$ram" ] &&
	[ "$(cat "$disk/late-write")" = retained ] || fail 'Unable to retry the requested local mode'
check_dns 'CLI switch retry'
"$coordinator" stop || fail 'Final local stop'
echo 'RAM_PATHS_OK hot=explicit,merge cold=local writeback=protected,recovered'

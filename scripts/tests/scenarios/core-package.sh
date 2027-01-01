#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced by target-apk.integration.sh inside the private OpenWrt root.
coordinator=/etc/init.d/AdGuardHome
ram=/tmp/luci-app-adguardhome-memory
work="$ram/work"
live="$work/data/upgrade-sentinel"
disk=/etc/AdGuardHome/data/upgrade-sentinel
yaml=/etc/AdGuardHome/AdGuardHome.yaml
bin=/usr/libexec/agh-manager/AdGuardHome
base=/etc/luci-app-adguardhome-core
run=/var/run/luci-app-adguardhome-core
release=/usr/share/luci-app-adguardhome/core-release.sh
cmd=/usr/share/luci-app-adguardhome/core-manager.sh
cron=/usr/share/luci-app-adguardhome/core-cron.sh
tab=/etc/crontabs/root
getstate() { ubus -S call luci.adguardhome get_core_state; }
op() {
	local expected="$2" reply submitted n=0
	reply=$(ubus -S call luci.adguardhome core_action "{\"action\":\"$1\",\"version\":\"${3:-}\",\"update_time\":\"${4:-}\"}")
	echo "$reply" | grep -q '"accepted":true' || fail "Rejected $1: $reply"
	submitted=$(jsonfilter -s "$reply" -e '@.token')
	while :; do
		state=$(getstate) || fail 'Cannot read manager state'
		echo "$state" | grep -q '"busy":false' && break
		n=$((n+1))
		[ "$n" -lt 60 ] || fail "Stalled operation $1: $state"
		sleep 1
	done
	[ -n "$submitted" ] && [ "$(jsonfilter -s "$state" -e '@.token')" = "$submitted" ] &&
		echo "$state" | grep -q "\"result\":\"$expected\"" &&
		echo "$state" | grep -q "\"action\":\"$1\"" || fail "$1 expected $expected, got $state"
}
unchanged_yaml() {
	local token reply i=0 initial
	exec 182<"$yaml"
	initial=$(core_pid || :)
	# Reuse the browser's revision, not just the digest of file contents.
	reply=$(ubus -S call luci.adguardhome get_yaml | ucode -e '
		let y = json(require("fs").stdin.read("all"));
		print(sprintf("%J", {content:y.content, sha256:y.sha256}));' 2>/dev/null) ||
		fail "Cannot load YAML for $1"
	token=$(ubus -S call luci.adguardhome set_yaml "$reply" | jsonfilter -e '@.token')
	[ -n "$token" ] || fail "YAML rejected for $1"
	while :; do
		reply=$(ubus -S call luci.adguardhome get_yaml_update "{\"token\":\"$token\"}")
		[ "$(jsonfilter -s "$reply" -e '@.state')" != done ] || break
		i=$((i+1)); [ "$i" -lt 24 ] || fail "YAML timed out for $1"
		sleep 1
	done
	[ "$(jsonfilter -s "$reply" -e '@.ok')" = true ] &&
		[ "$(jsonfilter -s "$reply" -e '@.restarted')" = false ] &&
		[ /proc/self/fd/182 -ef "$yaml" ] &&
		[ "$initial" = "$(core_pid || :)" ] || fail "Unchanged YAML $1: $reply"
	exec 182<&-
	echo "ok - unchanged YAML preserved the file and writer ($1)"
}

scheduled() {
	local now mins receipt manager="${2:-$cmd}"
	# Exercise a window that is already open. Do not race the real crond
	# at the minute boundary while this test invokes the worker by hand.
	set -- "$1" $(date '+%H %M')
	mins=$(( ((1$2-100)*60 + 1$3-100 + 1440-5) % 1440 ))
	now=$(printf '%02d:%02d' "$((mins/60))" "$((mins%60))")
	op "$1" ok '' "$now"
	receipt=$(jsonfilter -s "$state" -e '@.token')
	[ "$(jsonfilter -s "$state" -e '@.update_time')" = "$now" ] || fail 'Clock preference lost'
	# Simulate a new day without changing the shared machine clock.
	rm -f "$run/scheduled"
	sh "$manager" scheduled || fail "Scheduled $1 failed"
	state=$(getstate)
	[ "$(jsonfilter -s "$state" -e '@.saved_schedule_token')" = "$receipt" ] ||
		fail 'Scheduled worker displaced the successful schedule receipt'
	[ -s "$run/scheduled" ] || fail "Scheduled $1 did not complete"
}

grep -Fq "0,20,40 4 * * * /bin/sh $cmd scheduled" "$tab" || fail 'No default schedule'
echo '15 6 * * * /bin/true # unrelated' >>"$tab"
sh "$cron" install && sh "$cron" install &&
	[ "$(grep -Fc "$cmd scheduled" "$tab")" = 1 ] || fail 'Duplicate schedule'
sh "$cron" remove && grep -q '# unrelated$' "$tab" &&
	! grep -Fq "$cmd scheduled" "$tab" || fail 'Crontab removal corrupted other entries'
sh "$cron" install || fail 'Schedule restore'
# Only the release transport is replaced. Exercise the actual two binaries,
# manager, RPC, trust receipts, service, RAM writer and DNS integration.
mv "$bin" /test/release-1.0.3
mv /test/oldcore /test/release-1.0.1
[ ! -e /test/held-yaml ] || { [ ! -e "$yaml" ] && mv /test/held-yaml "$yaml" || fail "First install wrote a YAML"; }
rm "$base/active"
cat >"$release" <<'STUB'
#!/bin/sh
tag=$(cat /test/tag)
if [ "$tag" = error ]; then echo network >&2; exit 1; fi
if [ "$1" = stage ]; then
	[ "$2" = "v$tag" ] || { echo stale >&2; exit 1; }
	cp "/test/release-$tag" "$3/AdGuardHome" && chmod 0755 "$3/AdGuardHome" || exit 1
fi
echo "v$tag"
STUB
cp "$release" /test/staged-release
op auto_off ok
if grep -Fq "$cmd scheduled" "$tab"; then fail 'Schedule left on after opt-out'; fi
echo 1.0.1 >/test/tag
scheduled auto_update
[ ! -f "$bin" ] && ! core_pid || fail 'Scheduled check installed a missing core'
op auto_off ok
op check ok
echo "$state" | grep -q '"available":true' || fail 'No first install available'
op install stale 1.0.0
printf '#!/bin/sh\ntouch /test/unknown-executed\n' >"$bin"
chmod 0755 "$bin"
op install unmanaged 1.0.1
[ ! -e /test/unknown-executed ] || fail 'Untrusted binary executed'
rm "$bin"
mv "$yaml" /test/held-yaml
op install ok 1.0.1
[ "$(uci get aghmanager.config.enabled)" = 0 ] && ! core_pid &&
	echo "$state" | grep -q '"installed":"1.0.1"' || fail 'Fresh install started or untrusted'
[ ! -e /test/held-yaml ] || { [ ! -e "$yaml" ] && mv /test/held-yaml "$yaml" || fail "First install wrote a YAML"; }
rm "$base/active"
op install ok 1.0.1
[ -s "$base/active" ] || fail 'Identical verified file was not adopted'
echo 'ok - empty install, duplicate, untrusted and stale release handling'

echo 1.0.3 >/test/tag
scheduled auto_on
grep -q ' 1.0.1$' "$base/active" && ! core_pid || fail 'Check-only installed a core'
scheduled auto_update
grep -q ' 1.0.3$' "$base/active" && ! core_pid || fail 'Automatic upgrade started a disabled service'
op rollback ok 1.0.1
scheduled auto_update
grep -q ' 1.0.1$' "$base/active" && ! core_pid && [ "$(cat "$base/hold")" = 1.0.3 ] ||
	fail 'Rollback not respected by schedule'
op auto_off ok
echo 'ok - scheduled check, install, rollback protection with service disabled'

# The workdir and snapshot share a small disk. A snapshot by itself fits,
# but the preceding RAM checkpoint would consume the space it needs.
anchor=/usr/share/luci-app-adguardhome/core-snapshot.uc
mkdir /test/volume /test/ram
size=$(wc -c <"$bin")
mount -t tmpfs -o "size=$((size + 20 * 1048576))" tmpfs /test/volume
mkdir -p /test/volume/snapshot /test/volume/work/data
mount -o bind /test/volume/snapshot "$base"
for i in 1 2 3 4 5 6 7 8; do
	dd if=/dev/zero of="/test/ram/$i" bs=1 seek=1048575 count=1 2>/dev/null
done
if ucode "$anchor" space /test/ram /test/volume/work install; then
	fail 'Checkpoint and snapshot both spent the same free space'
fi
ucode "$anchor" space /test/ram /etc/AdGuardHome install ||
	fail 'Separate checkpoint and snapshot volumes were combined'
umount "$base"

# Keep the upper filesystem and change lookup order across real remounts.
# Substitute only the boot field, since the test shares the host kernel.
prior_boot() {
	local rest="${1#*:}"
	echo "${1%%:*}:prior-boot:${rest#*:}"
}
merged=/test/anchor
mkdir "$merged" /test/volume/upper /test/volume/scratch
mkdir -p /test/lower/first /test/lower/second /test/lower/data
layers=lowerdir=/test/lower,upperdir=/test/volume/upper,workdir=/test/volume/scratch,xino=off
mount -t overlay -o "$layers" overlay "$merged"
receipt=$(ucode "$anchor" anchor "$merged")
umount "$merged"
mount -t overlay -o "$layers" overlay "$merged"
ls -d "$merged/first/." "$merged/second/." >/dev/null
ucode "$anchor" anchor "$merged" "$(prior_boot "$receipt")" >/dev/null ||
	fail 'OverlayFS rejected the original data after remount'
token="$merged/data/.agh-core-generation"
mv "$token" "$token.orig"
cp -p "$token.orig" "$token"
if ucode "$anchor" anchor "$merged" "$(prior_boot "$receipt")" >/dev/null; then
	fail 'OverlayFS accepted a copied storage marker'
fi
umount "$merged"
umount /test/volume
echo 'ok - remounted OverlayFS retained the data identity and rejected a copy'

# A staged release may pass its empty smoke test but reject this user's YAML.
# Validate the candidate as the service account without enabling it.
cat >/test/release-1.0.4 <<'BROKEN'
#!/bin/sh
[ "$1" = --version ] || exit 1
echo 'AdGuard Home, version v1.0.4'
BROKEN
echo 1.0.4 >/test/tag
op check ok
op install recovered 1.0.4
! core_pid && grep -q ' 1.0.1$' "$base/active" && [ ! -e "$base/transaction" ] ||
	fail 'Disabled update did not restore the stopped, compatible binary'
echo 'ok - disabled update rejected an incompatible user configuration'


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
	[ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] &&
		tr '\0' '\n' <"/proc/$pid/cmdline" | grep -Fxq "$work" ||
		fail "The supervised writer is not using RAM after $1"
	[ "$(sha256sum "$yaml")" = "$saved_yaml" ] || fail "YAML drift after $1"
	uci -q get 'dhcp.@dnsmasq[0].server' | grep -Fq '127.0.0.1#53335' ||
		fail "Lost DNS takeover after $1"
	nslookup localhost. 127.0.0.1:5053 >/dev/null &&
		nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "DNS failed after $1"
}

# procd's service list may already contain the new environment while
# the old shell still holds a deleted script. Check the actual process.
monitor_pair() {
	local name pid script fd found
	for name in monitor querylog_monitor; do
		pid=$(ubus -S call service list '{"name":"AdGuardHome"}' |
			jsonfilter -e "@.AdGuardHome.instances.$name.pid") || return 1
		[ -n "$pid" ] && [ -d "/proc/$pid" ] || return 1
		script=/usr/share/luci-app-adguardhome/monitor.sh
		[ "$name" = monitor ] || script=/usr/share/luci-app-adguardhome/querylog-monitor.sh
		tr '\0' '\n' <"/proc/$pid/cmdline" | grep -Fx "$1" >/dev/null || return 1
		found=0
		for fd in /proc/"$pid"/fd/*; do
			if [ "$fd" -ef "$script" ]; then found=1; break; fi
		done
		[ "$found" = 1 ] || return 1
		echo "$pid"
	done
}

# Simulate the previous build on the first registration, then let real
# APK reinstall the tested version file and both scripts in place.
release_file=/usr/share/luci-app-adguardhome/version
release_id=$(cat "$release_file")
prior_id=4.0.4
[ "$prior_id" != "$release_id" ] || fail 'Monitor test must cross a release boundary'
echo "$prior_id" >"$release_file"
uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.run_from_memory=1
uci set aghmanager.luci.memory_writeback_interval=120
uci set aghmanager.luci.redirect=dnsmasq-upstream
uci commit aghmanager
"$coordinator" start || fail 'Initial RAM startup'
saved_yaml=$(sha256sum "$yaml")
check_running startup
prior_pair=$(monitor_pair "$prior_id") || fail 'Initial monitor scripts'
echo initial >"$live"
chown 853:853 "$live"
original=$(writer)
exec 173<"$work/data"
# An incomplete switch must not turn an unrelated APK transaction into
# an error or allow it to start, stop or recover the managed core.
[ ! -e "$base/transaction" ] || fail 'Unexpected pending transaction'
echo 'pending' >"$base/transaction"
require_success luci-i18n-adguardhome-manager-zh-cn
[ "$(cat "$base/transaction")" = pending ] || fail 'Locale consumed a core transaction'
rm "$base/transaction"
[ "$original" = "$(writer)" ] && [ ! -e "$disk" ] ||
	fail 'Locale-only transaction stopped or checkpointed RAM'
require_success luci-app-adguardhome-manager
cp /test/staged-release "$release"
check_running plugin
current_pair=$(monitor_pair "$release_id") || fail 'Monitor still holds the previous script after APK'
for old_pid in $prior_pair; do
	[ ! -d "/proc/$old_pid" ] || fail 'Old monitor survived a manager version change'
done
logread | grep -F 'Preserved the verified running core and DNS during manager upgrade' >/dev/null ||
	fail 'Compatible upgrade did not preserve the live writer'
[ /proc/self/fd/173 -ef "$work/data" ] && [ "$original" = "$(writer)" ] &&
	[ "$(cat "$live")" = initial ] && [ ! -e "$disk" ] ||
	fail 'Plugin-only reinstall stopped or checkpointed the RAM writer'
exec 173<&-
echo 'ok - locale and main package preserved the live RAM writer without disk copy'
apply_luci_settings false
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] && [ "$original" = "$(writer)" ] ||
	fail 'Plugin-only reinstall invalidated the startup fingerprint'

[ "$(monitor_pair "$release_id")" = "$current_pair" ] || fail 'Ordinary Apply replaced current monitors'
echo 'ok - hot upgrade changed both monitor scripts, ordinary Apply kept their PIDs'
unchanged_yaml ram
echo before >"$live"
echo error >/test/tag
op check network
[ "$(cat "$live")" = before ] && check_running unavailable
echo 1.0.3 >/test/tag
op check ok
uci set aghmanager.config.verbose=1
op install pending 1.0.3
uci revert aghmanager
# The earlier failed 1.0.4 and rollback are covered above. Simulate a
# machine with no hold, and exercise the actual scheduled path in RAM.
rm -f "$base/hold"
# Read state inside a service call while ash is waiting for its child.
# Only the child should have closed the manager's lock descriptors.
sed 's|^APP=.*|APP=/test/observe-service|' "$cmd" >/test/observed-manager
cat >/test/observe-service <<'SH'
#!/bin/sh
if [ "$1" = check_work_dir ]; then
	[ ! -e /proc/self/fd/9 ] && ubus -S call luci.adguardhome get_core_state >/test/during-service || exit 1
fi
exec /etc/init.d/AdGuardHome "$@"
SH
chmod 0755 /test/observe-service
scheduled auto_update /test/observed-manager
[ "$(jsonfilter -i /test/during-service -e '@.busy')" = true ] ||
	fail 'Scheduled installation reported as interrupted during a service call'
[ "$(jsonfilter -s "$state" -e '@.installed')" = 1.0.3 ] || fail "RAM auto update: $state"
sh "$cmd" scheduled && [ "$(getstate)" = "$state" ] || fail 'Duplicate same-window action'
op auto_off ok
[ "$(cat "$disk")" = before ] && [ "$(cat "$live")" = before ] &&
	echo "$state" | grep -q '"previous":"1.0.1"' || fail "No rollback or checkpoint: $state"
[ "$(cat "$base/previous/data/upgrade-sentinel")" = before ] || fail 'Stale snapshot'
# A different selected version can be refreshed. A broken snapshot or a
# changed backing volume cannot, and must be rejected before stopping RAM.
original=$(writer)
op rollback stale 1.0.0
cp -p "$base/previous/data/upgrade-sentinel" /test/clean
cp -p "$base/previous/sums" /test/sums
printf corrupt >"$base/previous/data/upgrade-sentinel"
op rollback snapshot 1.0.1
head -n 7 /test/sums >"$base/previous/sums"
op rollback snapshot 1.0.1
cp -p /test/clean "$base/previous/data/upgrade-sentinel"
cat /test/sums /test/sums >"$base/previous/sums"
op rollback snapshot 1.0.1
cp -p /test/sums "$base/previous/sums"
echo unrelated >"$base/previous/data/extra"
op rollback snapshot 1.0.1
rm "$base/previous/data/extra"
# The original writer has started, but completion of its manager was lost.
# Reconcile the healthy RAM writer in place, even before the snapshot rename.
wd=/etc/AdGuardHome
tx=$(cat /proc/sys/kernel/random/uuid)
live_id=$(cat "$base/previous/target")
[ ! -e "$work/data/.agh-core-generation" ] || fail 'RAM reused the persistent storage marker'
marker="$wd/data/.agh-core-generation"
mv "$marker" /test/marker
if ucode "$anchor" anchor "$wd" "$live_id" >/dev/null || [ -e "$marker" ]; then
	fail 'Accepted a missing marker or recreated it on verification'
fi
(umask 077; cat /proc/sys/kernel/random/uuid >"$marker")
chown 853:853 "$marker"
if ucode "$anchor" anchor "$wd" "$live_id" >/dev/null; then
	fail 'An unchanged inode with a different storage generation was accepted'
fi
op rollback snapshot 1.0.1
mv /test/marker "$marker"
[ "$(writer)" = "$original" ] && [ "$(cat "$live")" = before ] && [ ! -e "$base/transaction" ] ||
	fail 'Rejected rollback interrupted the running core or started a transaction'
echo 'ok - RPC distinguishes stale choices from unusable snapshots without stopping the RAM writer'
ucode "$anchor" anchor "$wd" "$(prior_boot "$live_id")" >/dev/null ||
	fail 'Stable volume did not survive a simulated boot'
if ucode "$anchor" anchor "$wd" "different:prior-boot:1" >/dev/null; then
	fail 'Accepted an unrelated volume from a prior boot'
fi
mv "$base/previous" "$base/pending"
echo "switching 1 1.0.1 1.0.3 $live_id $tx" >"$base/transaction"
/bin/sh "$cmd" recover && [ ! -e "$base/transaction" ] &&
	[ -s "$base/previous/target" ] && [ "$(writer)" = "$original" ] ||
	fail 'Lost active writer during interrupted transaction recovery'
old_yaml=$saved_yaml
saved_yaml=$(sha256sum "$yaml")
check_running upgraded
echo second >"$live"
touch -r "$base/previous/data/upgrade-sentinel" "$live"
op rollback ok 1.0.1
saved_yaml=$old_yaml
check_running rollback
[ "$(cat "$live")" = before ] && [ "$(cat "$base/previous/data/upgrade-sentinel")" = second ] ||
	fail 'Rollback missed a generation'
echo 'ok - live upgrade and rollback restored the matching data and YAML'
"$coordinator" stop || fail 'Manual stop'
unchanged_yaml stopped
op rollback ok 1.0.3
[ ! -e "$ram" ] && ! core_pid && [ "$(cat "$disk")" = second ] ||
	fail 'Stopped rollback started a writer or missed its snapshot'
uci set aghmanager.luci.run_from_memory=0
uci commit aghmanager
"$coordinator" start && "$coordinator" install_check || fail 'Local startup'
unchanged_yaml local
op rollback ok 1.0.1
check_storage_mode 0 && [ ! -e "$ram" ] && [ "$(cat "$disk")" = before ] &&
	nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'Local rollback'
echo 1.0.4 >/test/tag
op check ok
op install recovered 1.0.4
"$coordinator" install_check && core_pid && [ "$(cat "$disk")" = before ] &&
	[ ! -e "$base/transaction" ] && nslookup localhost. 127.0.0.1:5053 >/dev/null ||
	fail 'Broken candidate did not restore the old writer'
"$coordinator" stop || fail 'Final stop'
# Reproduce an interrupted commit after moving previous aside. A replacement
# directory at the same pathname must never receive a destructive restore.
# Reconstruct the state after pending was committed and the active
# receipt was lost. It must use the old pair rather than claim success.
tx=$(cat /proc/sys/kernel/random/uuid)
echo "switching 0 1.0.3 1.0.1 $(cat "$base/previous/target") $tx" >"$base/transaction"
rm "$base/active"
cp -a "$base/previous" "$base/retired"
/bin/sh "$cmd" recover && grep -q ' 1.0.3$' "$base/active" &&
	[ -e "$base/previous/target" ] && [ ! -e "$base/transaction" ] ||
	fail 'Accepted a missing receipt after an interrupted commit'
tx=$(cat /proc/sys/kernel/random/uuid)
cp -a "$base/previous" "$base/pending"
mv "$base/previous" "$base/retired"
echo "switching 0 1.0.3 1.0.1 $(cat "$base/pending/target") $tx" >"$base/transaction"
mv "$wd" /test/original
mkdir -p "$wd/data"
cp /test/original/AdGuardHome.yaml "$yaml"
echo independent >"$wd/data/other"
/bin/sh "$cmd" recover && fail 'Accepted a different target at the same path'
[ "$(cat "$wd/data/other")" = independent ] && [ -e "$base/transaction" ] ||
	fail 'Recovery modified a replacement directory or lost the journal'
mv "$wd" /test/different
mv /test/original "$wd"
# A lost YAML and the interrupted transaction's own temporary file must
# not prevent recovery. Leave unrelated files alone.
rm "$yaml"
(umask 077; echo partial >"$wd/.agh-restore.$tx")
echo later >"$wd/data/after-interruption"
"$coordinator" start && "$coordinator" install_check && [ ! -e "$base/transaction" ] &&
	[ -d "$base/previous" ] && [ ! -e "$base/retired" ] && [ -s "$yaml" ] &&
	[ ! -e "$wd/.agh-restore.$tx" ] && [ "$(cat "$disk")" = second ] ||
	fail 'Cold recovery of interrupted switch'
grep -qx later "$base"/rescued.*/data/after-interruption ||
	fail 'Recovery discarded data written after the interrupted switch'
echo 'CORE_PACKAGE_OK initial=verified modes=local,ram rollback=manual,failed,interrupted locale=unchanged'

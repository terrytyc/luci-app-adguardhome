#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Install both real release artifacts with OpenWrt's APK, then exercise its
# own rpcd, uhttpd, procd, ujail, BusyBox and rsync in a private root.
set -Eeuo pipefail
[[ $# == 2 && $EUID == 0 ]] || {
	printf 'usage (as root): %s RUNTIME REAL_APKS\n' "$0" >&2
	exit 1
}
runtime=$1
apk=$runtime/apk/sbin/apk.static
shopt -s nullglob
main=("$2"/luci-app-adguardhome-*.apk)
locale=("$2"/luci-i18n-adguardhome-zh-cn-*.apk)
[[ -x $apk && ${#main[@]} == 1 && ${#locale[@]} == 1 ]] || {
	echo 'Expected the pinned runtime and a single release APK pair' >&2
	exit 1
}
root=$(mktemp -d /tmp/adguardhome-target.XXXXXX)
trap 'rm -rf -- "$root"' EXIT
tar -xpzf "$runtime/rootfs.tar.gz" -C "$root"
mkdir "$root"/{.oldroot,test}
# Give each pinned dependency its repository filename. Only the release
# packages are requested below, so the solver must select the dependencies.
for source in "$runtime"/{adguardhome,digest,flock,rsync,libacl,libattr,libpopt0}.apk; do
	name=$("$apk" adbdump --format yaml "$source" | awk '
		/^  name: / { name=$2 }
		/^  version: / { version=$2 }
		END { print name "-" version }')
	[[ $name =~ ^[a-z0-9.-]+-[0-9A-Za-z.+_~-]+$ ]]
	cp "$source" "$root/test/$name.apk"
done
cp "${main[0]}" "${locale[0]}" "$root/test/"
"$apk" mkndx --allow-untrusted --output "$root/test/packages.adb" "$root/test/"*.apk
for device in null:3 zero:5 random:8 urandom:9; do
	mknod -m 0666 "$root/dev/${device%:*}" c 1 "${device#*:}"
done

cat >"$root/test/run" <<'DRIVER'
#!/bin/sh
set -eu
set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	cat /tmp/*.log >&2 || true
	logread -e '^AdGuardHome' | tail -20 >&2 || true
	exit 1
}
wait_for() {
	local attempts=10
	while ! ubus list "$1" 2>/dev/null | grep -qx "$1"; do
		attempts=$((attempts - 1))
		[ "$attempts" -gt 0 ] || fail "Missing ubus object $1"
		sleep 1
	done
}

ip link set lo up
ubusd >/tmp/ubusd.log 2>&1 &
procd -S >/tmp/procd.log 2>&1 &
supervisor=$!
wait_for service
logd >/tmp/logd.log 2>&1 &
secret=$(uhttpd -m agh-test)
cat >>/etc/config/rpcd <<EOF

config login
	option username 'agh-read'
	option password '$secret'
	list read 'luci-app-adguardhome'

config login
	option username 'agh-write'
	option password '$secret'
	list read 'luci-app-adguardhome'
	list write 'luci-app-adguardhome'
EOF
/etc/init.d/rpcd start
wait_for session
apk --allow-untrusted --network=no --repositories-file /dev/null \
	--repository /test/packages.adb --sync=no add \
	luci-app-adguardhome luci-i18n-adguardhome-zh-cn >/tmp/apk.log 2>&1 ||
	fail 'Target APK dependency resolution or install failed'
if grep -Eq 'exited with error|^ERROR:' /tmp/apk.log; then fail 'APK hook failed'; fi
/etc/init.d/AdGuardHome install_check || fail 'Post-install check failed'
wait_for luci.adguardhome
rpc_pid=$(pidof rpcd)
version=$(cat /usr/share/luci-app-adguardhome/version)
[ -n "$version" ] && [ -d "/proc/$rpc_pid/fd" ] || fail 'Expected one rpcd'
echo "ok - target package solver and install hooks loaded release $version"

# Direct root ubus calls bypass session ACLs. Log in via the real JSON-RPC
# gateway with two isolated accounts that have only the packaged grants.
uhttpd -f -p 127.0.0.1:8080 -h /www -u /ubus >/tmp/uhttpd.log 2>&1 &
sleep 1
call() {
	local request
	request=$(printf '{"jsonrpc":"2.0","id":1,"method":"call","params":["%s","%s","%s",%s]}' "$1" "$2" "$3" "$4")
	wget -Y off -T 8 -q -O - --header='Content-Type: application/json' \
		--post-data="$request" http://127.0.0.1:8080/ubus
}
guest=00000000000000000000000000000000
login() {
	call "$guest" session login "{\"username\":\"$1\",\"password\":\"agh-test\"}" |
		jsonfilter -e '@.result[1].ubus_rpc_session'
}
reader=$(login agh-read)
writer=$(login agh-write)
[ "${#reader}" = 32 ] && [ "${#writer}" = 32 ] && [ "$reader" != "$writer" ] ||
	fail 'Session login failed'
denied() {
	[ "$(call "$1" luci.adguardhome "$2" '{}' | jsonfilter -e '@.error.code')" = -32002 ] ||
		fail "Expected access denied for $2"
}
denied "$guest" get_overview
for method in get_yaml get_credentials set_settings get_settings_update memory_writeback; do
	denied "$reader" "$method"
done
[ "$(call "$reader" luci.adguardhome get_overview '{}' | jsonfilter -e '@.result[1].config.dns_port')" = 53335 ] ||
	fail 'Read-only overview failed'
[ "$(call "$writer" luci.adguardhome get_yaml '{}' | jsonfilter -e '@.result[1].path')" = /etc/AdGuardHome/AdGuardHome.yaml ] ||
	fail 'Write-authorized YAML read failed'
echo 'ok - uhttpd enforces guest, read-only and writer session ACLs'

# Stall the actual service lookup. The other three methods must complete
# while the deferred overview is pending, with the same rpcd still running.
logger -t AdGuardHome rpcd-target-probe
check_reads() {
	local reply
	reply=$(ubus -t 2 call luci.adguardhome get_version)
	[ "$(jsonfilter -s "$reply" -e '@.plugin_version')" = "$version" ] &&
		jsonfilter -s "$reply" -e '@.version' | grep -q 'AdGuard Home' ||
		fail 'Version probe failed'
	reply=$(ubus -t 2 call luci.adguardhome get_log '{"source":"plugin","lines":100}')
	jsonfilter -s "$reply" -e '@.log' | grep -q 'rpcd-target-probe' || fail 'Log probe failed'
}
kill -STOP "$supervisor"
ubus -t 8 call luci.adguardhome get_overview >/tmp/stalled &
pending=$!
sleep 1
ubus -t 1 call luci.adguardhome get_settings >/dev/null || fail 'Overview blocked rpcd'
check_reads
[ ! -s /tmp/stalled ] || fail 'Slow overview completed before independent reads'
wait "$pending" || fail 'Overview did not bound the service lookup'
[ -n "$(jsonfilter -i /tmp/stalled -e '@.error')" ] || fail 'Expected an overview timeout'
kill -CONT "$supervisor"
check_overview() {
	[ "$(ubus -t 5 call luci.adguardhome get_overview | jsonfilter -e '@.config.dns_port')" = 53335 ] ||
		fail 'Overview did not recover'
}
fd_count() {
	set -- /proc/"$rpc_pid"/fd/*
	[ -d "/proc/$rpc_pid/fd" ] && [ "$#" -gt 1 ] || fail 'rpcd restarted'
	echo "$#"
}
check_overview
before=$(fd_count)
i=0
while [ "$i" -lt 12 ]; do
	check_reads
	check_overview
	i=$((i + 1))
done
sleep 1
after=$(fd_count)
[ "$after" -le "$before" ] || fail "rpcd descriptors grew from $before to $after"
echo "ok - deferred overview timeout, concurrent reads and recovery, rpcd descriptors $before -> $after"

# Exercise real rpcd workers near the 512 KiB limit. Keep the active
# configuration byte-for-byte intact underneath this private bind mount.
config=/etc/AdGuardHome/AdGuardHome.yaml
awk 'BEGIN { for (i = 0; i < 245000; i++) print "#" } { print }' "$config" >/tmp/many-lines
[ "$(wc -c </tmp/many-lines)" -le 524288 ] || fail 'Large YAML fixture exceeds the editor limit'
mount -o bind /tmp/many-lines "$config"
ubus -t 5 call luci.adguardhome get_credentials >/tmp/account-probe &
account_probe=$!
ubus -t 1 call session list >/dev/null || fail 'Account lookup blocked rpcd'
wait "$account_probe" || fail 'Account lookup timed out'
[ "$(jsonfilter -i /tmp/account-probe -e '@.available')" = true ] ||
	fail 'Account lookup missed the large YAML user record'
check_overview
umount "$config"
echo 'ok - account and overview probes recovered the large YAML fields'

# Confirm a real writer can submit and poll a settings transaction.
revision=$(call "$reader" luci.adguardhome get_settings '{}' | jsonfilter -e '@.result[1].revision')
change=$(printf '{"enabled":false,"work_dir":"/etc/AdGuardHome","verbose":true,"redirect":"none","run_from_memory":false,"memory_writeback_interval":60,"revision":"%s"}' "$revision")
token=$(call "$writer" luci.adguardhome set_settings "$change" | jsonfilter -e '@.result[1].token')
[ "${#token}" = 32 ] || fail 'Writer could not submit settings'
i=0
while [ "$i" -lt 15 ]; do
	result=$(call "$writer" luci.adguardhome get_settings_update "{\"token\":\"$token\"}")
	[ "$(jsonfilter -s "$result" -e '@.result[1].state')" != done ] || break
	i=$((i + 1))
	sleep 1
done
[ "$(jsonfilter -s "$result" -e '@.result[1].ok')" = true ] &&
	[ "$(uci get adguardhome.config.verbose)" = 1 ] &&
	[ "$(uci get adguardhome.luci.redirect)" = none ] || fail 'Settings did not commit'
echo 'ok - writer session submitted and polled an actual settings update'
wrong_method() {
	local reply
	reply=$(ubus -t 1 call luci.adguardhome "$1" "{\"token\":\"$2\"}")
	[ -n "$(jsonfilter -s "$reply" -e '@.error')" ] &&
		[ -z "$(jsonfilter -s "$reply" -e '@.state')" ] ||
		fail "Wrong status endpoint $1 accepted a token"
}
wrong_method get_yaml_update "$token"
wrong_method get_memory_writeback "$token"

# Exercise the exact target tools and dependency versions with RAM enabled.
filters=/etc/AdGuardHome/data/filters
mkdir -p "$filters"
echo stale >"$filters/.1234.txt5678"
echo keep >"$filters/.1234.txt5678-alt"
chown -R 853:853 /etc/AdGuardHome/data
uci set adguardhome.config.enabled=1
uci set adguardhome.luci.run_from_memory=1
uci set adguardhome.luci.memory_writeback_interval=0
uci commit adguardhome
/etc/init.d/AdGuardHome start || fail 'RAM startup failed'
/etc/init.d/AdGuardHome install_check || fail 'RAM service verification failed'
[ ! -e "$filters/.1234.txt5678" ] && [ "$(cat "$filters/.1234.txt5678-alt")" = keep ] ||
	fail 'RAM seed must exclude only exact download names'
# procd starts the monitor asynchronously. Its first exclusive check may
# overlap the first nonblocking status probe after install_check returns.
status=$(ubus -t 5 call luci.adguardhome get_overview)
attempt=0
while [ "$(jsonfilter -s "$status" -e '@.status.dns_integration')" = unknown ] &&
      [ "$attempt" -lt 3 ]; do
	attempt=$((attempt + 1))
	sleep 1
	status=$(ubus -t 5 call luci.adguardhome get_overview)
done
[ "$(jsonfilter -s "$status" -e '@.status.running')" = true ] &&
	[ "$(jsonfilter -s "$status" -e '@.status.memory_active')" = true ] ||
	fail 'Target RPC did not report the running RAM service'
[ "$(jsonfilter -s "$status" -e '@.status.dns_integration')" = none ] &&
	[ "$(jsonfilter -s "$status" -e '@.config.web.scheme')" = http ] &&
	[ "$(jsonfilter -s "$status" -e '@.config.web.port')" = 3000 ] ||
	fail "Deferred overview missed the live DNS mode or management listener: $status"

# Pause only the shell probe in this private root. Do not replace its output,
# the RPC module, the settings token or the worker that copies RAM data.
coordinator=/etc/init.d/AdGuardHome
awk '
	/^overview_status\(\) \(/ {
		print
		print "\t: >/tmp/probe-entered"
		print "\t/usr/bin/flock -s -w 5 8 8</tmp/probe-gate || exit 2"
		next
	}
	{ print }
' "$coordinator" >/tmp/probe-script
chmod 0755 /tmp/probe-script
exec 9<>/tmp/probe-gate
/usr/bin/flock -x 9
mount -o bind /tmp/probe-script "$coordinator"
ubus -t 5 call luci.adguardhome get_overview 9>&- >/tmp/probe-response &
probing=$!
sleep 1
[ -e /tmp/probe-entered ] && [ ! -s /tmp/probe-response ] || fail 'Probe gate did not engage'
umount "$coordinator"
[ "$(ubus -t 1 call luci.adguardhome get_settings_update "{\"token\":\"$token\"}" |
	jsonfilter -e '@.state')" = done ] || fail 'Overview regressed a completed job'
revision=$(ubus -t 1 call luci.adguardhome get_settings | jsonfilter -e '@.revision')
kill -STOP "$supervisor"
reply=$(ubus -t 1 call luci.adguardhome memory_writeback "{\"revision\":\"$revision\"}") ||
	fail 'Manual write-back blocked rpcd waiting for procd'
wb=$(jsonfilter -s "$reply" -e '@.token')
[ "${#wb}" = 32 ] || fail "Overview blocked submission: $reply"
exec 9>&-
ubus -t 1 call luci.adguardhome get_settings >/dev/null || fail 'Write-back stalled settings'
ubus -t 1 call session list >/dev/null || fail 'Write-back stalled sessions'
wrong_method get_settings_update "$wb"
wrong_method get_yaml_update "$wb"
# A forked read must drop rpcd's copy of the live writer lock before
# spawning its pipeline. Observe descriptors inside the actual log reader.
writer_lock=/var/run/luci-app-adguardhome-yaml/update.lock
held=0
for fd in /proc/"$rpc_pid"/fd/*; do
	if [ "$fd" -ef "$writer_lock" ]; then held=1; fi
done
[ "$held" = 1 ] || fail 'Write-back lock was not held during the reader test'
cp -L /sbin/logread /tmp/logread
mv /sbin/logread /sbin/logread.saved
cat >/sbin/logread <<'CHECK_FDS'
#!/bin/sh
for fd in /proc/self/fd/*; do
	if [ "$fd" -ef /var/run/luci-app-adguardhome-yaml/update.lock ]; then
		: >/tmp/leaked-write-lock
	fi
done
: >/tmp/checked-log-reader
exec /tmp/logread "$@"
CHECK_FDS
chmod 0755 /sbin/logread
ubus -t 2 call luci.adguardhome get_log '{"source":"plugin","lines":100}' >/tmp/reader-result
mv /sbin/logread.saved /sbin/logread
[ -e /tmp/checked-log-reader ] && [ ! -e /tmp/leaked-write-lock ] &&
	[ -z "$(jsonfilter -i /tmp/reader-result -e '@.error')" ] ||
	fail 'A deferred log reader retained the live writer lock or could not read the log'
kill -CONT "$supervisor"
wait "$probing"
[ "$(jsonfilter -i /tmp/probe-response -e '@.status.dns_integration')" = unknown ] ||
	fail 'A probe overlapping a write published stale status'
i=0
while [ "$i" -lt 15 ]; do
	reply=$(ubus -t 2 call luci.adguardhome get_memory_writeback "{\"token\":\"$wb\"}")
	[ "$(jsonfilter -s "$reply" -e '@.state')" != done ] || break
	i=$((i + 1))
	sleep 1
done
[ "$(jsonfilter -s "$reply" -e '@.ok')" = true ] || fail "Write-back did not recover: $reply"
wrong_method get_settings_update "$wb"
wrong_method get_yaml_update "$token"
[ "$(ubus -t 5 call luci.adguardhome get_overview | jsonfilter -e '@.config.web.port')" = 3000 ] ||
	fail 'Management listener was not restored after write-back'
echo 'ok - live overview, concurrent submission, typed tokens and asynchronous RAM preflight'
file=/etc/AdGuardHome/data/test-writeback
disk=/tmp/luci-app-adguardhome-memory/backing-data/test-writeback
# Verify pending UCI cannot redirect the pressure check away from the live
# data mount. Keep the integration lock busy, as during a long write-back.
# Only the isolated namespace observes the simulated low RAM.
exec 9>>/var/lock/AdGuardHome-integration.lock
/usr/bin/flock -x -w 5 9 || fail 'Could not hold the integration lock'
printf 'MemTotal: 131072 kB\nMemAvailable: 512 kB\n' >/tmp/low-memory
log=/etc/AdGuardHome/data/querylog.json
echo probe >"$log.1"
chown 853:853 "$log.1"
uci set adguardhome.config.work_dir=/tmp/uncommitted
mount -o bind /tmp/low-memory /proc/meminfo
attempt=0
while [ -e "$log.1" ] && [ "$attempt" -lt 42 ]; do
	attempt=$((attempt + 1))
	sleep 1
done
umount /proc/meminfo
uci revert adguardhome.config.work_dir
[ ! -e "$log.1" ] || fail 'Live query log guard stalled behind the integration lock or pending UCI'
exec 9>&-
# The unlink may complete just before the monitor emits its syslog record.
attempt=0
while :; do
	reply=$(ubus -t 2 call luci.adguardhome get_log '{"source":"plugin","lines":100}')
	jsonfilter -s "$reply" -e '@.log' | grep -Fq "Low space: removed $log.1" && break
	attempt=$((attempt + 1))
	[ "$attempt" -lt 4 ] || fail 'Low-space cleanup missing from the plugin log'
	sleep 1
done
echo 'ok - low RAM cleanup under integration lock with pending UCI, confirmed in plugin log'
echo live >"$file"
chown 853:853 "$file"
[ ! -e "$disk" ] || fail 'RAM write reached disk without a checkpoint'
/etc/init.d/AdGuardHome memory_writeback || fail 'Target live write-back failed'
[ "$(cat "$disk")" = live ] || fail 'Target live write-back lost content'
echo stopped >"$file"
echo obsolete >"$filters/987654321.txt.old"
chown 853:853 "$filters/987654321.txt.old"
/etc/init.d/AdGuardHome stop || fail 'Target stopped write-back failed'
[ ! -e "$filters/987654321.txt.old" ] && [ ! -e "$filters/.1234.txt5678" ] &&
	[ "$(cat "$filters/.1234.txt5678-alt")" = keep ] || fail 'Unexpected rule cleanup'
[ ! -e /tmp/luci-app-adguardhome-memory ] && [ "$(cat "$file")" = stopped ] ||
	fail 'RAM data was not persisted and unmounted'

# A direct call does not exercise ash's saved descriptors at the timer
# boundary. Use the installed procd command and two real one-minute rounds.
uci set adguardhome.luci.memory_writeback_interval=1
uci commit adguardhome
/etc/init.d/AdGuardHome start || fail 'Scheduled RAM startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Scheduled service was not ready'
for marker in first second; do
	echo "$marker" >"$file"
	attempt=0
	while [ "$(cat "$disk")" != "$marker" ]; do
		attempt=$((attempt + 1))
		[ "$attempt" -lt 110 ] || fail "Scheduled copy $marker stalled"
		sleep 1
	done
	/usr/bin/flock -w 8 /var/lock/AdGuardHome-integration.lock /bin/true ||
		fail "Scheduled copy $marker kept the integration lock"
	if [ "$marker" = first ]; then
		echo manual >"$file"
		/etc/init.d/AdGuardHome memory_writeback || fail 'Manual copy after timer failed'
		[ "$(cat "$disk")" = manual ] || fail 'Manual copy after timer lost data'
	fi
done
/etc/init.d/AdGuardHome stop || fail 'Stop after scheduled write-back failed'
[ "$(cat "$file")" = second ] || fail 'Last timer result was not durable'
echo 'ok - two real timer deadlines, manual copy, lock release and stop'

# Simulate the writer exiting just before a guard tick on an exhausted
# private /tmp. No watchdog marker can be created until the log is removed.
uci set adguardhome.luci.memory_writeback_interval=0
uci commit adguardhome
/etc/init.d/AdGuardHome start || fail 'Recovery fixture startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Recovery fixture was not ready'
# A replacement of the jailed process must invalidate the old binding.
# Reconcile uses the same locked path as the periodic monitor.
binding=/var/run/luci-app-adguardhome/querylog-runtime
IFS='|' read -r original rest <"$binding"
writer="${original%%:*}"
[ -n "$writer" ] && [ "/proc/$writer/exe" -ef /usr/bin/AdGuardHome ] ||
	fail 'Missing initial log writer'
kill -KILL "$writer"
sleep 8
/etc/init.d/adguardhome running || fail 'procd failed to recover the test writer'
/etc/init.d/AdGuardHome reconcile || fail 'Writer reconciliation failed'
IFS='|' read -r replacement rest <"$binding"
[ "$replacement" != "$original" ] &&
	[ "/proc/${replacement%%:*}/exe" -ef /usr/bin/AdGuardHome ] ||
	fail 'Replaced core retained an obsolete log binding'
/etc/init.d/AdGuardHome install_check || fail 'Recovered writer was not ready'
echo 'ok - restored a verified query log binding after procd respawn'
/etc/init.d/adguardhome stop || fail 'Unable to stop isolated writer'
sleep 1
if /etc/init.d/adguardhome running; then fail 'Writer was still running'; fi
echo recover >"$file"
mount -t tmpfs -o remount,size=32m tmpfs /tmp || fail 'Could not limit private tmpfs'
: >"$log"
chown 853:853 "$log"
dd if=/dev/zero of="$log" bs=4096 count=8200 2>/dev/null || :
[ "$(df -Pk /tmp | awk 'NR == 2 { print $4 }')" = 0 ] || fail 'tmpfs did not fill'
/etc/init.d/AdGuardHome stop || fail 'Could not recover from full tmpfs with no writer'
[ ! -e /tmp/luci-app-adguardhome-memory ] && [ "$(cat "$file")" = recover ] ||
	fail 'Full tmpfs stop did not persist ordinary data and unmount'
# Also hit the interval before the live monitor runs, with the writer still
# active. shutdown must create room for final database writes and the copy.
/etc/init.d/AdGuardHome start || fail 'Live shutdown fixture startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Live shutdown fixture not ready'
echo shutdown >"$file"
: >"$log.1"
chown 853:853 "$log.1"
dd if=/dev/zero of="$log.1" bs=4096 count=8200 2>/dev/null || :
[ "$(df -Pk /tmp | awk 'NR == 2 { print $4 }')" = 0 ] || fail 'Live tmpfs did not fill'
/etc/init.d/AdGuardHome shutdown || fail 'Shutdown failed after live tmpfs burst'
[ ! -e /tmp/luci-app-adguardhome-memory ] && [ "$(cat "$file")" = shutdown ] ||
	fail 'Live full tmpfs shutdown did not persist ordinary data and unmount'
echo 'ok - active shutdown after full tmpfs, ordinary files committed'

# Test the installed OpenWrt procd/ujail resolver and the target APK's own
# pre-commit hook. A bind mount prevents the atomic DHCP replacement.
mount -t tmpfs -o remount,size=128m tmpfs /tmp
uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set adguardhome.luci.redirect=dnsmasq-upstream
uci commit adguardhome
"$coordinator" start || fail 'Could not activate dnsmasq upstream'
"$coordinator" install_check || fail 'Custom loopback-only DNS listener not recognized'
nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'No live frontend before uninstall'
remove_plugin() {
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no del luci-app-adguardhome luci-i18n-adguardhome-zh-cn
}
dns_service_pids() {
	ubus -S call service list '{"name":"adguardhome"}' | jsonfilter -e '@.adguardhome.instances.adguardhome.pid'
	ubus -S call service list '{"name":"AdGuardHome"}' | jsonfilter \
		-e '@.AdGuardHome.instances.monitor.pid' -e '@.AdGuardHome.instances.querylog_monitor.pid'
}
original_pids=$(dns_service_pids)
mount -o bind /etc/config/dhcp /etc/config/dhcp
if remove_plugin >/tmp/refused.log 2>&1; then fail 'APK removed a plugin with blocked DHCP recovery'; fi
grep -q 'Removal blocked' /tmp/refused.log || fail 'APK did not reach the removal guard'
[ "$(dns_service_pids)" = "$original_pids" ] && "$coordinator" install_check ||
	fail 'Blocked removal disturbed the supervised core or monitor'
nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'Blocked uninstall left DNS unavailable'
umount /etc/config/dhcp
echo 'ok - explicit APK removal aborts before losing a live DNS frontend or core'

# The pending setting must survive withdrawal of the committed upstream.
uci set adguardhome.luci.memory_writeback_interval=17
pending=$(uci changes adguardhome)
/etc/init.d/adguardhome stop
sleep 1
"$coordinator" reconcile || fail 'Dead upstream was not withdrawn during a staged edit'
[ "$(uci changes adguardhome)" = "$pending" ] || fail 'Lost staged plugin edit'
if uci -q get 'dhcp.@dnsmasq[0].luci_adguardhome_owner' ||
	uci -q get 'dhcp.@dnsmasq[0].server'; then fail 'Dead upstream remained in DHCP'; fi
[ -n "$(pidof dnsmasq)" ] && [ -s /var/etc/dnsmasq.conf.* ] || fail 'Restored resolver did not start'
if grep -qF 'server=127.0.0.1#53335' /var/etc/dnsmasq.conf.*; then fail 'Stale runtime DNS upstream'; fi
uci revert adguardhome
"$coordinator" stop || fail 'Deferred DNS marker cleanup failed'
"$coordinator" start || fail 'Could not reactivate after staged edit'
"$coordinator" install_check || fail 'Resolver did not recover after staged edit'
uci delete 'dhcp.@dnsmasq[0]'
uci commit dhcp
if "$coordinator" stop; then fail 'Forgot the deleted instance while its daemon was serving'; fi
/etc/init.d/adguardhome running || fail 'Lost the core before its old frontend exited'
/etc/init.d/dnsmasq restart
"$coordinator" stop || fail 'Could not retire a verified empty resolver configuration'
if uci -q get adguardhome.luci.managed_dnsmasq_upstream; then fail 'Stale recovery marker'; fi
remove_plugin >/tmp/removed.log 2>&1 || fail 'Clean APK removal retry failed'
if apk info -e luci-app-adguardhome >/dev/null 2>&1 || grep -q 'exited with error' /tmp/removed.log; then
	fail 'Removal retry left the plugin installed or reported a script failure'
fi
echo 'ok - staged edits, dead upstream, deleted instance and successful APK retry'
echo 'TARGET_APK_OK install=real acl=guest,reader,writer rpcd=deferred ram=live,stopped,timer,full'
DRIVER

# No host services, mounts or interfaces are visible to the installed scripts.
timeout --kill-after=3s 375s unshare --mount --pid --net --fork --kill-child bash -ec '
	mount --make-rprivate /
	mount --bind "$1" "$1"
	mount -t proc proc "$1/proc"
	mount --bind "$1/dev/null" "$1/proc/kmsg"
	mount -t tmpfs -o mode=1777 tmpfs "$1/tmp"
	mkdir -p "$1/tmp/run/ubus" "$1/tmp/lock"
	cd "$1"
	pivot_root . .oldroot
	cd /
	umount -l /.oldroot
	rmdir /.oldroot
	exec /bin/sh /test/run
' target-apk "$root"

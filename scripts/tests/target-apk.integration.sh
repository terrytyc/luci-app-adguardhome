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
main=("$2"/luci-app-adguardhome-manager-*.apk)
locale=("$2"/luci-i18n-adguardhome-manager-zh-cn-*.apk)
locale_count=1
[[ ${AGH_SCENARIO:-} != full-apk ]] || locale_count=0
[[ -x $apk && ${#main[@]} == 1 && ${#locale[@]} == "$locale_count" ]] || {
	echo 'Expected the pinned runtime and one release APK set for the requested scenario' >&2
	exit 1
}
sandbox=$(mktemp -d /tmp/adguardhome-target.XXXXXX)
trap 'rm -rf -- "$sandbox"' EXIT
root=$sandbox/root
mkdir "$root"
tar -xpzf "$runtime/rootfs.tar.gz" -C "$root"
mkdir "$root"/{.oldroot,test}
case "${AGH_SCENARIO:-}" in
	'') ;;
	full-apk)
		# Simulate a LuCI upload to a system with the runtime dependencies
		# available. Only the bundled, signed APK may supply the application.
		[[ ${AGH_FULL_KEY:?} == /* && ${main[0]} == *-x86_64-full.apk ]]
		mkdir "$root/test/deps"
		cp "$runtime"/deps/{base,packages}/*.apk "$root/test/deps/"
		cp "$AGH_FULL_KEY" "$root/etc/apk/keys/agh-manager.pem"
		cp "${main[0]}" "$root/test/upload.apk"
		sha256sum "$runtime/root/usr/bin/AdGuardHome" | awk '{print $1 "  /usr/libexec/agh-manager/AdGuardHome"}' >"$root/test/core.sha256"
		cp "$(dirname -- "$0")/scenarios/full-apk.sh" "$root/test/scenario"
		;;
	offline)
		mkdir "$root/test/offline"
		tar -xzf "${AGH_OFFLINE_BUNDLE:?}" --strip-components=1 -C "$root/test/offline"
		cp "$(dirname -- "$0")/scenarios/offline.sh" "$root/test/scenario"
		;;
	passwall|passwall2)
		cp "$(dirname -- "$0")/scenarios/passwall.sh" "$root/test/scenario"
		;;
	core-package|ram-paths|profile|coexist|overlay)
		cp "$(dirname -- "$0")/scenarios/$AGH_SCENARIO.sh" "$root/test/scenario"
		if [[ $AGH_SCENARIO == overlay ]]; then
			mkfifo "$root/test/fifo"
		fi
		if [[ $AGH_SCENARIO == profile && ${AGH_PROFILE_PEAKS:-0} == 1 ]]; then
			cc -O2 -static -Wall -Wextra -Werror -o "$root/test/peak" \
				"$(dirname -- "$0")/measure-processes.c"
		fi
		;;
	*) echo "Unknown target APK scenario" >&2; exit 1 ;;
esac
# Only request the release packages below, so the solver must select the dependencies.
if [[ ${AGH_SCENARIO:-} != offline && ${AGH_SCENARIO:-} != full-apk ]]; then
	mkdir -p "$root/usr/libexec/agh-manager" "$root/etc/luci-app-adguardhome-core"
	# Match the installer even when the signing job uses umask 077.
	# The core runs as uid 853 and must traverse its binary directory.
	chmod 0755 "$root/usr/libexec/agh-manager"
	chmod 0700 "$root/etc/luci-app-adguardhome-core"
	install -m 0755 "$runtime/root/usr/bin/AdGuardHome" "$root/usr/libexec/agh-manager/AdGuardHome"
	sha256sum "$runtime/root/usr/bin/AdGuardHome" | awk '{print $1,"1.0.3"}' > "$root/etc/luci-app-adguardhome-core/active"
	chmod 0600 "$root/etc/luci-app-adguardhome-core/active"
	cp "$runtime"/deps/{base,packages}/*.apk "$root/test/"
	if [[ ${AGH_SCENARIO:-} == coexist ]]; then
		cp "$runtime"/vendor/adguardhome-*.apk "$root/test/"
	elif [[ ${AGH_SCENARIO:-} == core-package ]]; then
		# Exercise both upstream executables with the same packaging and version format.
		tar -xOzf "$runtime/oldcore.tar.gz" ./AdGuardHome/AdGuardHome >"$root/test/oldcore"
	fi
	cp "${main[0]}" "${locale[0]}" "$root/test/"
	"$apk" mkndx --allow-untrusted --output "$root/test/packages.adb" "$root/test/"*.apk
fi
for device in null:3 zero:5 random:8 urandom:9; do
	mknod -m 0666 "$root/dev/${device%:*}" c 1 "${device#*:}"
done

cat >"$root/test/run" <<'DRIVER'
#!/bin/sh
set -eu
set -o pipefail
# BusyBox crond inherits SHELL from procd. A host /bin/bash is not
# installed in this root and can silently prevent every scheduled job.
export PATH=/usr/sbin:/usr/bin:/sbin:/bin SHELL=/bin/sh LANG=C LC_ALL=C
unset TZ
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

# rpcd can fork a short-lived child with the same name. The AdGuardHome
# init script can also match pidof while an overview request is in flight.
rpcd_pid() {
	ubus -S call service list '{"name":"rpcd"}' | jsonfilter -e '@.rpcd.instances.*.pid'
}
core_pid() {
	local pid selected=''
	for pid in $(pidof AdGuardHome || :); do
		[ "/proc/$pid/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] || continue
		tr '\0' '\n' <"/proc/$pid/cmdline" | grep -qx -- '--work-dir' || continue
		[ -z "$selected" ] || return 1
		selected="$pid"
	done
	[ -n "$selected" ] && echo "$selected"
}

# Both startup and installation may release the lock just before the first
# monitor tick. Only the documented, transient busy response is retryable.
check_storage_mode() {
	local mode="$1" status rc attempt
	for attempt in 1 2 3 4 5; do
		rc=0
		status=$(/etc/init.d/AdGuardHome memory_status) || rc=$?
		if [ "$rc" = 0 ]; then
			printf '%s\n' "$status" | grep -x "active=$mode" >/dev/null
			return
		fi
		[ "$rc" = 2 ] && [ "$status" = 'requested=unknown
active=busy' ] || return 1
		echo "Storage status busy, retry $attempt" >&2
		sleep 1
	done
	return 1
}

# Exercise the same submitted settings and polling path as the web UI.
apply_luci_settings() {
	local settings token attempt
	settings=$(ubus -S call luci.adguardhome get_settings '{}' | ucode -e '
		let s = json(require("fs").stdin.read("all"));
		if (!s.enabled || !s.revision) exit(1);
		s.force_restart = ARGV[0] == "true";
		if (length(ARGV[1])) s.passwall_sync = ARGV[1] == "true";
		printf("%J", s);
	' "$1" "${2:-}") || fail 'Settings snapshot unavailable'
	token=$(ubus -S call luci.adguardhome set_settings "$settings" | jsonfilter -e '@.token') ||
		fail 'settings job not accepted'
	for attempt in $(seq 1 60); do
		settings_result=$(ubus -S call luci.adguardhome get_settings_update "{\"token\":\"$token\"}") ||
			fail 'Cannot poll settings job'
		[ "$(jsonfilter -s "$settings_result" -e '@.state')" != done ] || return 0
		sleep 1
	done
	fail 'settings job timeout'
}

ip link set lo up
# netifd normally creates dnsmasq's default resolver directory.
mkdir -p /tmp/resolv.conf.d
: >/tmp/resolv.conf.d/resolv.conf.auto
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
if [ "${AGH_SCENARIO:-}" = coexist ]; then
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no add adguardhome >/tmp/official.log 2>&1 ||
		fail 'Could not install the official package'
	if grep -Eq 'exited with error|^ERROR:' /tmp/official.log; then fail 'Official APK hook failed'; fi
	uci set adguardhome.config.enabled=1
	uci set adguardhome.config.verbose=1
	uci commit adguardhome
	/etc/init.d/adguardhome enable && /etc/init.d/adguardhome enabled ||
		fail 'Could not enable the official service'
	sha256sum /usr/bin/AdGuardHome /etc/init.d/adguardhome \
		/etc/capabilities/adguardhome.json /etc/sysctl.d/50-adguardhome.conf >/test/official.sha256
fi
if [ "${AGH_SCENARIO:-}" = full-apk ]; then
	# The system packages were authenticated against the OpenWrt indexes.
	apk --network=no --repositories-file /dev/null --allow-untrusted add /test/deps/*.apk >/tmp/deps.log 2>&1 ||
		fail 'Could not prepare the system dependencies'
	full_apk() { apk --network=no --repositories-file /dev/null "$@"; }
	[ ! -e /usr/libexec/agh-manager/AdGuardHome ] && [ ! -e /etc/luci-app-adguardhome-core/active ] ||
		fail 'Unexpected preinstalled managed core'
	cp /test/upload.apk /tmp/upload.apk
	full_apk verify /tmp/upload.apk && full_apk add /tmp/upload.apk >/tmp/apk.log 2>&1 ||
		fail 'Signed single APK installation failed'
elif [ "${AGH_SCENARIO:-}" = offline ]; then
	[ ! -e /usr/libexec/agh-manager/AdGuardHome ] && [ ! -e /etc/luci-app-adguardhome-core/active ] ||
		fail 'unexpected preinstalled managed core'
	sh /test/offline/install.sh >/tmp/apk.log 2>&1 || fail 'Offline installation failed'
else
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no add \
		luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn >/tmp/apk.log 2>&1 ||
		fail 'Target APK dependency resolution or install failed'
fi
if grep -Eq 'exited with error|^ERROR:' /tmp/apk.log; then fail 'APK hook failed'; fi
if [ -f /test/official.sha256 ]; then
	sha256sum -c /test/official.sha256 || fail 'Manager replaced official package files'
	[ "$(uci -q get adguardhome.config.enabled)" = 0 ] &&
		[ "$(uci -q get adguardhome.config.verbose)" = 1 ] ||
		fail 'Manager did not preserve the official configuration while disabling it'
	if /etc/init.d/adguardhome enabled || /etc/init.d/adguardhome running; then
		fail 'Official service remains active'
	fi
	sha256sum /etc/config/adguardhome >>/test/official.sha256
fi
/etc/init.d/AdGuardHome install_check || fail 'Post-install check failed'
wait_for luci.adguardhome
rpc_pid=$(rpcd_pid)
version=$(cat /usr/share/luci-app-adguardhome/version)
[ -n "$version" ] && [ -d "/proc/$rpc_pid/fd" ] || fail 'Expected one rpcd'
view=$(jsonfilter -i /usr/share/luci/menu.d/luci-app-adguardhome.json \
	-e '@["admin/services/adguardhome/settings"].action.path')
[ "$view" = "adguardhome/overview_${version//./_}" ] &&
	[ -s "/www/luci-static/resources/view/$view.js" ] || fail 'Missing versioned settings view'
view=$(jsonfilter -i /usr/share/luci/menu.d/luci-app-adguardhome.json \
	-e '@["admin/services/adguardhome/log"].action.path')
[ "$view" = "adguardhome/log_${version//./_}" ] &&
	[ -s "/www/luci-static/resources/view/$view.js" ] || fail 'Missing versioned log view'
view=$(jsonfilter -i /usr/share/luci/menu.d/luci-app-adguardhome.json \
	-e '@["admin/services/adguardhome/yaml"].action.path')
[ "$view" = "adguardhome/yaml_${version//./_}" ] &&
	[ -s "/www/luci-static/resources/view/$view.js" ] || fail 'Missing versioned YAML view'
view=$(jsonfilter -i /usr/share/luci/menu.d/luci-app-adguardhome.json \
	-e '@["admin/services/adguardhome/core"].action.path')
[ "$view" = "adguardhome/core_${version//./_}" ] &&
	[ -s "/www/luci-static/resources/view/$view.js" ] || fail 'Missing versioned core view'
# Check the compiled language package with the same loader used on the
# device, including the strings in cached pre-upgrade settings views.
ucode -e '
	let l = require("luci.core");
	if (!l.load_catalog("zh-cn", "/usr/lib/lua/luci/i18n") || !l.change_catalog("zh-cn") ||
	    l.translate("Working directory") != "工作目录" ||
	    l.translate("Run from memory") != "从内存运行" ||
	    l.translate("RAM write-back is in progress. Try again shortly.") != "正在回写内存数据。请稍后重试。" ||
	    l.translate("Settings were not applied. Free persistent storage space or inodes for RAM write-back, then retry.") !=
	        "设置未应用。持久盘可用空间或文件节点不足，无法完成内存数据回写。请释放空间或清理多余文件后重试。" ||
	    l.translate("Persistent directory") != "持久目录" ||
	    l.translate("Core Management") != "核心管理" ||
	    l.translate("Storage mode") != "运行模式")
		exit(1);
' || fail 'Missing Chinese translations in the installed LuCI catalog'
resource=/www/luci-static/resources
module="operation_${version//./_}"
[ -s "$resource/adguardhome/$module.js" ] && [ ! -e "$resource/adguardhome/operation.js" ] ||
	fail 'Missing or stale status module'
helper="bcrypt_${version//./_}"
[ -s "$resource/adguardhome/$helper.js" ] && [ ! -e "$resource/adguardhome/bcrypt.js" ] &&
	grep -Fq "adguardhome.$helper" "$resource/view/adguardhome/overview_${version//./_}.js" ||
	fail 'Missing or stale on-demand account settings module'
for page in overview log yaml core; do
	grep -Fq "require adguardhome.$module as operation" "$resource/view/adguardhome/${page}_${version//./_}.js" ||
		fail "Wrong status module for $page"
done
echo "ok - target package solver and install hooks loaded release $version"
if [ -f /test/scenario ]; then
	. /test/scenario
	exit 0
fi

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
denied "$guest" get_core_state
for method in get_yaml get_credentials set_settings get_settings_update memory_writeback core_action; do
	denied "$reader" "$method"
done
[ "$(call "$reader" luci.adguardhome get_overview '{}' | jsonfilter -e '@.result[1].config.dns_port')" = 53335 ] ||
	fail 'Read-only overview failed'
core_state=$(call "$reader" luci.adguardhome get_core_state '{}')
[ "$(jsonfilter -s "$core_state" -e '@.result[1].installed')" = 1.0.3 ] &&
	[ "$(jsonfilter -s "$core_state" -e '@.result[1].auto_check')" = true ] &&
	[ "$(jsonfilter -s "$core_state" -e '@.result[1].running')" = false ] ||
	fail "Read-only manager state failed: $core_state"
[ "$(call "$writer" luci.adguardhome get_yaml '{}' | jsonfilter -e '@.result[1].path')" = /etc/AdGuardHome/AdGuardHome.yaml ] ||
	fail 'Write-authorized YAML read failed'
for action in auto_off auto_on; do
	enabled=false
	[ "$action" != auto_on ] || enabled=true
	reply=$(call "$writer" luci.adguardhome core_action "{\"action\":\"$action\",\"version\":\"\"}")
	[ "$(jsonfilter -s "$reply" -e '@.result[1].accepted')" = true ] ||
		fail "Writer could not submit $action"
	core_token=$(jsonfilter -s "$reply" -e '@.result[1].token')
	for attempt in 1 2 3 4 5; do
		reply=$(call "$reader" luci.adguardhome get_core_state '{}')
		[ "$(jsonfilter -s "$reply" -e '@.result[1].busy')" != false ] || break
		sleep 1
	done
	[ "${#core_token}" = 32 ] && [ "$(jsonfilter -s "$reply" -e '@.result[1].token')" = "$core_token" ] &&
		[ "$(jsonfilter -s "$reply" -e '@.result[1].auto_check')" = "$enabled" ] &&
		[ "$(jsonfilter -s "$reply" -e '@.result[1].action')" = "$action" ] &&
		[ "$(jsonfilter -s "$reply" -e '@.result[1].result')" = ok ] ||
		fail "Daily check setting failed: $reply"
done
echo 'ok - uhttpd enforces guest, read-only and writer session ACLs'
logger -t AdGuardHome plugin-pair
logger -t 'AdGuardHome[17]' core-pair
pair=$(call "$reader" luci.adguardhome get_log '{"source":"both","lines":100}')
# Drain all records. A successful grep -q on the first row can cause
# jsonfilter to die from SIGPIPE and trip the driver's pipefail check.
jsonfilter -s "$pair" -e '@.result[1].plugin.log' | grep -F 'plugin-pair' >/dev/null &&
	jsonfilter -s "$pair" -e '@.result[1].core.log' | grep -F 'core-pair' >/dev/null ||
	fail 'Combined system log read lost a source'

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
	jsonfilter -s "$reply" -e '@.log' | grep -F 'rpcd-target-probe' >/dev/null || fail 'Log probe failed'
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

restart_rpcd() {
	local previous="$rpc_pid" attempts=10
	/etc/init.d/rpcd stop
	while [ -d "/proc/$previous" ]; do
		attempts=$((attempts - 1))
		[ "$attempts" -gt 0 ] || fail 'rpcd did not stop'
		sleep 1
	done
	/etc/init.d/rpcd start
	wait_for session
	wait_for luci.adguardhome
	rpc_pid=$(rpcd_pid)
	[ "$rpc_pid" != "$previous" ] && [ -d "/proc/$rpc_pid/fd" ] || fail 'rpcd did not restart'
}
# A replaced binary has no valid receipt. Status must never execute it.
core=/usr/libexec/agh-manager/AdGuardHome
mv "$core" "$core.saved"
printf '#!/bin/sh\ntouch /tmp/unknown-executed\n' > "$core"
chmod 0755 "$core"
for round in 1 2 3; do
	[ -z "$(ubus -t 4 call luci.adguardhome get_version | jsonfilter -e '@.version')" ] || fail 'Untrusted core version'
	[ "$(ubus -t 4 call luci.adguardhome get_core_state | jsonfilter -e '@.installed')" = unknown ] || fail 'Unknown binary not detected'
done
[ ! -e /tmp/unknown-executed ] || fail 'Untrusted program was executed'
mv "$core.saved" "$core"
sleep 1
check_reads
restart_rpcd
check_reads
reader=$(login agh-read)
writer=$(login agh-write)
[ "${#reader}" = 32 ] && [ "${#writer}" = 32 ] || fail 'Session renewal failed'
cache=/var/run/luci-app-adguardhome-version/core
[ -f "$cache" ] && [ ! -L "$cache" ] || fail 'No private version record'
printf '%064d\nwrong-version' 0 >"$cache"
restart_rpcd
check_reads
reader=$(login agh-read)
writer=$(login agh-write)
[ "$(ubus call luci.adguardhome get_core_state | jsonfilter -e '@.installed')" = 1.0.3 ] || fail 'Incorrect preseed receipt'
echo 'ok - no execution of foreign binaries, cache corruption and rpcd restart'

# Stress the actual task pipe with both streams near the ubus limit.
# A large single result can otherwise disappear between nonblocking reads.
mv /sbin/logread /sbin/logread.saved
cat >/sbin/logread <<'LARGE_LOGS'
#!/bin/sh
awk 'BEGIN { for (i = 0; i < 650; i++) {
	printf "AdGuardHome[10]: %d %01100d\n", i, 1
	printf "AdGuardHome: %d %01100d\n", i, 1
} }'
LARGE_LOGS
chmod 0755 /sbin/logread
for round in 1 2 3 4; do
	ubus -t 5 call luci.adguardhome get_log '{"source":"both","lines":500}' >/tmp/bulk-log
	[ "$(jsonfilter -i /tmp/bulk-log -e '@.plugin.retry')" = true ] &&
		grep -Fq 'AdGuardHome[10]: 649 ' /tmp/bulk-log || fail 'Lost the large combined log response'
	ubus -t 5 call luci.adguardhome get_log '{"source":"plugin","lines":500}' >/tmp/bulk-log
	grep -Fq 'AdGuardHome: 649 ' /tmp/bulk-log || fail 'Lost the large plugin log response'
done
mv /sbin/logread.saved /sbin/logread
rm -f /tmp/bulk-log
echo 'ok - large dual log replies and single-stream retry over the native rpcd task pipe'

# Force a second batch while a narrow read is already running. All three
# callers must get precisely their own newest complete records.
mv /sbin/logread /sbin/logread.saved
cat >/sbin/logread <<'MIXED_LOGS'
#!/bin/sh
echo x >>/tmp/log-batches
if [ ! -e /tmp/log-gate ]; then
	: >/tmp/log-gate
	sleep 1
fi
awk 'BEGIN { for (i = 1; i <= 540; i++) {
	printf "AdGuardHome[10]: %03d 核心\n", i
	printf "AdGuardHome: %03d 插件\n", i
} }'
MIXED_LOGS
chmod 0755 /sbin/logread
ubus -t 5 call luci.adguardhome get_log '{"source":"core","lines":100}' >/tmp/first-log &
first_log=$!
ucode -e 'import { lstat } from "fs"; for (let i = 0; i < 100 && !lstat("/tmp/log-gate"); i++) sleep(10);'
[ -f /tmp/log-gate ] || fail 'Log batching gate did not engage'
ubus -t 5 call luci.adguardhome get_log '{"source":"plugin","lines":300}' >/tmp/second-log &
second_log=$!
ubus -t 5 call luci.adguardhome get_log '{"source":"both","lines":500}' >/tmp/third-log
wait "$first_log"
wait "$second_log"
mv /sbin/logread.saved /sbin/logread
[ "$(wc -l </tmp/log-batches)" -eq 2 ] || fail 'Unexpected number of live log readers'
check_log_rows() {
	jsonfilter -i "$1" -e "$2" >/tmp/actual-rows
	awk -v tag="$3" -v suffix="$4" -v n="$5" 'BEGIN {
		for (i = 540; i > 540 - n; i--) printf "%s %03d %s\n", tag, i, suffix
	}' >/tmp/expected-rows
	cmp -s /tmp/expected-rows /tmp/actual-rows || fail "Incorrect stream or row limit for $1 $2"
}
check_log_rows /tmp/first-log '@.log' 'AdGuardHome[10]:' 核心 100
check_log_rows /tmp/second-log '@.log' 'AdGuardHome:' 插件 300
check_log_rows /tmp/third-log '@.core.log' 'AdGuardHome[10]:' 核心 500
check_log_rows /tmp/third-log '@.plugin.log' 'AdGuardHome:' 插件 500
echo 'ok - mixed concurrent log limits, sources and UTF-8 across task frames'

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
	[ "$(uci get aghmanager.config.verbose)" = 1 ] &&
	[ "$(uci get aghmanager.luci.redirect)" = none ] || fail 'Settings did not commit'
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
memory=/tmp/luci-app-adguardhome-memory
work=$memory/work
ram=$work/data
backing=/etc/AdGuardHome/data
filters=$ram/filters
mounts() {
	# Pressure fixtures resize /tmp, so compare mount IDs and paths, not options.
	awk '{ print $1, $3, $4, $5 }' /proc/self/mountinfo
}
mounts >/test/initial.mounts
check_mounts() {
	mounts >/test/current.mounts
	cmp -s /test/initial.mounts /test/current.mounts || fail 'RAM operation changed the host mounts'
}
check_ram() {
	check_mounts
	[ "$(uci get aghmanager.config.work_dir)" = /etc/AdGuardHome ] &&
		[ "$(uci get aghmanager.config.config_file)" = "$config" ] &&
		[ "$(uci get aghmanager.luci.run_from_memory)" = 1 ] ||
		fail 'RAM mode changed persistent UCI paths'
	grep -qx 'version=5' "$memory/state" && [ -d "$ram" ] && [ -d "$backing" ] &&
		[ ! "$ram" -ef "$backing" ] && [ ! -e "$memory/backing-data" ] &&
		[ ! -e "$work/AdGuardHome.yaml" ] || fail 'Missing independent v5 data directories'
	ubus -S call service list '{"name":"aghmanager"}' |
		jsonfilter -e '@.aghmanager.instances.adguardhome.command[*]' |
		awk -v config="$config" -v work="$work" '
			NR == 1 && $0 != "/usr/libexec/agh-manager/AdGuardHome" { exit 1 }
			$0 == "--config" { configs++; if (getline != 1 || $0 != config) exit 1 }
			$0 == "--work-dir" { dirs++; if (getline != 1 || $0 != work) exit 1 }
			END { if (configs != 1 || dirs != 1) exit 1 }
		' || fail 'Installed procd command did not separate RAM data from persistent YAML'
}
mkdir -p "$backing/filters"
echo stale >"$backing/filters/.1234.txt5678"
echo keep >"$backing/filters/.1234.txt5678-alt"
chown -R 853:853 "$backing"
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.run_from_memory=1
uci set aghmanager.luci.memory_writeback_interval=0
uci commit aghmanager
/etc/init.d/AdGuardHome start || fail 'RAM startup failed'
/etc/init.d/AdGuardHome install_check || fail 'RAM service verification failed'
check_ram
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
	/^overview_status\(\) [({]/ {
		print
		print "\t: >/tmp/probe-entered"
		print "\tif [ -e /tmp/probe-timeout ]; then"
		print "\t\topen_integration_read_lock || exit 2"
		print "\t\t: >/tmp/probe-lock-held; sleep 12; exit 2"
		print "\tfi"
		print "\t/usr/bin/flock -s -w 5 8 8</tmp/probe-gate || exit 2"
		next
	}
	{ print }
' "$coordinator" >/tmp/probe-script
chmod 0755 /tmp/probe-script
exec 9<>/tmp/probe-gate
/usr/bin/flock -x 9
mount -o bind /tmp/probe-script "$coordinator"
quick=$(ubus -t 5 call luci.adguardhome get_overview '{"poll":true}' 9>&-)
[ ! -e /tmp/probe-entered ] &&
	[ "$(jsonfilter -s "$quick" -e '@.config.web.port')" = 3000 ] &&
	[ -z "$(jsonfilter -s "$quick" -e '@._poll')" ] ||
	fail 'Unchanged periodic poll missed the validated probe or exposed the internal snapshot'
: >/tmp/probe-timeout
response=$(ubus -t 5 call luci.adguardhome get_overview 9>&-)
[ -e /tmp/probe-lock-held ] &&
	[ "$(jsonfilter -s "$response" -e '@.status.dns_integration')" = unknown ] &&
	/usr/bin/flock -x -w 1 /var/lock/AdGuardHome-integration.lock /bin/busybox true ||
	fail 'A timed-out probe continued holding the integration lock'
rm /tmp/probe-timeout /tmp/probe-entered
echo 'ok - periodic poll reused live state and timed-out overview released its process group lock'
ubus -t 5 call luci.adguardhome get_overview 9>&- >/tmp/probe-response &
probing=$!
sleep 1
[ -e /tmp/probe-entered ] && [ ! -s /tmp/probe-response ] || fail 'Probe gate did not engage'
umount "$coordinator"
[ "$(ubus -t 1 call luci.adguardhome get_settings_update "{\"token\":\"$token\"}" |
	jsonfilter -e '@.state')" = done ] || fail 'Overview regressed a completed job'
revision=$(ubus -t 1 call luci.adguardhome get_settings | jsonfilter -e '@.revision')
uci set aghmanager.luci.memory_writeback_interval=17
uci set aghmanager.config.work_dir=/etc/staged-agh
uci set aghmanager.config.config_file=/etc/staged-agh/AdGuardHome.yaml
staged=$(uci changes aghmanager)
snapshot=$(ubus -t 1 call luci.adguardhome get_settings)
[ "$(jsonfilter -s "$snapshot" -e '@.revision')" = "$revision" ] &&
	[ "$(ubus -t 1 call luci.adguardhome get_yaml | jsonfilter -e '@.path')" = "$config" ] &&
	[ -n "$(ubus -t 1 call luci.adguardhome set_settings "$snapshot" | jsonfilter -e '@.error')" ] ||
	fail 'Pending UCI affected the runtime revision, YAML path or write protection'
echo staged-test >"$ram/ui-writeback"
chown 853:853 "$ram/ui-writeback"
[ ! -e "$backing/ui-writeback" ] || fail 'UI write-back fixture reached disk prematurely'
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
[ "$(cat "$backing/ui-writeback")" = staged-test ] &&
	[ "$(uci changes aghmanager)" = "$staged" ] ||
	fail 'LuCI pending settings redirected write-back or changed during the copy'
status=$(ubus -t 5 call luci.adguardhome get_overview)
[ "$(jsonfilter -s "$status" -e '@.status.pending_uci')" = true ] &&
	[ "$(jsonfilter -s "$status" -e '@.status.memory_active')" = true ] &&
	[ "$(jsonfilter -s "$status" -e '@.config.dns_port')" = 53335 ] ||
	fail 'Overview did not distinguish the committed runtime from pending settings'
uci revert aghmanager
echo 'ok - runtime and LuCI write-back use committed settings, preserving pending UCI'
wrong_method get_settings_update "$wb"
wrong_method get_yaml_update "$token"
[ "$(ubus -t 5 call luci.adguardhome get_overview | jsonfilter -e '@.config.web.port')" = 3000 ] ||
	fail 'Management listener was not restored after write-back'
echo 'ok - live overview, concurrent submission, typed tokens and asynchronous RAM preflight'
file=$ram/test-writeback
disk=$backing/test-writeback
# Verify pending UCI cannot redirect the pressure check away from the live
# data directory. Keep the integration lock busy, as during a long write-back.
# Only the isolated namespace observes the simulated low RAM.
exec 9>>/var/lock/AdGuardHome-integration.lock
/usr/bin/flock -x -w 5 9 || fail 'Could not hold the integration lock'
printf 'MemTotal: 131072 kB\nMemAvailable: 512 kB\n' >/tmp/low-memory
log=$ram/querylog.json
echo probe >"$log.1"
chown 853:853 "$log.1"
uci set aghmanager.config.work_dir=/tmp/uncommitted
mount -o bind /tmp/low-memory /proc/meminfo
attempt=0
while [ -e "$log.1" ] && [ "$attempt" -lt 42 ]; do
	attempt=$((attempt + 1))
	sleep 1
done
umount /proc/meminfo
uci revert aghmanager.config.work_dir
[ ! -e "$log.1" ] || fail 'Live query log guard stalled behind the integration lock or pending UCI'
exec 9>&-
# The unlink may complete just before the monitor emits its syslog record.
attempt=0
while :; do
	reply=$(ubus -t 2 call luci.adguardhome get_log '{"source":"plugin","lines":100}')
	jsonfilter -s "$reply" -e '@.log' | grep -F "Low space: removed $log.1" >/dev/null && break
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
[ ! -e "$backing/filters/987654321.txt.old" ] && [ ! -e "$backing/filters/.1234.txt5678" ] &&
	[ "$(cat "$backing/filters/.1234.txt5678-alt")" = keep ] || fail 'Unexpected rule cleanup'
[ ! -e "$memory" ] && [ "$(cat "$disk")" = stopped ] ||
	fail 'RAM stop did not persist data and retire the runtime'
check_mounts

# A direct call does not exercise ash's saved descriptors at the timer
# boundary. Use the installed procd command and two real one-minute rounds.
uci set aghmanager.luci.memory_writeback_interval=1
uci commit aghmanager
/etc/init.d/AdGuardHome start || fail 'Scheduled RAM startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Scheduled service was not ready'
check_ram
[ "$(cat "$file")" = stopped ] || fail 'RAM restart lost the previous checkpoint'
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
		# Change both the requested location and the interval in the CLI
		# overlay. Manual and scheduled copies must still reach the active
		# generation, without committing or reverting those changes.
		uci set aghmanager.luci.memory_writeback_interval=17
		uci set aghmanager.config.work_dir=/mnt/uncommitted
		uci set aghmanager.luci.run_from_memory=0
		uci set aghmanager.config.enabled=0
		staged=$(uci changes aghmanager)
		saved=$(sha256sum /etc/config/aghmanager)
		echo manual >"$file"
		/etc/init.d/AdGuardHome memory_writeback || fail 'Manual copy after timer failed'
		[ "$(cat "$disk")" = manual ] || fail 'Manual copy after timer lost data'
	fi
done
/etc/init.d/AdGuardHome stop || fail 'Stop after scheduled write-back failed'
[ "$(cat "$disk")" = second ] || fail 'Last timer result was not durable'
[ ! -e /mnt/uncommitted ] && [ ! -e "$memory" ] &&
	[ "$(sha256sum /etc/config/aghmanager)" = "$saved" ] &&
	[ "$(uci changes aghmanager)" = "$staged" ] || fail 'Staged workdir or timer edit was applied or lost'
uci revert aghmanager
echo 'ok - two real timer deadlines, manual copy, lock release and stop with staged options'

# Simulate the writer exiting just before a guard tick on an exhausted
# private /tmp. No watchdog marker can be created until the log is removed.
uci set aghmanager.luci.memory_writeback_interval=0
uci commit aghmanager
/etc/init.d/AdGuardHome start || fail 'Recovery fixture startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Recovery fixture was not ready'
# A replacement of the jailed process must invalidate the old binding.
# Reconcile uses the same locked path as the periodic monitor.
binding=/var/run/luci-app-adguardhome/querylog-runtime
IFS='|' read -r original rest <"$binding"
writer="${original%%:*}"
[ -n "$writer" ] && [ "/proc/$writer/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] ||
	fail 'Missing initial log writer'
# The core's own switch rewrites YAML atomically. No other fingerprint
# change can take this recovery path. An explicit pause defeats a warm poll.
paused=/var/run/luci-app-adguardhome/querylog-paused
# Freeze only the isolated guard so its next successful tick cannot
# clear the synthetic marker. Exercise a contended overview read.
guard=$(ubus call service list '{"name":"AdGuardHome"}' |
	jsonfilter -e '@.AdGuardHome.instances.querylog_monitor.pid')
[ -n "$guard" ] && [ "$guard" -gt 1 ] && kill -STOP "$guard" || fail 'Missing guard'
exec 9<>/var/lock/AdGuardHome-integration.lock
/usr/bin/flock -x -w 5 9 || fail 'Missing integration lock'
tick=/var/run/luci-app-adguardhome/querylog-tick
IFS=' ' read -r now rest </proc/uptime
printf '%-16s\n' "$((${now%%.*} - 36))" >"$tick"
ubus -t 5 call luci.adguardhome get_overview '{"poll":true}' 9>&- >/tmp/guard-status
[ "$(jsonfilter -i /tmp/guard-status -e '@.status.querylog_paused')" = true ] &&
	[ "$(jsonfilter -i /tmp/guard-status -e '@.status.dns_integration')" = unknown ] ||
	fail 'A busy overview hid an expired heartbeat without a pause marker'
printf '%-16s\n' "${now%%.*}" >"$tick"
: >"$paused"
ubus -t 5 call luci.adguardhome get_overview '{"poll":true}' 9>&- >/tmp/guard-status
exec 9>&-
[ "$(jsonfilter -i /tmp/guard-status -e '@.status.dns_integration')" = unknown ] ||
	fail 'Busy overview used a stale DNS result'
[ "$(jsonfilter -i /tmp/guard-status -e '@.status.querylog_paused')" = true ] ||
	fail 'Warm poll hid suspended log protection'
if /etc/init.d/AdGuardHome install_check; then fail 'Install missed paused protection'; fi
rm -f "$paused"
kill -CONT "$guard"
wget -q -O- --header='Authorization: Basic YWRtaW46YWRtaW4=' --header='Content-Type: application/json' \
	--post-data='{"enabled":false,"duration":0}' http://127.0.0.1:3000/control/protection >/dev/null ||
	fail 'Could not toggle the running core protection setting'
grep -qx '  protection_enabled: false' "$config" || fail 'The core did not persist the toggle'
kill -KILL "$writer"
sleep 8
"$coordinator" isrunning || fail 'procd failed to recover the test writer'
/etc/init.d/AdGuardHome reconcile || fail 'Writer reconciliation failed'
IFS='|' read -r replacement rest <"$binding"
[ "$replacement" != "$original" ] &&
	[ "/proc/${replacement%%:*}/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] ||
	fail 'Replaced core retained an obsolete log binding'
/etc/init.d/AdGuardHome install_check || fail 'Recovered writer was not ready'
check_ram
grep -qx '  protection_enabled: false' "$config" || fail 'Lost core protection setting during recovery'
echo 'ok - restored a verified query log binding after procd respawn'
/usr/share/luci-app-adguardhome/aghmanager stop || fail 'Unable to stop isolated writer'
sleep 1
[ "$("$coordinator" isrunning)" = 'not run' ] || fail 'Writer was still running'
echo recover >"$file"
mount -t tmpfs -o remount,size=32m tmpfs /tmp || fail 'Could not limit private tmpfs'
: >"$log"
chown 853:853 "$log"
dd if=/dev/zero of="$log" bs=4096 count=8200 2>/dev/null || :
[ "$(df -Pk /tmp | awk 'NR == 2 { print $4 }')" = 0 ] || fail 'tmpfs did not fill'
/etc/init.d/AdGuardHome stop || fail 'Could not recover from full tmpfs with no writer'
[ ! -e "$memory" ] && [ "$(cat "$disk")" = recover ] ||
	fail 'Full tmpfs stop did not persist ordinary data and retire the runtime'
# Also hit the interval before the live monitor runs, with the writer still
# active. shutdown must create room for final database writes and the copy.
/etc/init.d/AdGuardHome start || fail 'Live shutdown fixture startup failed'
/etc/init.d/AdGuardHome install_check || fail 'Live shutdown fixture not ready'
echo burst >"$file"
: >"$log.1"
chown 853:853 "$log.1"
dd if=/dev/zero of="$log.1" bs=4096 count=8200 2>/dev/null || :
[ "$(df -Pk /tmp | awk 'NR == 2 { print $4 }')" = 0 ] || fail 'Write-back tmpfs did not fill'
/etc/init.d/AdGuardHome memory_writeback || fail 'Immediate write-back failed on full tmpfs'
[ ! -e "$log.1" ] && [ "$(cat "$disk")" = burst ] ||
	fail 'Immediate write-back did not free rotation and save ordinary data'
echo 'ok - immediate live write-back after full tmpfs without waiting for the guard'
echo shutdown >"$file"
uci set aghmanager.luci.memory_writeback_interval=17
staged=$(uci changes aghmanager)
: >"$log.1"
chown 853:853 "$log.1"
dd if=/dev/zero of="$log.1" bs=4096 count=8200 2>/dev/null || :
[ "$(df -Pk /tmp | awk 'NR == 2 { print $4 }')" = 0 ] || fail 'Live tmpfs did not fill'
/etc/init.d/AdGuardHome shutdown || fail 'Shutdown failed after live tmpfs burst'
[ ! -e "$memory" ] && [ "$(cat "$disk")" = shutdown ] ||
	fail 'Live full tmpfs shutdown did not persist ordinary data and retire the runtime'
[ "$(uci changes aghmanager)" = "$staged" ] || fail 'Full tmpfs shutdown changed pending UCI'
uci revert aghmanager
echo 'ok - active shutdown after full tmpfs, ordinary files committed'

# Test the installed OpenWrt procd/ujail resolver and the target APK's own
# pre-commit hook. A bind mount prevents the atomic DHCP replacement.
mount -t tmpfs -o remount,size=128m tmpfs /tmp
uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set aghmanager.luci.redirect=dnsmasq-upstream
uci commit aghmanager
# A successful procd request does not guarantee that the newly launched
# frontend can actually claim the configured port.
/usr/sbin/dnsmasq -k -u root -g root -C /dev/null -R -p 5053 >/tmp/holder.log 2>&1 &
holder=$!
sleep 1
kill -0 "$holder" || fail 'Port conflict fixture did not start'
if "$coordinator" start; then fail 'Accepted a foreign DNS listener after failed restart'; fi
kill "$holder"
wait "$holder" || :
/etc/init.d/dnsmasq stop
"$coordinator" stop || fail 'Failed to retire rejected takeover'
"$coordinator" start || fail 'Could not activate dnsmasq upstream'
"$coordinator" install_check || fail 'Custom loopback-only DNS listener not recognized'
check_ram
nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'No live frontend before uninstall'
remove_plugin() {
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no del luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn
}
dns_service_pids() {
	ubus -S call service list '{"name":"aghmanager"}' | jsonfilter -e '@.aghmanager.instances.adguardhome.pid'
	ubus -S call service list '{"name":"AdGuardHome"}' | jsonfilter \
		-e '@.AdGuardHome.instances.monitor.pid' -e '@.AdGuardHome.instances.querylog_monitor.pid'
}
original_pids=$(dns_service_pids)
dns_supervisor() {
	ubus -S call service list '{"name":"dnsmasq"}' | jsonfilter -e '@.dnsmasq.instances[*].pid'
}
original_frontend=$(dns_supervisor)
original_owner=$(uci -q get aghmanager.luci.managed_dnsmasq_owner)
"$coordinator" do_redirect 1 || fail 'Repeated takeover failed'
[ "$(dns_supervisor)" = "$original_frontend" ] &&
	[ "$(uci -q get aghmanager.luci.managed_dnsmasq_owner)" = "$original_owner" ] ||
	fail 'Repeated healthy takeover restarted dnsmasq or rewrote ownership'
mv /etc/init.d/dnsmasq /test/dnsmasq-real
if remove_plugin >/tmp/missing-script.log 2>&1; then fail 'Uninstall ignored a missing dnsmasq service script'; fi
printf '#!/bin/sh\nexit 0\n' >/etc/init.d/dnsmasq
chmod 755 /etc/init.d/dnsmasq
if "$coordinator" stop; then fail 'Accepted an unchanged resolver after a fake restart'; fi
mv /test/dnsmasq-real /etc/init.d/dnsmasq
[ "$(dns_service_pids)" = "$original_pids" ] && "$coordinator" install_check ||
	fail 'Failed withdrawal disturbed the working service'
echo 'ok - idempotent takeover and verified resolver service replacement'
mount -o bind /etc/config/dhcp /etc/config/dhcp
if remove_plugin >/tmp/refused.log 2>&1; then fail 'APK removed a plugin with blocked DHCP recovery'; fi
grep -q 'Removal blocked' /tmp/refused.log || fail 'APK did not reach the removal guard'
[ "$(dns_service_pids)" = "$original_pids" ] && "$coordinator" install_check ||
	fail 'Blocked removal disturbed the supervised core or monitor'
nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'Blocked uninstall left DNS unavailable'
umount /etc/config/dhcp
echo 'ok - explicit APK removal aborts before losing a live DNS frontend or core'

# The UCI name has changed without reloading the still-live old instance.
# The original upstream file is no longer usable. The service request
# succeeds but dnsmasq exits asynchronously. Re-arm the prior working route.
uci rename 'dhcp.@dnsmasq[0]=renamed'
uci commit dhcp
mv /tmp/resolv.conf.d /tmp/hidden-resolver
if remove_plugin >/tmp/async-failed.log 2>&1; then fail 'APK ignored a failed async DNS restart'; fi
grep -q 'Removal blocked' /tmp/async-failed.log || fail 'Asynchronous failure did not block removal'
[ "$(dns_service_pids)" = "$original_pids" ] && "$coordinator" install_check ||
	fail 'Asynchronous DNS failure lost the recovery state or original service'
nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'Working DNS route was not restored'
ubus -S call service list '{"name":"dnsmasq"}' |
	jsonfilter -e '@.dnsmasq.instances.renamed.pid' >/dev/null || fail 'Renamed frontend was not reloaded'
mv /tmp/hidden-resolver /tmp/resolv.conf.d
echo 'ok - asynchronous DNS failure blocks removal and restores the verified previous upstream'

# Trigger a normal monitor pass while procd is still waiting to respawn.
IFS='|' read -r previous rest <"$binding"
kill -KILL "${previous%%:*}"
sleep 1
"$coordinator" reconcile || fail 'Failed to reconcile during procd respawn'
"$coordinator" install_check || fail 'DNS and log binding did not recover in the same pass'

# APK can leave the main package installed as a language dependency.
main_only() {
	apk --allow-untrusted --network=no --repositories-file /dev/null \
		--repository /test/packages.adb --sync=no "$@" luci-app-adguardhome-manager
}
main_only del >/tmp/retained.log 2>&1 || fail 'Retained dependency transaction failed'
apk info -e luci-app-adguardhome-manager >/dev/null && "$coordinator" install_check ||
	fail 'APK kept the main package but left the running service stopped'
main_only add >/tmp/explicit.log 2>&1 || fail 'Could not restore explicit APK dependency'
IFS='|' read -r previous rest <"$binding"
kill -KILL "${previous%%:*}"
sleep 1
main_only del >/tmp/retained-respawn.log 2>&1 || fail 'Retained dependency transaction during respawn failed'
"$coordinator" install_check || fail 'Retained APK lost a supervised core during respawn'
main_only add >/tmp/explicit.log 2>&1 || fail 'Could not restore dependency after respawn'
/etc/init.d/dnsmasq stop
sleep 1
if pidof dnsmasq >/dev/null; then fail 'Explicitly stopped resolver remained alive'; fi
"$coordinator" stop || fail 'Failed to withdraw a manually stopped DNS frontend'
sleep 1
if pidof dnsmasq >/dev/null; then fail 'Withdrawal restarted a manually stopped resolver'; fi
main_only del >/tmp/kept-stopped.log 2>&1 || fail 'Stopped dependency transaction failed'
[ "$("$coordinator" isrunning)" = 'not run' ] || fail 'APK started a manually stopped service'
main_only add >/tmp/explicit.log 2>&1 || fail 'Could not restore explicit APK dependency'
"$coordinator" start && "$coordinator" install_check || fail 'Recovery after retained transaction failed'
echo 'ok - retained dependency restores only a pre-stopped service and respects manual DNS stop'

# A valid YAML larger than free tmpfs must not cause the monitor to revoke
# the working upstream. Leave the real configuration untouched underneath.
(
	umask 077
	awk 'BEGIN { for (i = 0; i < 4700; i++) print "# 0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789" }
		{ print }' "$config" >/test/large-yaml
	[ "$(wc -c </test/large-yaml)" -le 524288 ] || fail 'DNS pressure YAML exceeds the supported size'
	mount -o bind /test/large-yaml "$config"
	trap 'rm -f /tmp/dns-pressure; umount "$config"; mount -t tmpfs -o remount,size=128m tmpfs /tmp; rm -f /test/large-yaml' EXIT
	mount -t tmpfs -o remount,size=32m tmpfs /tmp
	free=$(df -Pk /tmp | awk 'NR == 2 { print $4 }')
	[ "$free" -gt 256 ] || fail 'Not enough tmpfs for DNS pressure fixture'
	dd if=/dev/zero of=/tmp/dns-pressure bs=1024 count=$((free - 256)) 2>/dev/null
	"$coordinator" reconcile && "$coordinator" install_check ||
		fail 'Large active YAML withdrew the live upstream under tmpfs pressure'
	nslookup localhost. 127.0.0.1:5053 >/dev/null || fail 'No live DNS frontend during pressure'
)
echo 'ok - DNS takeover survived a YAML larger than free tmpfs'

# The pending setting must survive withdrawal of the committed upstream.
uci set aghmanager.luci.memory_writeback_interval=17
pending=$(uci changes aghmanager)
mv /etc/init.d/dnsmasq /test/dnsmasq-real
printf '#!/bin/sh\nexit 1\n' >/etc/init.d/dnsmasq
chmod 755 /etc/init.d/dnsmasq
/usr/share/luci-app-adguardhome/aghmanager stop
sleep 1
if "$coordinator" reconcile; then fail 'Failed DNS restoration passed during a staged edit'; fi
if uci -q get dhcp.renamed.luci_adguardhome_owner; then fail 'Staged fixture missed committed withdrawal'; fi
mv /test/dnsmasq-real /etc/init.d/dnsmasq
"$coordinator" reconcile || fail 'Dead upstream was not withdrawn during a staged edit'
restored_frontend=$(dns_supervisor)
"$coordinator" reconcile && [ "$restored_frontend" = "$(dns_supervisor)" ] ||
	fail 'Retried an already verified withdrawal'
[ "$(uci changes aghmanager)" = "$pending" ] || fail 'Lost staged plugin edit'
if uci -q get 'dhcp.@dnsmasq[0].luci_adguardhome_owner' ||
	uci -q get 'dhcp.@dnsmasq[0].server'; then fail 'Dead upstream remained in DHCP'; fi
# OpenWrt can leave the previous name's unused file after a UCI rename.
[ -n "$(pidof dnsmasq)" ] && [ -s /var/etc/dnsmasq.conf.renamed ] || fail 'Restored resolver did not start'
if grep -qF 'server=127.0.0.1#53335' /var/etc/dnsmasq.conf.renamed; then fail 'Stale runtime DNS upstream'; fi
uci revert aghmanager
"$coordinator" stop || fail 'Deferred DNS marker cleanup failed'
"$coordinator" start || fail 'Could not reactivate after staged edit'
"$coordinator" install_check || fail 'Resolver did not recover after staged edit'
uci delete 'dhcp.@dnsmasq[0]'
uci commit dhcp
if "$coordinator" stop; then fail 'Forgot the deleted instance while its daemon was serving'; fi
"$coordinator" isrunning || fail 'Lost the core before its old frontend exited'
/etc/init.d/dnsmasq restart
"$coordinator" stop || fail 'Could not retire a verified empty resolver configuration'
if uci -q get aghmanager.luci.managed_dnsmasq_upstream; then fail 'Stale recovery marker'; fi
remove_plugin >/tmp/removed.log 2>&1 || fail 'Clean APK removal retry failed'
if apk info -e luci-app-adguardhome-manager >/dev/null 2>&1 || grep -q 'exited with error' /tmp/removed.log; then
	fail 'Removal retry left the plugin installed or reported a script failure'
fi
check_mounts
[ ! -e "$memory" ] && [ "$(cat "$disk")" = shutdown ] || fail 'Removal lost disk data or retained RAM'
echo 'ok - staged edits, dead upstream, deleted instance and successful APK retry'
echo 'TARGET_APK_OK install=real acl=guest,reader,writer rpcd=deferred ram=live,stopped,timer,full'
DRIVER

# No host services, mounts or interfaces are visible to the installed scripts.
timeout --kill-after=3s 410s unshare --mount --pid --net --fork --kill-child bash -ec '
	mount --make-rprivate /
	if [[ ${AGH_SCENARIO:-} == overlay ]]; then
		# Separate filesystems force real layer device numbers with xino off.
		dir=${1%/*}
		mkdir "$dir"/{lower,work,merged}
		mount -t tmpfs -o size=4m tmpfs "$dir/lower"
		mkdir -p "$dir/lower/etc/AdGuardHome/data"
		echo lower >"$dir/lower/etc/AdGuardHome/data/lower.txt"
		chown -R 853:853 "$dir/lower/etc/AdGuardHome"
		mkdir -p -m 0700 "$dir/lower/root/.luci-app-adguardhome" "$1/root/.luci-app-adguardhome"
		mount -t overlay -o "lowerdir=$dir/lower,upperdir=$1,workdir=$dir/work,xino=${AGH_OVERLAY_XINO:-off}" overlay "$dir/merged"
		set -- "$dir/merged"
	else
		mount --bind "$1" "$1"
	fi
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

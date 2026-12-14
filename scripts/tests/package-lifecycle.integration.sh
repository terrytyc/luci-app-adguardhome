#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Native APK -> platform defaults -> real coordinator/procd/core -> verification.
set -Eeuo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
package=$repo/luci-app-adguardhome
runtime=${TARGET_ROOT:-${ADGUARDHOME_TEST_UCI_ROOT:-${SDK:-/root/sdk-x86-64}/staging_dir/target-x86_64_musl/root-x86}}
apk=${APK_BIN:-${SDK:-/root/sdk-x86-64}/staging_dir/host/bin/apk}
busybox=${STATIC_BUSYBOX:-$(command -v busybox)}
[[ $(id -u) == 0 && -x $apk && -x $runtime/usr/bin/AdGuardHome && -f $runtime/etc/rc.common ]] || {
	printf 'Package lifecycle integration requires root and the pinned full test runtime\n' >&2; exit 1;
}
temporary=$(mktemp -d /tmp/adguardhome-package-lifecycle.XXXXXX)
trap 'rm -rf -- "$temporary"' EXIT
root=$temporary/root
mkdir -p "$root"/{bin,sbin,lib,usr/bin,usr/lib,usr/share/libubox,etc/init.d,etc/config,etc/rc.d,dev,proc,tmp,root}
ln -s tmp "$root/var"
cp -P "$runtime/lib"/*.so* "$root/lib/"
cp -a "$runtime/lib/functions.sh" "$runtime/lib/functions" "$runtime/lib/config" "$root/lib/"
cp -a "$runtime/usr/lib/ucode" "$root/usr/lib/"
cp -P "$runtime/usr/lib"/*.so* "$root/usr/lib/"
cp "$runtime/sbin/"{uci,procd,ubusd,ujail,validate_data} "$root/sbin/"
cp "$runtime/usr/bin/"{ucode,AdGuardHome,jshn,jsonfilter} "$root/usr/bin/"
mkdir -p "$root/usr/sbin"
if [[ -x $runtime/usr/sbin/dnsmasq ]]; then
	cp "$runtime/usr/sbin/dnsmasq" "$root/usr/sbin/"
else
	tar -xpzf "$runtime/../rootfs.tar.gz" -C "$root" ./usr/sbin/dnsmasq
fi
cp "$runtime/usr/bin/util-linux-flock" "$root/usr/bin/flock"
cp "$runtime/bin/ubus" "$root/bin/"
if [[ -f ${apk%/*}/.apk.bin ]]; then
	mkdir -p "$root/opt/apk-test/lib"
	cp "${apk%/*}/.apk.bin" "$root/opt/apk-test/apk"
	cp -L "${apk%/*}/../lib/"{ld-linux-x86-64.so.2,libc.so.6,libpthread.so.0} "$root/opt/apk-test/lib/"
	printf '#!/bin/sh\nexec /opt/apk-test/lib/ld-linux-x86-64.so.2 --library-path /opt/apk-test/lib /opt/apk-test/apk "$@"\n' > "$root/sbin/apk"
	chmod 0755 "$root/sbin/apk"
else
	cp "$apk" "$root/sbin/apk"
fi
cp "$runtime/usr/share/libubox/jshn.sh" "$root/usr/share/libubox/"
cp "$runtime/etc/"{rc.common,hosts} "$root/etc/"
printf '\n192.0.2.43 upgrade.test\n' >> "$root/etc/hosts"
cp -a "$runtime/etc/capabilities" "$root/etc/"
cp "$runtime/etc/init.d/adguardhome" "$root/etc/init.d/"
cp "$runtime/etc/config/"{adguardhome,firewall,dhcp} "$root/etc/config/"
cp "$busybox" "$root/bin/busybox-static"
chroot "$root" /bin/busybox-static --install -s /bin
# Never write through applet links: replace the link itself before copying.
rm -f "$root/bin/busybox" "$root/bin/sh" "$root/bin/bash"
cp "$runtime/bin/busybox" "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
# Host bash drives the test. Use the target applets and musl rsync for data.
cp /bin/bash "$root/bin/bash"
cp "$runtime/usr/bin/rsync" "$root/usr/bin/rsync"
while IFS= read -r library; do
	cp -L --parents "$library" "$root"
done < <(ldd /bin/bash | awk '$2 == "=>" && $3 ~ /^\// { print $3 } $1 ~ /^\// && $1 !~ /:$/ { print $1 }')
for applet in setsid sha256sum du find head xargs; do ln -s /bin/busybox "$root/usr/bin/$applet"; done
ln -s /bin/busybox "$root/sbin/start-stop-daemon"
mknod "$root/dev/null" c 1 3
mknod "$root/dev/urandom" c 1 9
chmod 0666 "$root/dev/null" "$root/dev/urandom"
printf 'root:x:0:0:root:/root:/bin/sh\nadguardhome:x:853:853:AdGuard Home:/var/lib/adguardhome:/bin/false\n' > "$root/etc/passwd"
printf 'root:x:0:\nadguardhome:x:853:\n' > "$root/etc/group"
# RPC module reload is outside this service lifecycle; no auth daemon is started.
printf '#!/bin/sh\n[ "$1" = reload ]\n' > "$root/etc/init.d/rpcd"
chmod 0755 "$root/etc/init.d/rpcd"

{
	printf 'PKG_NAME:=luci-app-adguardhome\ninclude %s/scripts/*.mk\n' "$package"
	awk '/^define / { copying=1 } copying { print } /^endef$/ { copying=0 }' "$package/Makefile"
	for phase in preinst postinst prerm postrm; do
		printf '$(file >%s/%s,$(Package/$(PKG_NAME)/%s))\n' "$temporary" "$phase" "$phase"
	done
	printf 'all:; @:\n'
} > "$temporary/hooks.make"
make --no-print-directory -s -f "$temporary/hooks.make"
for phase in postinst prerm; do
	{
		printf '#!/bin/sh\nexport root="" pkgname=luci-app-adguardhome\n. /lib/functions.sh\n'
		[[ $phase != postinst ]] || printf 'add_group_and_user\n'
		printf 'default_%s\n' "$phase"
		cat "$temporary/$phase"
	} > "$temporary/$phase-platform"
done
cat > "$temporary/post-upgrade" <<'POST'
#!/bin/sh
export PKG_UPGRADE=1
# Observe the stopped-core checkpoint before default_postinst starts the new
# coordinator. Its startup copy must not hide a missing pre-upgrade write.
if [ -f /tmp/luci-app-adguardhome-memory/backing-data/upgrade-cwd/sentinel ]; then
	cmp /etc/AdGuardHome/data/upgrade-cwd/sentinel \
		/tmp/luci-app-adguardhome-memory/backing-data/upgrade-cwd/sentinel &&
		touch /tmp/upgrade-checkpoint-ok
fi
POST
cat "$temporary/postinst-platform" >> "$temporary/post-upgrade"
{ printf '#!/bin/sh\nexport PKG_UPGRADE=1\n'; cat "$temporary/preinst"; } > "$temporary/pre-upgrade"
for revision in 1 2 3 4 5; do
	payload=$temporary/payload-$revision
	mkdir -p "$payload/lib/apk/packages"
	# Mirror SDK packaging. The checkout belongs to the unprivileged CI
	# runner, while the installed template and its ancestors belong to root.
	cp -a --no-preserve=ownership "$package/root/." "$payload/"
	[[ $(stat -c '%u:%g' "$payload/usr/share/luci-app-adguardhome/default.yaml") == 0:0 ]]
	for path in etc/init.d/AdGuardHome etc/uci-defaults/40_luci-AdGuardHome; do
		awk -v helper_dir="$package/scripts" -f "$package/scripts/expand-helpers.awk" \
			"$package/root/$path" > "$payload/$path"
	done
	awk -f "$package/scripts/querylog-monitor.awk" "$payload/etc/init.d/AdGuardHome" \
		> "$payload/usr/share/luci-app-adguardhome/querylog-monitor.sh"
	awk -v coordinator=1 -f "$package/scripts/querylog-monitor.awk" "$payload/etc/init.d/AdGuardHome" \
		> "$payload/usr/share/luci-app-adguardhome/monitor.sh"
	printf '/etc/init.d/AdGuardHome\n/etc/uci-defaults/40_luci-AdGuardHome\n' > "$payload/lib/apk/packages/luci-app-adguardhome.list"
	# Keep package networking out of the fixture; all DNS and HTTP checks use
	# actual listening sockets in a private network namespace.
	python3 - "$payload/usr/share/luci-app-adguardhome/default.yaml" <<'PY'
import sys, yaml
path = sys.argv[1]
with open(path) as stream:
    config = yaml.safe_load(stream)
config['filters'] = []
with open(path, 'w') as stream:
    yaml.safe_dump(config, stream, sort_keys=False)
PY
	mkdir -p "$payload/etc/AdGuardHome"
	cp "$payload/usr/share/luci-app-adguardhome/default.yaml" "$payload/etc/AdGuardHome/AdGuardHome.yaml"
	printf '/etc/AdGuardHome/AdGuardHome.yaml\n/root/.luci-app-adguardhome/\n' > "$payload/lib/apk/packages/luci-app-adguardhome.conffiles"
	printf '/etc/AdGuardHome/AdGuardHome.yaml %s\n' "$(sha256sum "$payload/etc/AdGuardHome/AdGuardHome.yaml" | cut -d ' ' -f 1)" > "$payload/lib/apk/packages/luci-app-adguardhome.conffiles_static"
	find "$payload" -type d -exec chmod 0755 {} +
	find "$payload" -type f -exec chmod 0644 {} +
	chmod 0755 "$payload/etc/init.d/AdGuardHome" "$payload/etc/uci-defaults/40_luci-AdGuardHome" \
		"$payload/etc/hotplug.d/acme/95-AdGuardHome" "$payload/lib/apk/commit_hooks.d/90-luci-app-adguardhome"
	chmod 0700 "$payload/etc/AdGuardHome"
	chmod 0600 "$payload/etc/AdGuardHome/AdGuardHome.yaml"
	"$apk" mkpkg --info name:luci-app-adguardhome --info "version:$revision-r0" --info arch:noarch \
		--files "$payload" --script "pre-install:$temporary/preinst" --script "pre-upgrade:$temporary/pre-upgrade" \
		--script "post-install:$temporary/postinst-platform" --script "post-upgrade:$temporary/post-upgrade" \
		--script "pre-deinstall:$temporary/prerm-platform" --script "post-deinstall:$temporary/postrm" \
		--output "$temporary/package-$revision.apk" >/dev/null
done

cat > "$temporary/apply.uc" <<'UC'
import * as uloop from 'uloop';
let methods = loadfile('/usr/share/rpcd/ucode/luci.adguardhome', { raw_mode: true })()['luci.adguardhome'];
uloop.init();
if (ARGV[0] == 'template') {
	let yaml = methods.get_yaml.call();
	let reset = methods.reset_yaml.call({ args: { sha256: yaml.sha256 } });
	if (!reset.content) die(sprintf('Template load failed: %J', reset.error));
	let submit = methods.set_yaml.call({ args: { sha256: yaml.sha256, content: reset.content } });
	if (!submit.accepted) die(sprintf('Template submission failed: %J', submit));
	for (let i = 0; i < 450; i++) {
		let timer = uloop.timer(100, function() { uloop.end(); });
		uloop.run();
		let status = methods.get_yaml_update.call({ args: { token: submit.token } });
		if (status.error || (status.state == 'done' && !status.ok))
			die(sprintf('Template migration failed: %J', status));
		if (status.state == 'done') {
			let saved = methods.get_yaml.call();
			if (saved.path != yaml.path || !status.sha256 || saved.content_sha256 != status.sha256)
				die('Final YAML digest/path did not match the migration result');
			exit(0);
		}
	}
	die('Template worker did not finish');
}
let settings = methods.get_settings.call();
if (ARGV[2]) settings.work_dir = ARGV[2];
settings.force_restart = ARGV[0] == '1';
let job = methods.set_settings.call({ args: settings });
if (!job.accepted) die(sprintf('Settings submission failed: %J', job));
let complete = false;
for (let attempt = 0; attempt < 300; attempt++) {
	let timer = uloop.timer(100, function() { uloop.end(); });
	uloop.run();
	let result = methods.get_settings_update.call({ args: { token: job.token } });
	if (result.error) die(sprintf('Settings polling failed: %J', result));
	if (result.state == 'done') {
		if (!result.ok || result.restarted != (ARGV[1] == '1'))
			die(sprintf('Unexpected settings result: %J', result));
		complete = true;
		break;
	}
}
if (!complete) die('Settings worker did not finish');
UC

cat > "$temporary/driver.sh" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
root=$1 apk=$2 temporary=$3
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	run /bin/ubus call service list > "$temporary/failed-services.log" || true
	run /bin/ps w > "$temporary/failed-processes.log" || true
	cat "$temporary/"*.log "$root/tmp/system.log" >&2; exit 1
}
run() { chroot "$root" "$@"; }
run_apk() {
	"$apk" --root "$root" --arch x86_64 --allow-untrusted --network=no \
		--repositories-file /dev/null --sync=no "$@" > "$temporary/apk.log" 2>&1 || fail 'APK transaction failed'
	! grep -q 'exited with error' "$temporary/apk.log" || fail 'APK package script failed'
}
apply_settings() {
	run /usr/bin/ucode /test/apply.uc "$@" > "$temporary/apply.log" 2>&1 || fail 'native settings apply failed'
}
core_pid() {
	local executable
	for executable in /proc/[0-9]*/exe; do
		[[ $(readlink "$executable" 2>/dev/null) == /usr/bin/AdGuardHome ]] || continue
		executable=${executable%/exe}
		printf '%s\n' "${executable##*/}"
	done
}
monitor_pid() {
	run /bin/ubus call service list '{"name":"AdGuardHome"}' |
		run /usr/bin/jsonfilter -e "@.AdGuardHome.instances.${1:-monitor}.pid"
}
upgrade_mounts() {
	awk '
		$5 == "/etc/AdGuardHome/data" { visible++; print $1, $3, $4, $5 }
		$5 == "/tmp/luci-app-adguardhome-memory/backing-data" { backing++; print $1, $3, $4, $5 }
		END { exit !(visible == 1 && backing == 1) }
	' /proc/self/mountinfo
}
run /bin/busybox-static syslogd -n -O /tmp/system.log > "$temporary/syslogd.log" 2>&1 &
run /sbin/ubusd > "$temporary/ubusd.log" 2>&1 &
run /sbin/procd -S > "$temporary/procd.log" 2>&1 &
for attempt in {1..100}; do run /bin/ubus list service 2>/dev/null | grep -qx service && break; sleep .02; done
run /bin/ubus list service | grep -qx service || fail 'native procd did not connect'
run /sbin/uci set adguardhome.config.enabled=0
run /sbin/uci commit adguardhome
run_apk add --initdb "$temporary/package-1.apk"
[[ ! -e $root/etc/uci-defaults/40_luci-AdGuardHome ]] || fail 'platform did not consume defaults'
[[ -L $root/etc/rc.d/S18AdGuardHome ]] || fail 'fresh install did not enable coordinator'
run /etc/init.d/AdGuardHome install_check || fail 'disabled fresh install failed verification'
! run /etc/init.d/adguardhome running || fail 'disabled fresh install started the core'
printf 'ok - native fresh disabled install executes defaults and real installation verification\n'

# Restore an older root-only YAML after installation, then enable for the first
# time. Exercise the real core migrator, ujail, atomic install and service start.
installed_schema=$(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml")
[[ $installed_schema == 35 ]] || fail 'unexpected target schema'
apply_settings template
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" &&
    -z $(core_pid) ]] || fail 'disabled template save did not migrate offline'
cp "$root/usr/share/luci-app-adguardhome/default.yaml" "$root/etc/AdGuardHome/AdGuardHome.yaml"
chown 0:0 "$root/etc/AdGuardHome/AdGuardHome.yaml"
chmod 0600 "$root/etc/AdGuardHome/AdGuardHome.yaml"
run /sbin/uci set adguardhome.config.enabled=1
run /sbin/uci set adguardhome.luci.redirect=none
run /sbin/uci commit adguardhome
run /etc/init.d/AdGuardHome start > "$temporary/restored-start.log" 2>&1 || fail 'restored old YAML did not start'
run /etc/init.d/AdGuardHome install_check || fail 'restored old YAML failed verification'
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" ]] ||
	fail 'restored YAML schema was not migrated to the installed core version'
apply_settings template
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" &&
    -n $(core_pid) ]] || fail 'live template save did not migrate and resume'
printf 'ok - native RPC template reset, save and schema migration while disabled and running\n'
run /etc/init.d/AdGuardHome stop > "$temporary/restored-stop.log" 2>&1 || fail 'restored fixture did not stop'
apply_settings template
[[ -z $(core_pid) ]] || fail 'template save undid a manual stop'
printf 'ok - fresh installation starts a restored root-only YAML through the real schema migrator\n'

# The old coordinator owns a real, supervised listener. Failure to retire its
# DNS path must stop the package's process sweep, even though APK extracts the
# files anyway. Only the resolver restart is replaced by a failure fixture.
cat > "$root/etc/init.d/dnsmasq" <<'DNS'
#!/bin/sh /etc/rc.common
USE_PROCD=1
[ "$action" != restart ] || [ ! -e /tmp/dns-restart-failure ] || exit 1
open_resolver() {
	local server
	config_get server "$1" server
	procd_open_instance "$1"
	procd_set_param command /usr/sbin/dnsmasq -k -u root -g root -C /dev/null -R
	[ -z "$server" ] || procd_append_param command -S "$server"
	procd_close_instance
}
start_service() {
	config_load dhcp
	config_foreach open_resolver dnsmasq
}
DNS
chmod 0755 "$root/etc/init.d/dnsmasq"
run /sbin/uci set adguardhome.luci.redirect=dnsmasq-upstream
run /sbin/uci set adguardhome.luci.run_from_memory=1
run /sbin/uci commit adguardhome
run /etc/init.d/AdGuardHome start || fail 'DNS upgrade fixture did not start'
run /etc/init.d/AdGuardHome install_check || fail 'DNS upgrade fixture was not ready'
run /etc/init.d/dnsmasq stop
run /etc/init.d/AdGuardHome reconcile || fail 'Stopped frontend should not change the upstream configuration'
if run /etc/init.d/AdGuardHome install_check 2>"$temporary/no-frontend.log"; then
	fail 'A stopped DNS frontend passed installation verification'
fi
grep -q 'DNS integration does not match dnsmasq-upstream' "$temporary/no-frontend.log" ||
	fail 'Missing frontend did not reach the DNS integration check'
run /etc/init.d/dnsmasq start
run /etc/init.d/AdGuardHome install_check || fail 'Recovered frontend did not pass verification'
dns_core=$(core_pid)
dns_monitor=$(monitor_pid)
dns_query_monitor=$(monitor_pid querylog_monitor)
upgrade_mounts > "$temporary/dns.mounts" || fail 'DNS withdrawal fixture lacks RAM mounts'
sha256sum /tmp/luci-app-adguardhome-memory/state > "$temporary/dns-state.sha256"
touch "$root/tmp/dns-restart-failure"
if "$apk" --root "$root" --arch x86_64 --allow-untrusted --network=no \
	--repositories-file /dev/null --sync=no add "$temporary/package-2.apk" > "$temporary/failed-upgrade.log" 2>&1; then
	fail 'APK reported success while DNS withdrawal failed'
fi
grep -q 'Unable to withdraw DNS takeover' "$temporary/failed-upgrade.log" || fail 'upgrade did not reach DNS withdrawal'
[[ -n $dns_core && $(core_pid) == "$dns_core" && -n $dns_monitor && $(monitor_pid) == "$dns_monitor" &&
   -n $dns_query_monitor && $(monitor_pid querylog_monitor) == "$dns_query_monitor" ]] ||
	fail 'failed DNS withdrawal lost the supervised listener or a monitor'
upgrade_mounts > "$temporary/dns-failed.mounts" || fail 'failed DNS withdrawal lost the RAM mounts'
cmp "$temporary/dns.mounts" "$temporary/dns-failed.mounts" || fail 'failed DNS withdrawal replaced a mount'
sha256sum -c "$temporary/dns-state.sha256" >/dev/null || fail 'failed DNS withdrawal changed RAM state'
[[ $(run /sbin/uci get adguardhome.luci.managed_dnsmasq_upstream) == 53335 &&
   -f $root/var/run/luci-app-adguardhome-yaml/install-incomplete ]] || fail 'failed upgrade dropped DNS recovery state'
if run /etc/init.d/AdGuardHome install_check 2>"$temporary/incomplete.log"; then
	fail 'Failed upgrade passed installation verification'
fi
grep -q 'incomplete installation' "$temporary/incomplete.log" || fail 'Missing upgrade recovery hint'
rm "$root/tmp/dns-restart-failure"
if run /etc/init.d/AdGuardHome restart; then fail 'restart bypassed incomplete installation'; fi
[[ $(core_pid) == "$dns_core" ]] || fail 'blocked restart disturbed the listener'
# Exercise the defaults guard independently of the pre-upgrade marker.
gate=$root/var/run/luci-app-adguardhome-yaml
mv "$gate/install-incomplete" "$gate/fixture-marker"
for receipt in missing different; do
	if [[ $receipt == different ]]; then
		(umask 077; printf 'unrelated\n' > "$gate/ram-checkpoint")
	fi
	if run /bin/sh /etc/uci-defaults/40_luci-AdGuardHome 2>"$temporary/checkpoint.log"; then
		fail "accepted $receipt checkpoint"
	fi
	grep -q 'Cannot verify .* RAM checkpoint' "$temporary/checkpoint.log" || fail 'missed RAM guard'
done
rm "$gate/ram-checkpoint"
mv "$gate/fixture-marker" "$gate/install-incomplete"
run /etc/init.d/AdGuardHome stop || fail 'DNS recovery did not complete after restart was repaired'
if run /sbin/uci -q get adguardhome.luci.managed_dnsmasq_upstream; then fail 'DNS recovery marker remained'; fi
run_apk add "$temporary/package-3.apk"
run /etc/init.d/AdGuardHome install_check || fail 'repaired DNS upgrade did not start'
run /etc/init.d/AdGuardHome stop || fail 'recovered DNS service did not stop'
printf 'ok - failed DNS withdrawal preserves RAM mounts, core and both monitors, then recovers on upgrade\n'

# Enable the existing installation, then upgrade with actual pre/post scripts.
# The old core is stopped, replaced by the real coordinator and verified once.
first_start_line=$(( $(wc -l < "$root/tmp/system.log") + 1 ))
run /sbin/uci set adguardhome.config.enabled=1
run /sbin/uci set adguardhome.luci.redirect=none
run /sbin/uci set adguardhome.luci.run_from_memory=1
run /sbin/uci set adguardhome.luci.memory_writeback_interval=60
run /sbin/uci commit adguardhome
run /etc/init.d/AdGuardHome start > "$temporary/start.log" 2>&1 || fail 'enabled fixture did not start'
run /etc/init.d/AdGuardHome install_check || fail 'enabled fixture failed verification'
[[ -f $root/tmp/luci-app-adguardhome-memory/state ]] || fail 'enabled fixture fell back from RAM'
ram=/etc/AdGuardHome/data
memory=/tmp/luci-app-adguardhome-memory
backing=$memory/backing-data
mkdir "$ram/upgrade-cwd"
printf 'write-back-on-upgrade\n' > "$ram/upgrade-cwd/sentinel"
chown -R 853:853 "$ram/upgrade-cwd"
[[ -f $ram/upgrade-cwd/sentinel && ! -e $backing/upgrade-cwd/sentinel ]] ||
	fail 'upgrade sentinel was not confined to RAM'
upgrade_mounts > "$temporary/upgrade.mounts" || fail 'upgrade fixture lacks the bind mount pair'
sha256sum "$memory/state" > "$temporary/upgrade-state.sha256"
sha256sum "$root/etc/AdGuardHome/AdGuardHome.yaml" > "$temporary/upgrade-yaml.sha256"
run /sbin/uci show adguardhome | sort > "$temporary/upgrade.uci"
upgrade_core=$(core_pid)
upgrade_monitor=$(monitor_pid)
upgrade_query=$(monitor_pid querylog_monitor)
[[ $upgrade_core =~ ^[0-9]+$ && $upgrade_monitor =~ ^[0-9]+$ && $upgrade_query =~ ^[0-9]+$ ]] ||
	fail 'upgrade fixture lacks a unique core and both monitors'
# An upgrade invokes the installed coordinator before extracting the fix.
# Simulate the legacy watchdog and prove only its timeout helper is replaced.
cat >>"$root/etc/init.d/AdGuardHome" <<'LEGACY'
if [ "${action:-}" = stop ]; then
	: >/tmp/legacy-stop-entered
	run_bounded() (
		bounded_sleeper=""
		: >/tmp/legacy-timer-used
		exit 125
	)
fi
LEGACY
# Simulate a separate SSH shell. The package manager itself starts in /
# without the backing FD, so changing directory in a hook cannot fix this.
(
	cd "$ram/upgrade-cwd"
	exec 9<"$backing"
	( cd /; run_apk add "$temporary/package-4.apk" ) 9<&-
	[[ . -ef "$ram/upgrade-cwd" && /proc/$BASHPID/fd/9 -ef "$backing" ]] ||
		fail 'upgrade detached the open directory or backing FD'
	upgrade_mounts > "$temporary/upgraded.mounts" || fail 'upgrade lost the bind mount pair'
	cmp "$temporary/upgrade.mounts" "$temporary/upgraded.mounts" || fail 'upgrade replaced a busy mount'
	sha256sum -c "$temporary/upgrade-state.sha256" >/dev/null || fail 'upgrade changed RAM generation'
	[[ -f /tmp/upgrade-checkpoint-ok && $(cat "$backing/upgrade-cwd/sentinel") == write-back-on-upgrade ]] ||
		fail 'upgrade did not persist RAM writes before coordinator startup'
)
[[ -e $root/tmp/legacy-stop-entered && ! -e $root/tmp/legacy-timer-used ]] ||
	fail 'Old service did not stop using the new timer'
if [[ -e $gate/ram-checkpoint ]] || compgen -G "$gate/.upgrade-stop.*" >/dev/null; then
	fail 'Legacy stop wrapper was not removed'
fi
run /etc/init.d/AdGuardHome install_check || fail 'enabled upgrade failed verification'
run /etc/init.d/adguardhome running || fail 'enabled upgrade lost the core'
[[ ! -e /proc/$upgrade_core && ! -e /proc/$upgrade_monitor && ! -e /proc/$upgrade_query &&
   $(core_pid) =~ ^[0-9]+$ && $(monitor_pid) =~ ^[0-9]+$ && $(monitor_pid querylog_monitor) =~ ^[0-9]+$ ]] ||
	fail 'upgrade did not replace the old core and both monitors'
run /bin/nslookup -type=a upgrade.test. 127.0.0.1:53335 > "$temporary/upgrade-dns.log" 2>&1 &&
	grep -qF '192.0.2.43' "$temporary/upgrade-dns.log" || fail 'upgraded core failed the local DNS query'
run /sbin/uci show adguardhome | sort > "$temporary/upgraded.uci"
cmp "$temporary/upgrade.uci" "$temporary/upgraded.uci" || fail 'upgrade changed the enabled RAM settings'
[[ -L $root/etc/rc.d/S18AdGuardHome && ! -L $root/etc/rc.d/S19adguardhome ]] || fail 'enabled upgrade boot links are wrong'
[[ ! -e $root/etc/uci-defaults/40_luci-AdGuardHome ]] || fail 'enabled upgrade retained defaults'
[[ -f $root/tmp/luci-app-adguardhome-memory/state ]] || fail 'enabled upgrade fell back from RAM'
[[ $(run /bin/ubus call service list '{"name":"AdGuardHome"}' | run /usr/bin/jsonfilter -e '@.AdGuardHome.instances.monitor.running') == true ]] || fail 'enabled upgrade lost the real monitor'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'enabled upgrade changed user YAML'
printf 'ok - native upgrade keeps busy RAM mounts, checkpoints data and restores DNS and both monitors\n'

# Exercise the installed RPC, its authenticated worker and both real processes.
core_before=$(core_pid)
monitor_before=$(monitor_pid)
[[ $core_before =~ ^[0-9]+$ && $monitor_before =~ ^[0-9]+$ ]] || fail 'apply fixture lacks unique core and monitor PIDs'
query_before=$(monitor_pid querylog_monitor)
run /sbin/uci set adguardhome.luci.memory_writeback_interval=222
if run /etc/init.d/AdGuardHome start; then fail 'pending UCI unexpectedly started'; fi
run /sbin/uci revert adguardhome
[[ $(core_pid) == "$core_before" && $(monitor_pid) == "$monitor_before" &&
   -n $query_before && $(monitor_pid querylog_monitor) == "$query_before" ]] ||
	fail 'failed repeat start replaced the core or its monitors'
run /bin/ubus call service delete '{"name":"AdGuardHome","instance":"querylog_monitor"}'
for attempt in {1..100}; do
	[[ -z $(monitor_pid querylog_monitor || :) ]] && break
	sleep .05
done
if run /etc/init.d/AdGuardHome install_check; then fail 'missing monitor passed install check'; fi
run /etc/init.d/AdGuardHome network_ready || fail 'monitor repair failed'
run /etc/init.d/AdGuardHome install_check || fail 'repaired monitor check failed'
[[ $(core_pid) == "$core_before" && $(monitor_pid) == "$monitor_before" &&
   -n $(monitor_pid querylog_monitor) ]] || fail 'monitor repair disturbed healthy instances'
printf 'ok - repeat start retains monitors and missing monitor is detected and repaired\n'
apply_settings 0 0
[[ $(core_pid) == "$core_before" && $(monitor_pid) == "$monitor_before" ]] || fail 'unchanged apply restarted core or monitor'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'unchanged apply changed user YAML'
printf 'ok - native unchanged RPC apply preserves core and monitor PIDs\n'

# Use whole-second timestamps: rsync -t may normalize nanoseconds as metadata.
printf 'unchanged\n' > "$root/etc/AdGuardHome/data/incremental-sentinel"
touch -t 202601010000 "$root/etc/AdGuardHome/data/incremental-sentinel"
cp -p "$root/etc/AdGuardHome/data/incremental-sentinel" "$root/tmp/luci-app-adguardhome-memory/backing-data/incremental-sentinel"
chown 853:853 "$root/etc/AdGuardHome/data/incremental-sentinel" "$root/tmp/luci-app-adguardhome-memory/backing-data/incremental-sentinel"
disk_time=$(stat -c '%i:%y' "$root/tmp/luci-app-adguardhome-memory/backing-data/incremental-sentinel")
mkdir -p "$root/etc/AdGuardHome/data/filters"
printf 'download\n' > "$root/etc/AdGuardHome/data/filters/.9876543210987.txt123456"
printf 'old rule\n' > "$root/etc/AdGuardHome/data/filters/9876543210987.txt.old"
chown -R 853:853 "$root/etc/AdGuardHome/data/filters"
run /etc/init.d/AdGuardHome memory_writeback > "$temporary/incremental.log" 2>&1 || fail 'incremental write-back failed'
[[ $(stat -c '%i:%y' "$root/tmp/luci-app-adguardhome-memory/backing-data/incremental-sentinel") == "$disk_time" ]] || fail 'incremental write-back replaced unchanged file or its timestamp'
cmp "$root/etc/AdGuardHome/data/incremental-sentinel" "$root/tmp/luci-app-adguardhome-memory/backing-data/incremental-sentinel" || fail 'incremental write-back changed content'
[[ ! -e $root/tmp/luci-app-adguardhome-memory/backing-data/filters/.9876543210987.txt123456 ]] || fail 'live write-back persisted a rule download'
[[ -f $root/etc/AdGuardHome/data/filters/9876543210987.txt.old && -f $root/tmp/luci-app-adguardhome-memory/backing-data/filters/9876543210987.txt.old ]] || fail 'live write-back removed an old rule'
[[ $(core_pid) == "$core_before" && $(monitor_pid) == "$monitor_before" ]] || fail 'incremental write-back restarted a service'
printf 'ok - native live incremental write-back skips unchanged files without restarting services\n'

printf 'write-back-on-force\n' > "$root/etc/AdGuardHome/data/force-sentinel"
chown 853:853 "$root/etc/AdGuardHome/data/force-sentinel"
chmod 0600 "$root/etc/AdGuardHome/data/force-sentinel"
[[ ! -e $root/tmp/luci-app-adguardhome-memory/backing-data/force-sentinel ]] || fail 'force sentinel was not written to RAM'
(
	cd "$ram/upgrade-cwd"
	( cd /; apply_settings 1 1 )
	upgrade_mounts > "$temporary/force.mounts" || fail 'force apply lost the bind mount pair'
	cmp "$temporary/upgrade.mounts" "$temporary/force.mounts" || fail 'force apply replaced a busy mount'
)
core_after=$(core_pid)
monitor_after=$(monitor_pid)
[[ $core_after =~ ^[0-9]+$ && $monitor_after =~ ^[0-9]+$ &&
   $core_after != "$core_before" && $monitor_after != "$monitor_before" ]] || fail 'force apply did not replace core and monitor PIDs'
[[ ! -e /proc/$core_before && ! -e /proc/$monitor_before ]] || fail 'force apply left an old core or monitor process'
[[ -f $root/tmp/luci-app-adguardhome-memory/state ]] || fail 'force apply fell back from RAM'
[[ $(cat "$root/tmp/luci-app-adguardhome-memory/backing-data/force-sentinel") == write-back-on-force ]] || fail 'force apply lost RAM write-back'
[[ ! -e $root/etc/AdGuardHome/data/filters/9876543210987.txt.old && ! -e $root/tmp/luci-app-adguardhome-memory/backing-data/filters/9876543210987.txt.old ]] || fail 'stopped write-back retained an unreferenced old rule'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'force apply changed user YAML'
run /etc/init.d/AdGuardHome install_check || fail 'force apply failed service verification'
# A successful rebind clears querylog-paused. Check the intervening syslog
# too, so a spurious first tick cannot disappear behind final readiness.
tail -n +"$first_start_line" "$root/tmp/system.log" > "$temporary/monitor-start.log"
if grep -E 'AdGuardHome: (Unable to check live query log space|Query log path or process is unverified|Live query log space check timed out)' "$temporary/monitor-start.log"; then
	fail 'query log guard reported a failure on startup, upgrade or force apply'
fi
printf 'ok - native forced RPC apply replaces core and monitor, writes RAM data back and preserves YAML\n'

run /etc/init.d/AdGuardHome stop > "$temporary/stop.log" 2>&1 || fail 'fixture did not stop'
run /sbin/uci set adguardhome.config.enabled=0
run /sbin/uci commit adguardhome
mkdir "$root/etc/EmptyWork"
apply_settings 0 0 /etc/EmptyWork
[[ $(run /sbin/uci get adguardhome.config.work_dir) == /etc/EmptyWork ]] || fail 'disabled directory switch failed'
run_apk add "$temporary/package-5.apk"
[[ ! -e $root/etc/EmptyWork/AdGuardHome.yaml && ! -e $root/etc/uci-defaults/40_luci-AdGuardHome &&
   ! -e $root/var/run/luci-app-adguardhome-yaml/removing ]] || fail 'empty disabled upgrade seeded YAML or left a maintenance gate'
! run /etc/init.d/adguardhome running || fail 'disabled upgrade started the core'
run /sbin/uci set adguardhome.config.enabled=1
run /sbin/uci commit adguardhome
run /etc/init.d/AdGuardHome start || fail 'first enabled start after empty upgrade failed'
[[ -s $root/etc/EmptyWork/AdGuardHome.yaml ]] || fail 'first enabled start did not seed YAML'
run /etc/init.d/AdGuardHome install_check || fail 'new workdir failed startup verification'
run /etc/init.d/AdGuardHome stop || fail 'new workdir did not stop'
run /sbin/uci set adguardhome.config.enabled=0
run /sbin/uci commit adguardhome
apply_settings 0 0 /etc/AdGuardHome
run /etc/init.d/AdGuardHome install_check || fail 'disabled upgrade failed verification'
! run /etc/init.d/adguardhome running || fail 'restoring disabled workdir started the core'
[[ -L $root/etc/rc.d/S18AdGuardHome ]] || fail 'disabled upgrade lost coordinator boot links'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'disabled upgrade changed user YAML'
printf 'ok - native disabled upgrade keeps core stopped and coordinator enabled\n'
apply_settings 1 0
[[ -z $(core_pid) && -z $(monitor_pid) ]] || fail 'disabled force apply started core or monitor'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'disabled force apply changed user YAML'
printf 'ok - native disabled force apply keeps core and monitor stopped\n'

# A successful uninstall must stop the real RAM core, write back its data, and
# remove only plugin state. The YAML, user UCI, data and adjacent files remain.
run /sbin/uci set adguardhome.config.enabled=1
run /sbin/uci set adguardhome.luci.run_from_memory=1
run /sbin/uci set adguardhome.luci.memory_writeback_interval=0
run /sbin/uci commit adguardhome
run /etc/init.d/AdGuardHome start > "$temporary/ram-start.log" 2>&1 || fail 'RAM fixture did not start'
run /etc/init.d/AdGuardHome install_check || fail 'RAM core failed verification'
[[ -f $root/tmp/luci-app-adguardhome-memory/state ]] || fail 'RAM fixture has no authenticated state'
printf 'write-back-on-uninstall\n' > "$root/etc/AdGuardHome/data/lifecycle-sentinel"
chown 853:853 "$root/etc/AdGuardHome/data/lifecycle-sentinel"
chmod 0600 "$root/etc/AdGuardHome/data/lifecycle-sentinel"
[[ ! -e $root/tmp/luci-app-adguardhome-memory/backing-data/lifecycle-sentinel ]] || fail 'sentinel was not written to RAM'
printf 'keep-adjacent\n' > "$root/etc/AdGuardHome/adjacent"
sha256sum "$root/etc/AdGuardHome/AdGuardHome.yaml" "$root/etc/AdGuardHome/adjacent" > "$temporary/user.sha256"
run /sbin/uci export adguardhome | sed '/option managed_/d; \|list jail_mount_rw.*/etc/AdGuardHome/data|d' > "$temporary/user-uci"
run_apk del luci-app-adguardhome
! run /etc/init.d/adguardhome running || fail 'successful uninstall left core running'
[[ $(cat "$root/etc/AdGuardHome/data/lifecycle-sentinel") == write-back-on-uninstall ]] || fail 'successful uninstall lost RAM writes'
sha256sum -c "$temporary/user.sha256" >/dev/null || fail 'successful uninstall changed YAML or adjacent user files'
run /sbin/uci export adguardhome | sed '/option managed_/d; \|list jail_mount_rw.*/etc/AdGuardHome/data|d' > "$temporary/removed-uci"
cmp "$temporary/user-uci" "$temporary/removed-uci" || fail 'successful uninstall changed user UCI fields'
for path in etc/init.d/AdGuardHome lib/apk/commit_hooks.d/90-luci-app-adguardhome \
	tmp/luci-app-adguardhome-memory var/run/luci-app-adguardhome/apk-core-before \
	var/run/luci-app-adguardhome/remove-ok var/run/luci-app-adguardhome/applied-runtime \
	root/.luci-app-adguardhome/managed-adguardhome.config; do
	[[ ! -e $root/$path && ! -L $root/$path ]] || fail "successful uninstall retained $path"
done
printf 'ok - native successful uninstall stops real core, writes RAM data back and removes temporary snapshot\n'
printf 'PACKAGE_LIFECYCLE_OK fresh=disabled upgrade=ram-monitor,disabled apply=unchanged,forced,disabled removal=ram-writeback\n'
SH
mkdir "$root/test" "$root/.oldroot"
cp "$temporary/driver.sh" "$temporary/apply.uc" "$temporary/"package-*.apk "$root/test/"
timeout --kill-after=2s 180s unshare --mount --pid --net --fork --kill-child bash -c '
	set -eu
	mount --make-rprivate /
	mount --bind "$1" "$1"
	mount -t proc proc "$1/proc"
	mount -t tmpfs tmpfs "$1/tmp"
	mkdir -p "$1/tmp/run" "$1/tmp/lock"
	# A chroot alone leaks host path prefixes through jailed /proc/PID/exe.
	# Use an actual root mount so production PID ownership checks run unchanged.
	cd "$1"
	pivot_root . .oldroot
	cd /
	umount -l /.oldroot
	rmdir /.oldroot
	/bin/ifconfig lo up
	exec /bin/bash /test/driver.sh / /sbin/apk /test
' package-lifecycle "$root" "$apk" "$temporary"

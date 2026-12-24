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
cp "$runtime/usr/bin/"{ucode,jshn,jsonfilter} "$root/usr/bin/"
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
# Install a separate native firmware package so ownership checks see the
# actual APK database. No package owns the manager's executable.
mkdir -p "$temporary/vendor/etc/"{init.d,config,capabilities} "$temporary/vendor/usr/bin"
cp "$runtime/usr/bin/AdGuardHome" "$temporary/vendor/usr/bin/"
mv "$root/etc/capabilities/adguardhome.json" "$temporary/vendor/etc/capabilities/"
cp "$runtime/etc/init.d/adguardhome" "$temporary/vendor/etc/init.d/"
cp "$runtime/etc/config/adguardhome" "$temporary/vendor/etc/config/"
cat > "$temporary/vendor-post-upgrade" <<'SH'
#!/bin/sh
set -e
# Model the distribution package's post-upgrade autostart. Use a supervised
# sleeping instance so the firmware service cannot initialize user data.
uci set adguardhome.config.enabled=1
uci commit adguardhome
/etc/init.d/adguardhome enable
ubus call service set '{"name":"adguardhome","instances":{"adguardhome":{"command":["/bin/sleep","60"]}}}'
touch /tmp/vendor-restarted
SH
"$apk" mkpkg --info name:adguardhome --info version:1.0.0-r1 --info arch:noarch \
	--files "$temporary/vendor" --script "post-upgrade:$temporary/vendor-post-upgrade" \
	--output "$temporary/adguardhome-1.0.0-r1.apk" >/dev/null
mkdir -p "$temporary/unrelated/usr/share"
echo unrelated > "$temporary/unrelated/usr/share/unrelated"
"$apk" mkpkg --info name:unrelated --info version:1-r0 --info arch:noarch \
	--files "$temporary/unrelated" --output "$temporary/unrelated-1-r0.apk" >/dev/null
"$apk" mkndx --allow-untrusted --output "$temporary/packages.adb" \
	"$temporary/adguardhome-1.0.0-r1.apk" "$temporary/unrelated-1-r0.apk" >/dev/null
cp "$runtime/etc/config/"{firewall,dhcp} "$root/etc/config/"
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
	printf 'PKG_NAME:=luci-app-adguardhome-manager\ninclude %s/scripts/*.mk\n' "$package"
	awk '/^define / { copying=1 } copying { print } /^endef$/ { copying=0 }' "$package/Makefile"
	for phase in preinst postinst prerm postrm; do
		printf '$(file >%s/%s,$(Package/$(PKG_NAME)/%s))\n' "$temporary" "$phase" "$phase"
	done
	printf 'all:; @:\n'
} > "$temporary/hooks.make"
make --no-print-directory -s -f "$temporary/hooks.make"
for phase in postinst prerm; do
	{
		printf '#!/bin/sh\nexport root="" pkgname=luci-app-adguardhome-manager\n. /lib/functions.sh\n'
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
if [ -f /tmp/luci-app-adguardhome-memory/work/data/upgrade-cwd/sentinel ]; then
	cmp /etc/AdGuardHome/data/upgrade-cwd/sentinel \
		/tmp/luci-app-adguardhome-memory/work/data/upgrade-cwd/sentinel &&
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
	printf '/etc/init.d/AdGuardHome\n/etc/uci-defaults/40_luci-AdGuardHome\n' > "$payload/lib/apk/packages/luci-app-adguardhome-manager.list"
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
	printf '/etc/config/aghmanager\n/etc/AdGuardHome/AdGuardHome.yaml\n/root/.luci-app-adguardhome/\n' > "$payload/lib/apk/packages/luci-app-adguardhome-manager.conffiles"
	printf '/etc/AdGuardHome/AdGuardHome.yaml %s\n' "$(sha256sum "$payload/etc/AdGuardHome/AdGuardHome.yaml" | cut -d ' ' -f 1)" > "$payload/lib/apk/packages/luci-app-adguardhome-manager.conffiles_static"
	mkdir -p "$payload/usr/libexec/agh-manager"
	mv "$payload/usr/share/luci-app-adguardhome/core-service.sh" "$payload/usr/share/luci-app-adguardhome/aghmanager"
	find "$payload" -type d -exec chmod 0755 {} +
	find "$payload" -type f -exec chmod 0644 {} +
	chmod 0755 "$payload/usr/share/luci-app-adguardhome/aghmanager" "$payload/etc/init.d/AdGuardHome" "$payload/etc/uci-defaults/40_luci-AdGuardHome" \
		"$payload/etc/hotplug.d/acme/95-AdGuardHome" "$payload/lib/apk/commit_hooks.d/90-luci-app-adguardhome"
	chmod 0700 "$payload/etc/AdGuardHome"
	chmod 0600 "$payload/etc/AdGuardHome/AdGuardHome.yaml" "$payload/etc/config/aghmanager"
	"$apk" mkpkg --info name:luci-app-adguardhome-manager --info "depends:!luci-app-adguardhome" --info "version:$revision-r0" --info arch:noarch \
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
if (ARGV[3] != null) settings.run_from_memory = ARGV[3] == '1';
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
		[[ $(readlink "$executable" 2>/dev/null) == /usr/libexec/agh-manager/AdGuardHome ]] || continue
		executable=${executable%/exe}
		printf '%s\n' "${executable##*/}"
	done
}
monitor_pid() {
	run /bin/ubus call service list '{"name":"AdGuardHome"}' |
		run /usr/bin/jsonfilter -e "@.AdGuardHome.instances.${1:-monitor}.pid"
}
memory=/tmp/luci-app-adguardhome-memory
ram=$memory/work/data
backing=/etc/AdGuardHome/data
yaml=/etc/AdGuardHome/AdGuardHome.yaml
cat /proc/self/mountinfo > "$temporary/initial.mounts"
check_mounts() {
	# The core's private ujail mounts must not affect the router namespace.
	cat /proc/self/mountinfo > "$temporary/current.mounts"
	cmp "$temporary/initial.mounts" "$temporary/current.mounts" || fail 'unexpected host mount change'
}
ram_identity() {
	grep -qx 'version=5' "$memory/state" || fail 'missing v5 RAM state'
	[[ -d $ram && -d $backing && ! $ram -ef $backing && ! -e $memory/backing-data &&
	   ! -e $memory/work/AdGuardHome.yaml ]] || fail 'RAM and disk are not independent data directories'
	stat -c '%d:%i' "$memory/work" "$ram" "$backing"
	sha256sum "$memory/state"
}
check_command() {
	awk -v config="$yaml" -v work="$1" '
		NR == 1 && $0 != "/usr/libexec/agh-manager/AdGuardHome" { exit 1 }
		$0 == "--config" { configs++; if (getline != 1 || $0 != config) exit 1 }
		$0 == "--work-dir" { dirs++; if (getline != 1 || $0 != work) exit 1 }
		$0 == "--no-check-update" { updates++ }
		END { if (updates != 1 || configs != 1 || dirs != 1) exit 1 }
	'
}
check_storage() {
	local mode=$1 requested=${2:-$1} work=/etc/AdGuardHome pid attempt
	if [[ $mode == 1 ]]; then
		work=$memory/work
		ram_identity >/dev/null
	else
		[[ ! -e $memory && ! -L $memory ]] || fail 'disk mode retained the RAM runtime'
	fi
	check_mounts
	[[ $(run /sbin/uci get aghmanager.config.work_dir) == /etc/AdGuardHome &&
	   $(run /sbin/uci get aghmanager.config.config_file) == "$yaml" &&
	   $(run /sbin/uci get aghmanager.luci.run_from_memory) == "$requested" ]] ||
		fail 'storage mode or persistent UCI paths changed unexpectedly'
	pid=$(core_pid)
	awk '/^Uid:|^Gid:/ { if ($2 != 853) exit 1; valid++ } /^NoNewPrivs:/ { if ($2 != 1) exit 1; valid++ }
		END { exit (valid == 3 ? 0 : 1) }' "/proc/$pid/status" || fail 'worker lost its 853/853 identity or no_new_privs'
	[[ $pid =~ ^[0-9]+$ && /proc/$pid/root$work/data -ef $work/data &&
	   /proc/$pid/root$yaml -ef $yaml ]] || fail 'core jail has the wrong data or YAML'
	run /bin/ubus call service list '{"name":"aghmanager"}' |
		run /usr/bin/jsonfilter -e '@.aghmanager.instances.adguardhome.command[*]' |
		check_command "$work" || fail 'incorrect procd core command'
	tr '\0' '\n' < "/proc/$pid/cmdline" | check_command "$work" || fail 'incorrect running core command'
	for attempt in {1..40}; do
		run /etc/init.d/AdGuardHome memory_status > "$temporary/storage.status" && break
		sleep .05
	done
	grep -qx "active=$mode" "$temporary/storage.status" &&
		grep -qx "requested=$requested" "$temporary/storage.status" &&
		grep -qx 'persistent_work_dir=/etc/AdGuardHome' "$temporary/storage.status" &&
		grep -qx "active_work_dir=$work" "$temporary/storage.status" &&
		grep -qx "active_config_file=$yaml" "$temporary/storage.status" ||
		fail 'storage status does not match the active core'
	run /bin/nslookup -type=a upgrade.test. 127.0.0.1:53335 > "$temporary/storage-dns.log" 2>&1 &&
		grep -qF '192.0.2.43' "$temporary/storage-dns.log" || fail 'active core failed the local DNS query'
}
run /bin/busybox-static syslogd -n -O /tmp/system.log > "$temporary/syslogd.log" 2>&1 &
run /sbin/ubusd > "$temporary/ubusd.log" 2>&1 &
run /sbin/procd -S > "$temporary/procd.log" 2>&1 &
for attempt in {1..100}; do run /bin/ubus list service 2>/dev/null | grep -qx service && break; sleep .02; done
run /bin/ubus list service | grep -qx service || fail 'native procd did not connect'
run_apk --repository "$temporary/packages.adb" add --initdb adguardhome
run /etc/init.d/adguardhome enable
run /sbin/uci set adguardhome.config.enabled=1
run /sbin/uci set adguardhome.config.gc=83
run /sbin/uci commit adguardhome
mkdir -p /etc/adguardhome /var/lib/adguardhome/data
printf 'vendor-yaml\n' > /etc/adguardhome/adguardhome.yaml
printf 'vendor-data\n' > /var/lib/adguardhome/data/fixture
sha256sum /usr/bin/AdGuardHome /etc/capabilities/adguardhome.json /etc/init.d/adguardhome /etc/adguardhome/adguardhome.yaml /var/lib/adguardhome/data/fixture > "$temporary/vendor.sha256"
run_apk add "$temporary/package-1.apk"
[[ $(run /sbin/uci get adguardhome.config.enabled) == 0 &&
   $(run /sbin/uci get adguardhome.config.gc) == 83 &&
   ! -L /etc/rc.d/S19adguardhome && ! -L /etc/rc.d/K89adguardhome &&
   ! -e /usr/libexec/agh-manager/AdGuardHome ]] || fail 'manager failed to isolate the firmware service'
sha256sum -c "$temporary/vendor.sha256" >/dev/null || fail 'manager modified vendor files'
[[ $(run /sbin/uci get aghmanager.config.enabled) == 0 ]] || fail 'manager not disabled by default'
[[ ! -e $root/etc/uci-defaults/40_luci-AdGuardHome ]] || fail 'platform did not consume defaults'
[[ -L $root/etc/rc.d/S18AdGuardHome ]] || fail 'fresh install did not enable coordinator'
run /etc/init.d/AdGuardHome install_check || fail 'disabled fresh install failed verification'
! run /etc/init.d/AdGuardHome isrunning || fail 'disabled fresh install started the core'
printf 'ok - native fresh disabled install executes defaults and real installation verification\n'

# An unrelated package must not touch an administrator's later choices.
# Replacing the firmware package itself is different: its post-upgrade
# script can silently re-enable its service irrespective of the UCI flag.
run /etc/init.d/adguardhome enable
run_apk --repository "$temporary/packages.adb" add unrelated
run /etc/init.d/adguardhome enabled || fail 'unrelated package changed firmware autostart'
run_apk --repository "$temporary/packages.adb" fix --reinstall adguardhome
[[ -e /tmp/vendor-restarted && $(run /sbin/uci get adguardhome.config.enabled) == 0 &&
   $(run /sbin/uci get adguardhome.config.gc) == 83 &&
   ! -L /etc/rc.d/S19adguardhome && ! -L /etc/rc.d/K89adguardhome ]] ||
	fail 'firmware package reinstall did not preserve the disabled service'
[[ $(run /bin/ubus -S call service list '{"name":"adguardhome"}') == '{}' ]] ||
	fail 'reinstalled firmware instance survived its stop'
sha256sum -c "$temporary/vendor.sha256" >/dev/null || fail 'firmware repair modified user data'
printf 'ok - firmware repository reinstall disables only the replaced service, preserving unrelated changes\n'

# Restore an older root-only YAML after installation, then enable for the first
# time. Exercise the real core migrator, ujail, atomic install and service start.
[[ $(sed -n 's/^schema_version: //p' "$yaml") == 34 ]] || fail 'fresh install rewrote the shipped YAML'
base=/etc/luci-app-adguardhome-core
bin=/usr/libexec/agh-manager/AdGuardHome
mkdir -m 0700 "$base"
(umask 077; touch "$base/no-auto")
printf '#!/bin/sh\ntouch /tmp/unmanaged-executed\n' >"$bin"
chmod 0755 "$bin"
if run /usr/share/luci-app-adguardhome/aghmanager start_disk "$yaml" ||
   run /bin/sh /usr/share/luci-app-adguardhome/core-manager.sh trusted; then
	fail 'unmanaged executable accepted'
fi
[[ ! -e /tmp/unmanaged-executed ]] || fail 'the unmanaged fixture ran'
cp /usr/bin/AdGuardHome "$bin"
(umask 077; printf '%s 1.0.3\n' "$(sha256sum "$bin" | cut -d ' ' -f1)" >"$base/active")
run /bin/sh /usr/share/luci-app-adguardhome/core-manager.sh trusted || fail 'firmware receipt rejected'
# Replacing an independently installed core requires an absent procd
# registration as well as an absent PID. Simulate a respawn delay.
service=/etc/init.d/AdGuardHome
worker=/usr/share/luci-app-adguardhome/aghmanager
gate=/var/run/luci-app-adguardhome-yaml
switch=/var/run/luci-app-adguardhome-core/switch.lock
keep=/lib/upgrade/keep.d/luci-app-adguardhome-manager
for path in /etc/config/aghmanager "$yaml" "$base/no-auto"; do
	grep -Fxq "$path" "$keep" || fail "missing sysupgrade settings: $path"
done
! grep -Eq '(/active|/previous|/pending|/usr/libexec/agh-manager|/etc/luci-app-adguardhome-core/?)$' "$keep" ||
	fail 'sysupgrade would restore stale trust data or the rollback image'
transaction_status() {
	local status=0
	AGH_CORE_TRANSACTION=1 run "$service" isrunning >/dev/null || status=$?
	[[ $status == "$1" ]] || fail "transaction status was $status instead of $1"
}
transaction_status 1
run /bin/ubus call service set '{"name":"aghmanager","instances":{"adguardhome":{"command":["/bin/false"],"respawn":["3600","30","0"]}}}'
for attempt in {1..100}; do
	[[ $(run /bin/ubus call service list '{"name":"aghmanager"}' | run /usr/bin/jsonfilter -e '@.aghmanager.instances.adguardhome.running') == false ]] && break
	sleep .02
done
transaction_status 3
run /bin/ubus call service delete '{"name":"aghmanager"}'
transaction_status 1
# An incomplete journal must prevent the external boot path from starting.
(umask 077; echo install > "$base/transaction")
if run "$service" boot; then fail 'boot bypassed a failed recovery'; fi
[[ -e $base/transaction && -z $(core_pid) ]] || fail 'failed recovery erased the pending journal'
rm "$base/transaction"
printf 'ok - manager requires a quiescent procd registration and successful boot recovery\n'
installed_schema=35
apply_settings template
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" &&
    -z $(core_pid) ]] || fail 'disabled template save did not migrate offline'
cp "$root/usr/share/luci-app-adguardhome/default.yaml" "$root/etc/AdGuardHome/AdGuardHome.yaml"
chown 0:0 "$root/etc/AdGuardHome/AdGuardHome.yaml"
chmod 0600 "$root/etc/AdGuardHome/AdGuardHome.yaml"
run /sbin/uci set aghmanager.config.enabled=1
run /sbin/uci set aghmanager.luci.redirect=none
run /sbin/uci commit aghmanager
run /etc/init.d/AdGuardHome start > "$temporary/restored-start.log" 2>&1 || fail 'restored old YAML did not start'
run /etc/init.d/AdGuardHome install_check || fail 'restored old YAML failed verification'
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" ]] ||
	fail 'restored YAML schema was not migrated to the installed core version'
apply_settings template
[[ $(sed -n 's/^schema_version: //p' "$root/etc/AdGuardHome/AdGuardHome.yaml") == "$installed_schema" &&
    -n $(core_pid) ]] || fail 'live template save did not migrate and resume'
printf 'ok - native RPC template reset, save and schema migration while disabled and running\n'
# A manager holds fd 7 only while switching. Outside actions cannot stop
# or replace its writer. Its children close that fd and bypass the shared lock.
original=$(core_pid)
exec 7>>"$switch"
run /usr/bin/flock -xn 7 || fail 'startup leaked the shared service lock'
for action in start restart reload trace stop shutdown boot network_ready tls_refresh; do
	if run "$service" "$action" 7>&-; then fail "unlocked coordinator action: $action"; fi
done
if run "$worker" start_disk "$yaml" 7>&-; then fail 'standalone procd entry bypassed the switch'; fi
[[ $(core_pid) == "$original" ]] || fail 'unrelated action replaced the switching writer'
AGH_CORE_TRANSACTION=1 run "$service" stop 7>&- > "$temporary/restored-stop.log" 2>&1 || fail 'transaction did not stop'
transaction_status 1
AGH_CORE_TRANSACTION=1 run "$service" start 7>&- || fail 'transaction could not resume'
AGH_CORE_TRANSACTION=1 run "$service" install_check 7>&- || fail 'transaction failed service verification'
transaction_status 0
exec 7>&-
run "$service" stop || fail 'manual stop failed after transaction'
printf 'ok - manager switch excludes outside service changes and releases the lock\n'
apply_settings template
[[ -z $(core_pid) ]] || fail 'template save undid a manual stop'
printf 'ok - fresh installation starts a restored root-only YAML through the real schema migrator\n'

# The old coordinator owns a real, supervised listener. Failure to retire its
# DNS path must block package initialization, even though APK extracts the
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
run /sbin/uci set aghmanager.luci.redirect=dnsmasq-upstream
run /sbin/uci set aghmanager.luci.run_from_memory=1
run /sbin/uci commit aghmanager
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
ram_identity > "$temporary/dns.identity"
check_mounts
touch "$root/tmp/dns-restart-failure"
if "$apk" --root "$root" --arch x86_64 --allow-untrusted --network=no \
	--repositories-file /dev/null --sync=no add "$temporary/package-2.apk" > "$temporary/failed-upgrade.log" 2>&1; then
	fail 'APK reported success while DNS withdrawal failed'
fi
grep -q 'Unable to stop AdGuard Home' "$temporary/failed-upgrade.log" || fail 'upgrade did not reach DNS withdrawal'
[[ -n $dns_core && $(core_pid) == "$dns_core" && -n $dns_monitor && $(monitor_pid) == "$dns_monitor" &&
   -n $dns_query_monitor && $(monitor_pid querylog_monitor) == "$dns_query_monitor" ]] ||
	fail 'failed DNS withdrawal lost the supervised listener or a monitor'
check_mounts
ram_identity > "$temporary/dns-failed.identity"
cmp "$temporary/dns.identity" "$temporary/dns-failed.identity" || fail 'failed DNS withdrawal changed RAM generation'
[[ $(run /sbin/uci get aghmanager.luci.managed_dnsmasq_upstream) == 53335 &&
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
if run /sbin/uci -q get aghmanager.luci.managed_dnsmasq_upstream; then fail 'DNS recovery marker remained'; fi
run_apk add "$temporary/package-3.apk"
run /etc/init.d/AdGuardHome install_check || fail 'repaired DNS upgrade did not start'
run /etc/init.d/AdGuardHome stop || fail 'recovered DNS service did not stop'
printf 'ok - failed DNS withdrawal preserves RAM data, core and both monitors, then recovers on upgrade\n'

# Enable the existing installation, then upgrade with actual pre/post scripts.
# The old core is stopped, replaced by the real coordinator and verified once.
first_start_line=$(( $(wc -l < "$root/tmp/system.log") + 1 ))
run /sbin/uci set aghmanager.config.enabled=1
run /sbin/uci set aghmanager.luci.redirect=none
run /sbin/uci set aghmanager.luci.run_from_memory=1
run /sbin/uci set aghmanager.luci.memory_writeback_interval=60
run /sbin/uci commit aghmanager
run /etc/init.d/AdGuardHome start > "$temporary/start.log" 2>&1 || fail 'enabled fixture did not start'
run /etc/init.d/AdGuardHome install_check || fail 'enabled fixture failed verification'
check_storage 1
mkdir "$ram/upgrade-cwd"
printf 'write-back-on-upgrade\n' > "$ram/upgrade-cwd/sentinel"
chown -R 853:853 "$ram/upgrade-cwd"
[[ -f $ram/upgrade-cwd/sentinel && ! -e $backing/upgrade-cwd/sentinel ]] ||
	fail 'upgrade sentinel was not confined to RAM'
ram_identity > "$temporary/upgrade.identity"
sha256sum "$root/etc/AdGuardHome/AdGuardHome.yaml" > "$temporary/upgrade-yaml.sha256"
run /sbin/uci show aghmanager | sort > "$temporary/upgrade.uci"
upgrade_core=$(core_pid)
upgrade_monitor=$(monitor_pid)
upgrade_query=$(monitor_pid querylog_monitor)
[[ $upgrade_core =~ ^[0-9]+$ && $upgrade_monitor =~ ^[0-9]+$ && $upgrade_query =~ ^[0-9]+$ ]] ||
	fail 'upgrade fixture lacks a unique core and both monitors'
# The old coordinator must flush its own stopped generation once, without a
# legacy adapter or a second write-back by the replacement.
cat >>"$root/etc/init.d/AdGuardHome" <<'CHECKPOINT'
if [ "$action" = stop ] && [ "$AGH_PLUGIN_UPGRADE" = 1 ]; then
	echo stopped >> /tmp/upgrade-wrapper
fi
CHECKPOINT
# Simulate a separate SSH shell. The package manager itself starts in /
# without the backing FD, so changing directory in a hook cannot fix this.
(
	cd "$ram/upgrade-cwd"
	exec 9<"$backing"
	( cd /; run_apk add "$temporary/package-4.apk" ) 9<&-
	[[ . -ef "$ram/upgrade-cwd" && /proc/$BASHPID/fd/9 -ef "$backing" ]] ||
		fail 'upgrade detached the open directory or backing FD'
	ram_identity > "$temporary/upgraded.identity"
	cmp "$temporary/upgrade.identity" "$temporary/upgraded.identity" || fail 'upgrade changed RAM generation'
	[[ -f /tmp/upgrade-checkpoint-ok && $(cat "$backing/upgrade-cwd/sentinel") == write-back-on-upgrade ]] ||
		fail 'upgrade did not persist RAM writes before coordinator startup'
)
[[ $(cat /tmp/upgrade-wrapper) == stopped &&
   ! -e $gate/ram-checkpoint && ! -e $gate/ram-resume ]] ||
	fail 'upgrade skipped the coordinator, stopped twice or kept its checkpoint'
run /etc/init.d/AdGuardHome install_check || fail 'enabled upgrade failed verification'
run /etc/init.d/AdGuardHome isrunning || fail 'enabled upgrade lost the core'
[[ ! -e /proc/$upgrade_core && ! -e /proc/$upgrade_monitor && ! -e /proc/$upgrade_query &&
   $(core_pid) =~ ^[0-9]+$ && $(monitor_pid) =~ ^[0-9]+$ && $(monitor_pid querylog_monitor) =~ ^[0-9]+$ ]] ||
	fail 'upgrade did not replace the old core and both monitors'
check_storage 1
run /sbin/uci show aghmanager | sort > "$temporary/upgraded.uci"
cmp "$temporary/upgrade.uci" "$temporary/upgraded.uci" || fail 'upgrade changed the enabled RAM settings'
[[ -L $root/etc/rc.d/S18AdGuardHome && ! -L $root/etc/rc.d/S19adguardhome ]] || fail 'enabled upgrade boot links are wrong'
[[ ! -e $root/etc/uci-defaults/40_luci-AdGuardHome ]] || fail 'enabled upgrade retained defaults'
[[ $(run /bin/ubus call service list '{"name":"AdGuardHome"}' | run /usr/bin/jsonfilter -e '@.AdGuardHome.instances.monitor.running') == true ]] || fail 'enabled upgrade lost the real monitor'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'enabled upgrade changed user YAML'
printf 'ok - native upgrade retains the open RAM directory, checkpoints data and restores DNS and both monitors\n'

# Exercise the installed RPC, its authenticated worker and both real processes.
core_before=$(core_pid)
monitor_before=$(monitor_pid)
[[ $core_before =~ ^[0-9]+$ && $monitor_before =~ ^[0-9]+$ ]] || fail 'apply fixture lacks unique core and monitor PIDs'
query_before=$(monitor_pid querylog_monitor)
run /sbin/uci set aghmanager.luci.memory_writeback_interval=222
if run /etc/init.d/AdGuardHome start; then fail 'pending UCI unexpectedly started'; fi
run /sbin/uci revert aghmanager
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
printf 'unchanged\n' > "$ram/incremental-sentinel"
touch -t 202601010000 "$ram/incremental-sentinel"
cp -p "$ram/incremental-sentinel" "$backing/incremental-sentinel"
chown 853:853 "$ram/incremental-sentinel" "$backing/incremental-sentinel"
disk_time=$(stat -c '%i:%y' "$backing/incremental-sentinel")
mkdir -p "$ram/filters"
printf 'download\n' > "$ram/filters/.9876543210987.txt123456"
printf 'old rule\n' > "$ram/filters/9876543210987.txt.old"
chown -R 853:853 "$ram/filters"
run /etc/init.d/AdGuardHome memory_writeback > "$temporary/incremental.log" 2>&1 || fail 'incremental write-back failed'
[[ $(stat -c '%i:%y' "$backing/incremental-sentinel") == "$disk_time" ]] || fail 'incremental write-back replaced unchanged file or its timestamp'
cmp "$ram/incremental-sentinel" "$backing/incremental-sentinel" || fail 'incremental write-back changed content'
[[ ! -e $backing/filters/.9876543210987.txt123456 ]] || fail 'live write-back persisted a rule download'
[[ -f $ram/filters/9876543210987.txt.old && -f $backing/filters/9876543210987.txt.old ]] || fail 'live write-back removed an old rule'
[[ $(core_pid) == "$core_before" && $(monitor_pid) == "$monitor_before" ]] || fail 'incremental write-back restarted a service'
printf 'ok - native live incremental write-back skips unchanged files without restarting services\n'

printf 'write-back-on-force\n' > "$ram/force-sentinel"
chown 853:853 "$ram/force-sentinel"
chmod 0600 "$ram/force-sentinel"
[[ ! -e $backing/force-sentinel ]] || fail 'force sentinel was not written to RAM'
(
	cd "$ram/upgrade-cwd"
	( cd /; apply_settings 1 1 )
	[[ . -ef "$ram/upgrade-cwd" ]] || fail 'force apply replaced the open directory'
	ram_identity > "$temporary/force.identity"
	cmp "$temporary/upgrade.identity" "$temporary/force.identity" || fail 'force apply replaced the RAM generation'
)
core_after=$(core_pid)
monitor_after=$(monitor_pid)
[[ $core_after =~ ^[0-9]+$ && $monitor_after =~ ^[0-9]+$ &&
   $core_after != "$core_before" && $monitor_after != "$monitor_before" ]] || fail 'force apply did not replace core and monitor PIDs'
[[ ! -e /proc/$core_before && ! -e /proc/$monitor_before ]] || fail 'force apply left an old core or monitor process'
check_storage 1
[[ $(cat "$backing/force-sentinel") == write-back-on-force ]] || fail 'force apply lost RAM write-back'
[[ ! -e $ram/filters/9876543210987.txt.old && ! -e $backing/filters/9876543210987.txt.old ]] || fail 'stopped write-back retained an unreferenced old rule'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'force apply changed user YAML'
run /etc/init.d/AdGuardHome install_check || fail 'force apply failed service verification'
printf 'ok - native forced RPC apply replaces core and monitor, writes RAM data back and preserves YAML\n'

# Keep a separate shell inside persistent data, as on a router with an open
# SSH session. Neither storage transition nor a normal stop should disturb it.
(
	cd "$backing"
	printf 'from-ram\n' > "$ram/switch"
	chown 853:853 "$ram/switch"
	[[ ! -e switch ]] || fail 'RAM write bypassed the checkpoint'
	( cd /; apply_settings 0 1 /etc/AdGuardHome 0 )
	run /etc/init.d/AdGuardHome install_check || fail 'RAM to disk service verification failed'
	check_storage 0
	[[ . -ef $backing && $(cat switch) == from-ram && $(core_pid) != "$core_after" ]] ||
		fail 'disk mode lost the stopped RAM write or kept its writer'
	disk_pid=$(core_pid)
	printf 'from-disk\n' > switch
	( cd /; apply_settings 0 1 /etc/AdGuardHome 1 )
	run /etc/init.d/AdGuardHome install_check || fail 'disk to RAM service verification failed'
	check_storage 1
	[[ . -ef $backing && $(cat "$ram/switch") == from-disk && $(core_pid) != "$disk_pid" ]] ||
		fail 'RAM mode did not seed from the new disk data or retained the disk writer'
	printf 'last-write\n' > "$ram/switch"
	[[ $(cat switch) == from-disk ]] || fail 'RAM data aliases persistent storage'
	( cd /; run /etc/init.d/AdGuardHome stop ) > "$temporary/stop.log" 2>&1 || fail 'fixture did not stop'
	[[ . -ef $backing && $(cat switch) == last-write && ! -e $memory && -z $(core_pid) ]] ||
		fail 'stop lost the final RAM write or retained the runtime'
	check_mounts
	sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'storage switch changed user YAML'
)
printf 'ok - RPC switches RAM to disk and back with persistent YAML, working DNS and no host mounts\n'

# A database configured with an absolute path under the disk data tree
# would be overwritten by the next RAM checkpoint. Stay entirely local.
cp -p "$yaml" "$temporary/path-test.yaml"
sed -i '/^statistics:/,/^[^ ]/s|^  dir_path:.*|  dir_path: /etc/AdGuardHome/data|' "$yaml"
grep -qx '  dir_path: /etc/AdGuardHome/data' "$yaml" || fail 'missing statistics path fixture'
run /etc/init.d/AdGuardHome start || fail 'local fallback failed'
check_storage 0 1
run /etc/init.d/AdGuardHome install_check || fail 'fallback failed service verification'
run /etc/init.d/AdGuardHome stop || fail 'fallback did not stop'
cp -p "$temporary/path-test.yaml" "$yaml"
printf 'ok - explicit persistent statistics directory keeps both databases local\n'

# A successful rebind clears querylog-paused. Check the intervening syslog
# too, so a spurious first tick cannot disappear behind final readiness.
tail -n +"$first_start_line" "$root/tmp/system.log" > "$temporary/monitor-start.log"
if grep -E 'AdGuardHome: (Unable to check live query log space|Query log path or process is unverified|Live query log space check timed out)' "$temporary/monitor-start.log"; then
	fail 'query log guard reported a failure on startup, upgrade, force apply or storage switch'
fi
run /sbin/uci set aghmanager.config.enabled=0
run /sbin/uci commit aghmanager
mkdir "$root/etc/EmptyWork"
apply_settings 0 0 /etc/EmptyWork
[[ $(run /sbin/uci get aghmanager.config.work_dir) == /etc/EmptyWork ]] || fail 'disabled directory switch failed'
run_apk add "$temporary/package-5.apk"
[[ ! -e $root/etc/EmptyWork/AdGuardHome.yaml && ! -e $root/etc/uci-defaults/40_luci-AdGuardHome &&
   ! -e $root/var/run/luci-app-adguardhome-yaml/removing ]] || fail 'empty disabled upgrade seeded YAML or left a maintenance gate'
! run /etc/init.d/AdGuardHome isrunning || fail 'disabled upgrade started the core'
run /sbin/uci set aghmanager.config.enabled=1
run /sbin/uci commit aghmanager
run /etc/init.d/AdGuardHome start || fail 'first enabled start after empty upgrade failed'
[[ -s $root/etc/EmptyWork/AdGuardHome.yaml ]] || fail 'first enabled start did not seed YAML'
run /etc/init.d/AdGuardHome install_check || fail 'new workdir failed startup verification'
run /etc/init.d/AdGuardHome stop || fail 'new workdir did not stop'
run /sbin/uci set aghmanager.config.enabled=0
run /sbin/uci commit aghmanager
apply_settings 0 0 /etc/AdGuardHome
run /etc/init.d/AdGuardHome install_check || fail 'disabled upgrade failed verification'
! run /etc/init.d/AdGuardHome isrunning || fail 'restoring disabled workdir started the core'
[[ -L $root/etc/rc.d/S18AdGuardHome ]] || fail 'disabled upgrade lost coordinator boot links'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'disabled upgrade changed user YAML'
printf 'ok - native disabled upgrade keeps core stopped and coordinator enabled\n'
apply_settings 1 0
[[ -z $(core_pid) && -z $(monitor_pid) ]] || fail 'disabled force apply started core or monitor'
sha256sum -c "$temporary/upgrade-yaml.sha256" >/dev/null || fail 'disabled force apply changed user YAML'
printf 'ok - native disabled force apply keeps core and monitor stopped\n'

# A successful uninstall must stop the real RAM core, write back its data, and
# remove only plugin state. The YAML, user UCI, data and adjacent files remain.
run /sbin/uci set aghmanager.config.enabled=1
run /sbin/uci set aghmanager.luci.run_from_memory=1
run /sbin/uci set aghmanager.luci.memory_writeback_interval=0
# Compare with the user's settings before the RAM jail guard is installed.
# The complete user list and the absence of both guard entries matter.
printf 'owned by user\n' > "$root/etc/agh-user-mount"
run /sbin/uci add_list aghmanager.config.jail_mount=/etc/agh-user-mount
run /sbin/uci commit aghmanager
run /sbin/uci export aghmanager | sed '/option managed_/d' > "$temporary/user-uci"
run /etc/init.d/AdGuardHome start > "$temporary/ram-start.log" 2>&1 || fail 'RAM fixture did not start'
run /etc/init.d/AdGuardHome install_check || fail 'RAM core failed verification'
check_storage 1
[[ $(run /sbin/uci get aghmanager.luci.managed_jail_mount) == /etc/AdGuardHome/data ]] ||
	fail 'RAM data guard missing before uninstall'
printf 'write-back-on-uninstall\n' > "$ram/lifecycle-sentinel"
chown 853:853 "$ram/lifecycle-sentinel"
chmod 0600 "$ram/lifecycle-sentinel"
[[ ! -e $backing/lifecycle-sentinel ]] || fail 'sentinel was not written to RAM'
printf 'keep-adjacent\n' > "$root/etc/AdGuardHome/adjacent"
sha256sum "$root/etc/AdGuardHome/AdGuardHome.yaml" "$root/etc/AdGuardHome/adjacent" > "$temporary/user.sha256"
printf '%s\n' '15 6 * * * /bin/true # managed elsewhere' >> /etc/crontabs/root
run /bin/sh /usr/share/luci-app-adguardhome/core-manager.sh auto_on '' 23:49
grep -Fq '49,9,29 23,0 * * * /bin/sh /usr/share/luci-app-adguardhome/core-manager.sh scheduled' /etc/crontabs/root ||
	fail 'no custom daily schedule before uninstall'
sha256sum "$bin" "$base/active" "$base/schedule" > "$temporary/managed.sha256"
run_apk del luci-app-adguardhome-manager
grep -Fqx '15 6 * * * /bin/true # managed elsewhere' /etc/crontabs/root &&
	! grep -Fq 'core-manager.sh scheduled' /etc/crontabs/root || fail 'bad crontab after uninstall'
sha256sum -c "$temporary/managed.sha256" >/dev/null || fail 'uninstall lost the managed executable or trust state'
[[ ! -e $keep ]] || fail 'uninstall left the manager keep list'
[[ -z $(core_pid) && -x $bin ]] || fail 'uninstall left a core running or removed the firmware seed'
sha256sum -c "$temporary/vendor.sha256" >/dev/null || fail 'uninstall changed the firmware service'
check_mounts
[[ $(cat "$backing/lifecycle-sentinel") == write-back-on-uninstall ]] || fail 'successful uninstall lost RAM writes'
sha256sum -c "$temporary/user.sha256" >/dev/null || fail 'successful uninstall changed YAML or adjacent user files'
run /sbin/uci export aghmanager | sed '/option managed_/d' > "$temporary/removed-uci"
cmp "$temporary/user-uci" "$temporary/removed-uci" || {
	diff -u "$temporary/user-uci" "$temporary/removed-uci" || :
	fail 'successful uninstall changed user UCI fields'
}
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
cp "$temporary/driver.sh" "$temporary/apply.uc" "$temporary/packages.adb" "$temporary/"*.apk "$root/test/"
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

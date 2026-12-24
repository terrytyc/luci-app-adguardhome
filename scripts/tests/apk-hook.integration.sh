#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Isolated APK integration check; included by scripts/test.sh --full.
# APK_BIN=/path/to/apk STATIC_BUSYBOX=/path/to/static/busybox bash "$0"
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
apk=${APK_BIN:-${SDK:-/root/sdk-x86-64}/staging_dir/host/bin/apk}
hook=${APK_HOOK_FILE:-$repo/luci-app-adguardhome/root/lib/apk/commit_hooks.d/90-luci-app-adguardhome}
init=${APK_INIT_FILE:-$repo/luci-app-adguardhome/root/etc/init.d/AdGuardHome}
busybox=${STATIC_BUSYBOX:-$(command -v busybox || true)}
uci_root=${ADGUARDHOME_TEST_UCI_ROOT:-${TARGET_ROOT:-${SDK:-/root/sdk-x86-64}/staging_dir/target-x86_64_musl/root-x86}}
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ $# == 0 ]] || die 'usage: APK_BIN=... STATIC_BUSYBOX=... APK_HOOK_FILE=... APK_INIT_FILE=... APK_HOOK_TEST_TMPDIR=... bash scripts/tests/apk-hook.integration.sh'
[[ $(id -u) == 0 ]] || die 'this isolated chroot integration test requires root'
[[ -x $apk ]] || die "native SDK apk is unavailable: $apk"
[[ -f $hook ]] || die "production commit hook is unavailable: $hook"
[[ -f $init ]] || die "production coordinator is unavailable: $init"
[[ -n $busybox && -x $busybox ]] || die 'a static BusyBox is required; set STATIC_BUSYBOX'
[[ -x $uci_root/sbin/uci ]] || die 'native UCI is required; set ADGUARDHOME_TEST_UCI_ROOT'
version=$("$apk" --version)
[[ $version == 'apk-tools 3.'* ]] || die "APK v3 is required: $version"

test_parent=$(cd -- "${APK_HOOK_TEST_TMPDIR:-/tmp}" && pwd -P)
temporary=$(mktemp -d "$test_parent/adguardhome-apk-hook.XXXXXX")
cache_server_pid=
cleanup() {
	local rc=$?
	trap - EXIT
	if [[ -n $cache_server_pid ]]; then
		kill "$cache_server_pid" 2>/dev/null || true
		wait "$cache_server_pid" 2>/dev/null || true
	fi
	case "$temporary" in
		"$test_parent"/adguardhome-apk-hook.??????) rm -rf -- "$temporary" ;;
		*) printf 'Refusing to remove unexpected test directory: %s\n' "$temporary" >&2; exit 1 ;;
	esac
	exit "$rc"
}
trap cleanup EXIT
root=$temporary/root
mkdir -p "$root/bin" "$root/dev" "$root/etc/init.d" "$root/etc/config" "$root/etc/rc.d" \
	"$root/lib/apk/commit_hooks.d" "$root/var/run" "$root/sbin" "$root/tmp/.uci"
cp "$uci_root/sbin/uci" "$root/sbin/uci"
cp -P "$uci_root/lib"/ld-musl-*.so.1 "$uci_root/lib/libc.so" \
	"$uci_root/lib/libgcc_s.so.1" "$uci_root/lib"/libuci.so* \
	"$uci_root/lib"/libubox.so* "$root/lib/"
printf "config probe 'test'\n option value 'committed'\n" >"$root/etc/config/network"
cp "$busybox" "$root/bin/busybox"
chmod 0755 "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
: >"$root/dev/null"
chroot "$root" /bin/sh -c ':' || die 'STATIC_BUSYBOX must run without libraries inside an empty chroot'
chroot "$root" /bin/busybox --install -s /bin

. "$repo/luci-app-adguardhome/tests/lib/function-body.sh"
helper_dir=$repo/luci-app-adguardhome/scripts
awk -v helper_dir="$helper_dir" -f "$helper_dir/expand-helpers.awk" "$init" >"$temporary/init.expanded"

# Package scripts and the unmodified hook run in chroot. Keep production
# fingerprint/snapshot/reconcile decisions; stub only OpenWrt service/UCI calls.
cat >"$root/etc/init.d/AdGuardHome" <<'SH'
#!/bin/sh
set -eu
CORE_BINARY=/usr/libexec/agh-manager/AdGuardHome
OFFICIAL_SERVICE=/usr/share/luci-app-adguardhome/aghmanager
OFFICIAL_CONFIG=aghmanager
PLUGIN_CONFIG=aghmanager
OFFICIAL_SECTION=config
YAML_JOB_RUNTIME_DIR=/var/run/luci-app-adguardhome-yaml
NORMALIZER_RUNTIME_DIR=/var/run/luci-app-adguardhome
uci_guard_no_delta() { return 0; }
config_load() { [ "$1" = "$PLUGIN_CONFIG" ] && read -r CONFIG_config_enabled </fixture-enabled; }
validate_loaded_merged_sections() { return 0; }
monitors_running() { return 0; }
official_running() { [ -f /core-running ]; }
# Model procd independently of the worker PID. A manual coordinator
# stop removes the object. Losing only the supervised core leaves it present.
ubus() {
	[ "$*" = '-t 2 -S call service list {"name":"AdGuardHome"}' ] || return 1
	if [ -f /coordinator-active ]; then printf '{"AdGuardHome":{}}\n'; else printf '{}\n'; fi
}
jsonfilter() { [ "$*" = '-e @.AdGuardHome' ] && sed -n 's/^{"AdGuardHome":{}}$/{}/p'; }
run_locked() { printf 'decision:%s:changed=%s\n' "$1" "$2" >>/events; "$@"; }
orchestrate_core_locked() { printf 'orchestrate\n' >>/events; "$OFFICIAL_SERVICE" start; }
stop_wrapper_locked() { [ "$1" = 0 ] && "$OFFICIAL_SERVICE" stop; }
sync_monitor_instance() { printf 'monitor:sync\n' >>/events; }
log_error() { :; }
SH
for name in entry_metadata root_private_directory root_private_file bounded_private_file \
	managed_enabled load_managed_sections core_package_fingerprint coordinator_present \
	installation_complete apk_reconcile_locked apk_commit; do
	function_body "$temporary/init.expanded" "$name" >>"$root/etc/init.d/AdGuardHome"
done
cat >>"$root/etc/init.d/AdGuardHome" <<'SH'
{ [ "$#" = 2 ] || [ "$#" = 4 ]; } && [ "$1" = apk_commit ] || exit 90
read -r enabled </fixture-enabled
printf 'hook:%s:enabled=%s\n' "$2" "$enabled" >>/events
shift; apk_commit "$@"
SH
chmod 0755 "$root/etc/init.d/AdGuardHome"
cat >"$temporary/post-upgrade" <<'SH'
#!/bin/sh
set -eu
printf 'core:post-upgrade\n' >>/events
/usr/share/luci-app-adguardhome/aghmanager start
SH

mkdir -p "$root/usr/libexec/agh-manager"
printf 'managed binary\n' >"$root/usr/libexec/agh-manager/AdGuardHome"
sha256sum "$root/usr/libexec/agh-manager/AdGuardHome" > "$temporary/managed.sha256"
for revision in 1 2 3; do
	payload=$temporary/payload-$revision
	mkdir -p "$payload/usr/share/luci-app-adguardhome"
	{
		printf '#!/bin/sh\nset -eu\nversion=%s\n' "$revision"
		cat <<'SH'
printf 'core:%s:v%s\n' "$1" "$version" >>/events
case "$1" in
	start) : >/core-running ;;
	stop) rm -f /core-running ;;
	enable) ln -sf /usr/share/luci-app-adguardhome/aghmanager /etc/rc.d/S99aghmanager ;;
	disable) rm -f /etc/rc.d/S99aghmanager ;;
	*) exit 92 ;;
esac
SH
	} >"$payload/usr/share/luci-app-adguardhome/aghmanager"
	chmod 0755 "$payload/usr/share/luci-app-adguardhome/aghmanager"
	"$apk" mkpkg --info name:luci-app-adguardhome-manager --info "version:$revision.0-r0" \
		--info arch:noarch --files "$payload" --script "post-upgrade:$temporary/post-upgrade" \
		--output "$temporary/luci-app-adguardhome-manager-$revision.0-r0.apk" >"$temporary/mkpkg-$revision.log" 2>&1 || {
		cat "$temporary/mkpkg-$revision.log" >&2; die "could not build dummy core $revision";
	}
done

"$apk" mkndx --allow-untrusted --output "$temporary/packages.adb" \
	"$temporary"/luci-app-adguardhome-manager-*.apk

apk_transaction() {
	"$apk" --root "$root" --arch x86_64 --allow-untrusted --network=no \
		--repositories-file /dev/null --repository "$temporary/packages.adb" \
		--sync=no "$@" >"$temporary/apk.log" 2>&1 || {
		cat "$temporary/apk.log" >&2; die 'native APK transaction failed';
	}
}
apk_transaction add --initdb luci-app-adguardhome-manager=1.0-r0
cp "$hook" "$root/lib/apk/commit_hooks.d/90-luci-app-adguardhome"
chmod 0755 "$root/lib/apk/commit_hooks.d/90-luci-app-adguardhome"

for enabled in 0 1; do
	revision=$((enabled + 2))
	printf '%s\n' "$enabled" >"$root/fixture-enabled"
	chroot "$root" /usr/share/luci-app-adguardhome/aghmanager enable
	: >"$root/events"
	apk_transaction add "luci-app-adguardhome-manager=$revision.0-r0"
	expected=$(printf 'hook:pre-commit:enabled=%s\ncore:post-upgrade\ncore:start:v%s\nhook:post-commit:enabled=%s\ndecision:apk_reconcile_locked:changed=0\ncore:disable:v%s\n' \
		"$enabled" "$revision" "$enabled" "$revision"
		if [[ $enabled == 0 ]]; then printf 'core:stop:v%s\nmonitor:sync' "$revision"
		fi)
	[[ $(<"$root/events") == "$expected" ]] || {
		cat "$root/events" >&2; cat "$temporary/apk.log" >&2;
		die "unexpected native commit-hook ordering for enabled=$enabled";
	}
	if [[ $enabled == 0 ]]; then
		[[ ! -e $root/core-running ]] || die 'post-commit did not stop the disabled core started by post-upgrade'
	else
		[[ -f $root/core-running ]] || die 'enabled core did not remain running'
	fi
	[[ ! -e $root/etc/rc.d/S99aghmanager && ! -L $root/etc/rc.d/S99aghmanager ]] || die 'core upgrade left worker autostart enabled'
	printf 'ok - native APK pre-commit -> core post-upgrade/start -> post-commit (enabled=%s)\n' "$enabled"
done

# Same-version reinstall preserves contents/mtime/size; inode replacement must
# leave the independent managed binary and resumed service undisturbed.
before_metadata=$(LC_ALL=C ls -ln "$root/usr/libexec/agh-manager/AdGuardHome" "$root/usr/share/luci-app-adguardhome/aghmanager")
before_inode=$(ls -i "$root/usr/libexec/agh-manager/AdGuardHome" "$root/usr/share/luci-app-adguardhome/aghmanager")
chroot "$root" /usr/share/luci-app-adguardhome/aghmanager enable
: >"$root/events"
apk_transaction fix --reinstall luci-app-adguardhome-manager
[[ $(<"$root/events") == "$expected" ]] || {
	cat "$root/events" >&2; cat "$temporary/apk.log" >&2;
	die 'same-version reinstall disturbed the upgraded worker';
}
[[ $(LC_ALL=C ls -ln "$root/usr/libexec/agh-manager/AdGuardHome" "$root/usr/share/luci-app-adguardhome/aghmanager") == "$before_metadata" ]] ||
	die 'same-version reinstall unexpectedly changed non-inode metadata'
[[ $(ls -i "$root/usr/libexec/agh-manager/AdGuardHome" "$root/usr/share/luci-app-adguardhome/aghmanager") != "$before_inode" ]] ||
	die 'same-version reinstall did not replace a worker inode'
[[ -f $root/core-running ]] || die 'same-version reinstall left enabled core stopped'
[[ ! -e $root/etc/rc.d/S99aghmanager && ! -L $root/etc/rc.d/S99aghmanager ]] || die 'same-version reinstall left worker autostart enabled'
sha256sum -c "$temporary/managed.sha256" >/dev/null || die 'reinstall modified the managed core'
printf 'ok - native same-version reinstall replaced worker exactly once and preserved managed core\n'

# An unrelated package transaction must repair accidental worker autostart
# without disturbing an already-correct enabled/stopped runtime state.
for enabled in 0 1; do
	payload=$temporary/unrelated-$enabled
	mkdir -p "$payload/usr/share"
	printf '%s\n' "$enabled" >"$payload/usr/share/apk-hook-unrelated-version"
	"$apk" mkpkg --info name:unrelated-hook-test --info "version:$((enabled + 1)).0-r0" \
		--info arch:noarch --files "$payload" --output "$temporary/unrelated-$enabled.apk" \
		>"$temporary/unrelated.log" 2>&1 || {
		cat "$temporary/unrelated.log" >&2; die 'could not build unrelated package';
	}
	printf '%s\n' "$enabled" >"$root/fixture-enabled"
	if [[ $enabled == 0 ]]; then rm -f "$root/core-running"; else : >"$root/core-running"; fi
	chroot "$root" /usr/share/luci-app-adguardhome/aghmanager enable
	[[ -L $root/etc/rc.d/S99aghmanager ]] || die 'fixture did not enable worker autostart'
	: >"$root/events"
	apk_transaction add "$temporary/unrelated-$enabled.apk"
	expected=$(printf 'hook:pre-commit:enabled=%s\nhook:post-commit:enabled=%s\ndecision:apk_reconcile_locked:changed=0\ncore:disable:v3' "$enabled" "$enabled")
	[[ $(<"$root/events") == "$expected" ]] || {
		cat "$root/events" >&2; cat "$temporary/apk.log" >&2;
		die "unrelated package disturbed the core for enabled=$enabled";
	}
	[[ $(<"$root/usr/share/apk-hook-unrelated-version") == "$enabled" ]] || die 'unrelated package was not committed'
	[[ ! -e $root/etc/rc.d/S99aghmanager && ! -L $root/etc/rc.d/S99aghmanager ]] || die 'unrelated transaction left worker autostart enabled'
	if [[ $enabled == 0 ]]; then
		[[ ! -e $root/core-running ]] || die 'unrelated transaction started the disabled core'
	else
		[[ -f $root/core-running ]] || die 'unrelated transaction stopped the enabled core'
	fi
	printf 'ok - native unrelated package repairs autostart without changing runtime (enabled=%s)\n' "$enabled"
done

# The same unrelated transaction must honor an explicit stop but repair an
# unexpected core exit while the coordinator still owns the enabled service.
chroot "$root" /usr/share/luci-app-adguardhome/aghmanager stop
expected=${expected%$'\ncore:disable:v3'}
: >"$root/events"
apk_transaction del unrelated-hook-test
[[ ! -e $root/core-running && $(<"$root/events") == "$expected" ]] ||
	die 'unrelated APK transaction undid a manual coordinator stop'
: >"$root/coordinator-active"
: >"$root/events"
apk_transaction add "$temporary/unrelated-1.apk"
[[ -f $root/core-running && $(<"$root/events") == "$expected"$'\norchestrate\ncore:start:v3' ]] ||
	die 'unrelated APK transaction failed to recover the supervised core'
printf 'ok - native unrelated APK keeps a manual stop and recovers a lost supervised core\n'

# A native pre-commit failure must prevent even unrelated payload replacement.
# The production hook uses real UCI; package-script failures cannot substitute
# for this boundary because APK still unpacks and runs later scripts.
payload=$temporary/guard-payload
mkdir -p "$payload/usr/share"
printf 'must-not-install\n' >"$payload/usr/share/guard-payload"
"$apk" mkpkg --info name:uci-guard-hook-test --info version:1-r0 --info arch:noarch \
	--files "$payload" --output "$temporary/uci-guard.apk"
printf "config probe 'test'\n option value 'committed'\n" >"$root/etc/config/network"
chroot "$root" /sbin/uci set network.test.value=pending
pending=$(chroot "$root" /sbin/uci changes)
committed=$(cksum <"$root/etc/config/network")
: >"$root/events"
guard_rc=0
"$apk" --root "$root" --arch x86_64 --allow-untrusted --network=no \
	--repositories-file /dev/null --sync=no add "$temporary/uci-guard.apk" \
	>"$temporary/guard.log" 2>&1 || guard_rc=$?
[[ $guard_rc != 0 ]] || die 'native pre-commit did not fail the APK transaction'
grep -Fq 'Commit or revert pending UCI changes' "$temporary/guard.log" || die 'UCI guard was not reached'
[[ ! -e $root/usr/share/guard-payload ]] || die 'blocked transaction installed its payload'
[[ ! -s $root/events ]] || die 'blocked transaction touched the core'
[[ $(chroot "$root" /sbin/uci changes) == "$pending" ]] || die 'blocked transaction changed UCI delta'
[[ $(cksum <"$root/etc/config/network") == "$committed" ]] || die 'blocked transaction committed UCI'
chroot "$root" /sbin/uci revert network
apk_transaction add "$temporary/uci-guard.apk"
[[ -f $root/usr/share/guard-payload ]] || die 'clean retry did not install payload'
printf 'ok - native pre-commit blocks payload and preserves real UCI pending changes\n'

# Prepare a signed remote repository before stopping the core. Explicit cache
# targets must include their dependencies, without caching/upgrading WORLD.
cache_root=$temporary/cache-root
cache_feed=$temporary/cache-feed
cache_dir=$temporary/cache
cache_keys=$temporary/cache-keys
cache_repositories=$temporary/cache-repositories
cp -a "$root" "$cache_root"
mkdir -p "$cache_feed" "$cache_dir" "$cache_keys" "$temporary/empty-keys"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
	-out "$temporary/cache-key.pem" 2>/dev/null
openssl pkey -in "$temporary/cache-key.pem" -pubout -out "$cache_keys/test.pem" 2>/dev/null
for revision in 1 2; do
	for name in cache-main cache-locale cache-dependency cache-unrelated; do
		payload=$temporary/$name-$revision
		mkdir -p "$payload/usr/share"
		printf '%s\n' "$revision" >"$payload/usr/share/$name"
		depends=()
		case "$name" in
			cache-main) depends=(--info "depends:cache-dependency>=$revision-r0") ;;
			cache-locale) depends=(--info "depends:cache-main>=$revision-r0") ;;
		esac
		"$apk" mkpkg --info "name:$name" --info "version:$revision-r0" \
			--info arch:noarch "${depends[@]}" --files "$payload" \
			--output "$cache_feed/$name-$revision-r0.apk" >/dev/null
	done
done
"$apk" mkndx --allow-untrusted --sign-key "$temporary/cache-key.pem" \
	--output "$cache_feed/packages.adb" "$cache_feed/"*.apk >/dev/null
cached_apk() {
	"$apk" --root "$cache_root" --arch x86_64 --keys-dir "$cache_keys" \
		--cache-dir "$cache_dir" --repositories-file "$cache_repositories" --sync=no "$@"
}
cached_apk --network=no --repositories-file /dev/null --repository "$cache_feed/packages.adb" \
	--scripts=no add cache-main=1-r0 cache-locale=1-r0 cache-dependency=1-r0 cache-unrelated=1-r0 \
	>"$temporary/cache-install.log" 2>&1
sed -i -e 's/^cache-main=.*/cache-main@fixture/' -e 's/^cache-locale=.*/cache-locale@fixture/' \
	-e '/^cache-dependency=/d' -e 's/^cache-unrelated=.*/cache-unrelated/' "$cache_root/etc/apk/world"

# A loopback HTTP server exercises APK's actual download/cache path; local
# file repositories intentionally bypass package caching. Python is already
# present for the native YAML tests, and no router dependency is introduced.
python3 - "$cache_feed" "$temporary/cache-port" <<'PY' >"$temporary/cache-http.log" 2>&1 &
import functools, http.server, sys
server = http.server.HTTPServer(('127.0.0.1', 0), functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1]))
with open(sys.argv[2], 'w') as port:
    port.write(str(server.server_port))
server.serve_forever()
PY
cache_server_pid=$!
for attempt in {1..100}; do [[ -s $temporary/cache-port ]] && break; sleep .02; done
[[ -s $temporary/cache-port ]] || die 'cache test HTTP server did not start'
printf '@fixture http://127.0.0.1:%s/packages.adb\n' "$(cat "$temporary/cache-port")" >"$cache_repositories"
cached_apk update >"$temporary/cache-update.log" 2>&1
chroot "$cache_root" /usr/share/luci-app-adguardhome/aghmanager start
: >"$cache_root/events"
cache_installed=$(cksum <"$cache_root/lib/apk/db/installed")
mv "$cache_feed/cache-dependency-2-r0.apk" "$temporary/missing-dependency.apk"
if cached_apk cache --upgrade download cache-main@fixture cache-locale@fixture \
	>"$temporary/cache-missing.log" 2>&1; then
	die 'pre-download unexpectedly accepted its missing dependency'
fi
[[ -f $cache_root/core-running && ! -s $cache_root/events ]] || die 'failed pre-download touched the core'
[[ $(cksum <"$cache_root/lib/apk/db/installed") == "$cache_installed" ]] || die 'pre-download changed installed packages'
mv "$temporary/missing-dependency.apk" "$cache_feed/cache-dependency-2-r0.apk"
cached_apk cache --upgrade download cache-main@fixture cache-locale@fixture \
	>"$temporary/cache-download.log" 2>&1
[[ $(find "$cache_dir" -name '*.apk' | wc -l) == 3 ]] || die 'cache did not contain exactly the two targets and dependency'
if grep -q 'cache-unrelated-2-r0.apk' "$temporary/cache-http.log"; then
	die 'targeted pre-download fetched an unrelated WORLD upgrade'
fi
kill "$cache_server_pid"
wait "$cache_server_pid" 2>/dev/null || true
cache_server_pid=
if cached_apk --keys-dir "$temporary/empty-keys" --network=no add --simulate --upgrade \
	cache-main@fixture cache-locale@fixture >"$temporary/cache-untrusted.log" 2>&1; then
	die 'offline upgrade accepted an untrusted cached index'
fi
grep -q 'UNTRUSTED signature' "$temporary/cache-untrusted.log" || die 'untrusted-index test missed signature validation'
cached_apk --network=no add --simulate --upgrade cache-main@fixture cache-locale@fixture \
	>"$temporary/cache-simulate.log" 2>&1
[[ -f $cache_root/core-running && ! -s $cache_root/events ]] || die 'cache preparation or simulation touched the core'
[[ $(cksum <"$cache_root/lib/apk/db/installed") == "$cache_installed" ]] || die 'cache preparation changed installed packages'
pending=$(chroot "$cache_root" /sbin/uci -q changes)
# Only the internal worker stops during offline upgrade. The coordinator is
# still active and must restore it when APK finishes.
[[ -f $cache_root/coordinator-active ]] || die 'offline upgrade lost its coordinator'
[[ -z $pending ]] && chroot "$cache_root" /usr/share/luci-app-adguardhome/aghmanager stop && \
	cached_apk --network=no add --upgrade cache-main@fixture cache-locale@fixture \
	>"$temporary/cache-offline.log" 2>&1
for name in cache-main cache-locale cache-dependency; do
	[[ $(<"$cache_root/usr/share/$name") == 2 ]] || die "offline upgrade missed $name"
done
[[ $(<"$cache_root/usr/share/cache-unrelated") == 1 ]] || die 'offline target upgrade changed an unrelated package'
[[ -f $cache_root/core-running ]] || die 'offline APK post-commit did not restore the enabled core'
printf 'ok - signed target/dependency pre-download preserves service on failure and upgrades offline without unrelated WORLD packages\n'

# APK still removes a package after pre-deinstall fails. Exercise the current
# Makefile bodies under the real platform default_prerm and native APK, with
# only service execution/maintenance locks isolated. Recovery data must stay,
# and no recovery start may run immediately before the coordinator is deleted.
platform_functions=$uci_root/lib/functions.sh
[[ -f $platform_functions ]] || platform_functions=${SDK:-/root/sdk-x86-64}/feeds/base_root/package/base-files/files/lib/functions.sh
[[ -f $platform_functions ]] || die 'OpenWrt platform functions are missing'
cp "$platform_functions" "$root/lib/functions.sh"
for name in entry_metadata root_private_directory root_private_file; do
	function_body "$temporary/init.expanded" "$name" >>"$root/removal-helpers"
done
cat >>"$root/removal-helpers" <<'SH'
run_bounded() { shift 2; "$@"; }
begin_yaml_maintenance() { :; }
rollback_yaml_maintenance() { :; }
finish_yaml_maintenance() { :; }
SH
for phase in prerm postrm; do
	{
		printf '#!/bin/sh\n. /lib/functions.sh\n. /removal-helpers\npkgname=removal-failure-test\n'
		[[ $phase != prerm ]] || printf 'default_prerm\n'
		awk -v phase="$phase" '
			$0 == "define Package/$(PKG_NAME)/" phase { copying=1; next }
			copying && /^endef$/ { exit }
			copying && !/^\$\(AdGuardHome\// { gsub(/\$\$/, "$"); print }
		' "$repo/luci-app-adguardhome/Makefile"
	} >"$temporary/$phase"
done
payload=$temporary/removal-payload
mkdir -p "$payload/etc/init.d" "$payload/lib/apk/packages"
{
	printf '#!/bin/sh\ncase "$1" in\n stop) echo stop >>/removal-events; exit 1;;\n enable|disable|start) echo "$1" >>/removal-events; exit 0;;\nesac\n'
	cat "$root/etc/init.d/AdGuardHome"
} >"$payload/etc/init.d/AdGuardHome"
chmod 0755 "$payload/etc/init.d/AdGuardHome"
printf '/etc/init.d/AdGuardHome\n' >"$payload/lib/apk/packages/removal-failure-test.list"
"$apk" mkpkg --info name:removal-failure-test --info version:1-r0 --info arch:noarch \
	--files "$payload" --script "pre-deinstall:$temporary/prerm" \
	--script "post-deinstall:$temporary/postrm" --output "$temporary/removal.apk"
# Replace the earlier unowned service fixture so this APK owns the pathname.
rm "$root/etc/init.d/AdGuardHome"
apk_transaction add "$temporary/removal.apk"
mkdir -p "$root/tmp/luci-app-adguardhome-memory" "$root/root/.luci-app-adguardhome"
chmod 0700 "$root/var/run/luci-app-adguardhome" "$root/root/.luci-app-adguardhome"
printf 'ram-data\n' >"$root/tmp/luci-app-adguardhome-memory/state"
printf 'dns-ownership\n' >"$root/root/.luci-app-adguardhome/managed-adguardhome.config"
printf 'applied-state\n' >"$root/var/run/luci-app-adguardhome/applied-runtime"
printf 'core-fingerprint\n' >"$root/var/run/luci-app-adguardhome/apk-core-before"
chmod 0600 "$root/root/.luci-app-adguardhome/managed-adguardhome.config" \
	"$root/var/run/luci-app-adguardhome/applied-runtime" "$root/var/run/luci-app-adguardhome/apk-core-before"
# A previous successful stop followed by failed post-deinstall must not
# authorize cleanup after this new stop fails.
printf '1\n' >"$root/var/run/luci-app-adguardhome/remove-ok"
chmod 0600 "$root/var/run/luci-app-adguardhome/remove-ok"
apk_transaction del removal-failure-test
grep -Fq 'exited with error 1' "$temporary/apk.log" || die 'fixture did not fail its package script'
[[ ! -e $root/etc/init.d/AdGuardHome ]] || die 'native APK no longer removes after pre-deinstall failure'
[[ $(<"$root/removal-events") == $'disable\nstop\nstop' ]] || die 'failed removal restarted the deleted coordinator'
[[ $(<"$root/tmp/luci-app-adguardhome-memory/state") == ram-data ]] || die 'failed removal lost RAM state'
[[ $(<"$root/root/.luci-app-adguardhome/managed-adguardhome.config") == dns-ownership ]] || die 'failed removal lost recovery snapshot'
[[ $(<"$root/var/run/luci-app-adguardhome/applied-runtime") == applied-state ]] || die 'failed removal lost runtime state'
[[ -s $root/var/run/luci-app-adguardhome/apk-core-before ]] || die 'failed removal lost the core package snapshot'
[[ ! -e $root/var/run/luci-app-adguardhome/remove-ok ]] || die 'failed removal retained an old success marker'
printf 'ok - native failed removal deletes package without restarting it or discarding recovery state\n'
printf 'APK_HOOK_INTEGRATION_OK (%s; isolated dummy services)\n' "$version"

#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
package_dir="$script_dir/.."
init_file="$package_dir/root/etc/init.d/AdGuardHome"
test_tmp="$(mktemp -d /tmp/luci-agh-apk-commit.XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM

# Run the real functions, including snapshot ownership checks, on private
# fixtures. No package manager, router service or system configuration is used.
[ "$(id -u):$(id -g)" = 0:0 ] || {
	printf 'apk_commit.test.sh requires root for private-state checks\n' >&2
	exit 1
}
awk -v helper_dir="$package_dir/scripts" -f "$package_dir/scripts/expand-helpers.awk" \
	"$init_file" >"$test_tmp/init.sh"
. "$script_dir/lib/function-body.sh"
for name in entry_metadata root_private_directory root_private_file bounded_private_file \
	yaml_job_runtime_is_private yaml_job_lock_file_is_private prepare_yaml_job_runtime \
	managed_enabled load_managed_sections is_valid_port core_package_fingerprint installation_complete apk_preserve_manual_stop apk_reconcile_locked apk_commit coordinator_present network_ready; do
	eval "$(function_body "$test_tmp/init.sh" "$name")"
done

CORE_BINARY="$test_tmp/core"
OFFICIAL_SERVICE="$test_tmp/official"
YAML_JOB_RUNTIME_DIR="$test_tmp/runtime"
OFFICIAL_RC_DIR="$test_tmp"
ln -s "$OFFICIAL_SERVICE" "$OFFICIAL_RC_DIR/S99adguardhome"
NORMALIZER_RUNTIME_DIR="$test_tmp/normalizer"
MEMORY_STATE_FILE="$test_tmp/state"
PLUGIN_CONFIG=adguardhome OFFICIAL_CONFIG=adguardhome OFFICIAL_SECTION=config
initscript=/etc/init.d/AdGuardHome
snapshot="$NORMALIZER_RUNTIME_DIR/apk-core-before"
events="$test_tmp/events"
logs="$test_tmp/logs"
export APK_TEST_EVENTS="$events" APK_TEST_FAILURE=""
printf 'core version 1\n' >"$CORE_BINARY"
printf '%s\n' '#!/bin/sh' 'printf "official:%s\n" "$1" >>"$APK_TEST_EVENTS"' \
	'[ "$APK_TEST_FAILURE" != "$1" ]' >"$OFFICIAL_SERVICE"
chmod 0755 "$OFFICIAL_SERVICE"

record() { printf '%s\n' "$*" >>"$events"; }
log_error() { printf '%s\n' "$*" >>"$logs"; }
uci_guard_no_delta() { [ "$*" = adguardhome ] && [ "$APK_TEST_FAILURE" != guard ]; }
config_load() {
	[ "$*" = adguardhome ] && [ "$APK_TEST_FAILURE" != config ] || return 1
	CONFIG_config_enabled="$TEST_ENABLED"
	if [ -n "${sync+x}" ]; then CONFIG_luci_passwall_sync="$sync"; fi
}
validate_loaded_merged_sections() { [ "$APK_TEST_FAILURE" != sections ]; }
official_running() { [ "$TEST_RUNNING" = 1 ]; }
monitors_running() { [ "${TEST_MONITORS:-1}" = 1 ]; }
ubus() {
	if [ "$*" = '-t 5 call service delete {"name":"AdGuardHome"}' ]; then
		record delete-coordinator
		TEST_COORDINATOR=""
		return 0
	fi
	[ "$*" = '-t 2 -S call service list {"name":"AdGuardHome"}' ]
	if [ -n "$TEST_COORDINATOR" ]; then printf '{"AdGuardHome":%s}\n' "$TEST_COORDINATOR"; else echo '{}'; fi
}
jsonfilter() { [ "$*" = '-e @.AdGuardHome' ]; sed -n 's/^{"AdGuardHome":\(.*\)}$/\1/p'; }
TEST_COORDINATOR='{}'
# An unrelated APK transaction must not load YAML, inspect RAM or touch DNS.
load_settings() { record unexpected-full-settings-load; return 1; }
orchestrate_core_locked() { record orchestrate; [ "$APK_TEST_FAILURE" != orchestrate ]; }
stop_wrapper_locked() { record "stop-wrapper:$*"; [ "$APK_TEST_FAILURE" != stop ]; }
sync_monitor_instance() { record monitor; [ "$APK_TEST_FAILURE" != monitor ]; }
run_locked() {
	record "locked:$*"
	[ "$APK_TEST_FAILURE" != lock ] || return 1
	"$@"
}
reset_events() { : >"$events"; : >"$logs"; APK_TEST_FAILURE=""; }
replace_file() {
	# Rename a same-content, same-mtime file to model APK's reinstall behavior.
	cp -p "$1" "$1.new"
	mv -f "$1.new" "$1"
}
assert_events() {
	[ "$(cat "$events")" = "$1" ] || {
		printf 'unexpected APK/lifecycle events:\n' >&2
		cat "$events" >&2
		exit 1
	}
}

# Exercise the hook's parsing of direct NUL-delimited APK arguments.
(
	hook="$package_dir/root/lib/apk/commit_hooks.d/90-luci-app-adguardhome"
	eval "$(function_body "$hook" apk_operation | sed 's|/proc/\$PPID/cmdline|$test_tmp/argv|g')"
	check_operation() {
		local expected="$1"
		shift
		printf '%s\0' "$@" >"$test_tmp/argv"
		apk_operation || :
		[ "${APK_OPERATION:-none}" = "$expected" ] || {
			printf 'unexpected transaction %s for %s\n' "$APK_OPERATION" "$*" >&2
			exit 1
		}
	}
	check_operation remove /sbin/apk del luci-app-adguardhome
	check_operation remove apk --repositories-file /test/list --sync=no del other luci-app-adguardhome@local
	check_operation none apk del luci-i18n-adguardhome-zh-cn
	check_operation none apk del --simulate luci-app-adguardhome
	check_operation plugin apk fix luci-app-adguardhome
	check_operation plugin apk add del luci-app-adguardhome
	check_operation plugin apk --repository del add luci-app-adguardhome
	check_operation core apk fix --reinstall adguardhome
	check_operation core apk fix --reinstall --depends luci-app-adguardhome
	check_operation core apk fix -rd luci-i18n-adguardhome-zh-cn
	check_operation none apk fix --reinstall --depends another-package
	check_operation core apk upgrade
	check_operation core apk.static --arch x86_64 -X /test/packages.adb upgrade --available
	check_operation core .apk.bin fix
	check_operation core apk add --upgrade other 'adguardhome@custom=1.2' luci-app-adguardhome
	check_operation core apk upgrade 'adguardhome>=0.107.76-r1'
	check_operation core apk add /tmp/adguardhome-1.0.1-r2.apk
	check_operation core apk add ./adguardhome.apk
	check_operation plugin apk add /tmp/luci-app-adguardhome-3.8.0.apk
	check_operation plugin apk upgrade luci-app-adguardhome luci-i18n-adguardhome-zh-cn
	check_operation plugin apk add 'luci-app-adguardhome@custom=3.8.2'
	check_operation core apk add luci-app-adguardhome adguardhome
	check_operation none apk upgrade --repository adguardhome other
	check_operation none apk add --virtual adguardhome unrelated
	check_operation none apk upgrade adguardhome-helper
	check_operation none apk fix --reinstall adguardhome -s
	check_operation none helper apk upgrade adguardhome
	reset_events
	run_bounded() {
		[ "$*" = "180 5 /etc/init.d/AdGuardHome stop" ] || exit 1
		record removal
		return 1
	}
	TEST_RUNNING=1
	if apk_commit pre-commit remove 123 2>"$test_tmp/removal-error"; then exit 1; fi
	assert_events removal
	grep -q 'Removal blocked' "$test_tmp/removal-error"
	# When the solver retains the package, the same transaction may resume
	# only its own pre-stopped service. A stale marker must be ignored.
	run_bounded() { TEST_RUNNING=0; }
	TEST_ENABLED=1
	for case_name in retained stopped different; do
		reset_events
		TEST_RUNNING=1 TEST_COORDINATOR='{}' transaction=123
		[ "$case_name" != stopped ] || { TEST_RUNNING=0; TEST_COORDINATOR=""; }
		[ "$case_name" != different ] || transaction=456
		apk_commit pre-commit remove 123
		TEST_COORDINATOR=""
		apk_commit post-commit remove "$transaction"
		if [ "$case_name" = retained ]; then
			assert_events "$(printf 'locked:apk_reconcile_locked 1\nofficial:disable\norchestrate')"
		else
			assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
		fi
	done
)

# A lowercase package install must not run over an active RAM writer.
# If a download fails or an all-package transaction retains this core,
# the post hook still owes the service that this transaction pre-stopped.
(
	TEST_ENABLED=1 TEST_RUNNING=1 TEST_COORDINATOR='{}'
	run_bounded() {
		[ "$*" = "180 5 /etc/init.d/AdGuardHome stop" ] || exit 1
		record prestop
		[ "$APK_TEST_FAILURE" != prestop ] || return 1
		TEST_RUNNING=0 TEST_COORDINATOR=""
		[ "$APK_TEST_FAILURE" = stale ] || rm -f "$MEMORY_STATE_FILE"
	}
	(
		reset_events
		: >"$MEMORY_STATE_FILE.retired"
		if apk_commit pre-commit core 99; then exit 1; fi
		assert_events prestop
		[ -f "$MEMORY_STATE_FILE.retired" ]
		rm "$MEMORY_STATE_FILE.retired"
	)
	for failure in prestop stale; do
		reset_events
		: >"$MEMORY_STATE_FILE"
		APK_TEST_FAILURE=$failure
		if apk_commit pre-commit core 100 2>"$test_tmp/blocked"; then exit 1; fi
		assert_events prestop
		[ -f "$MEMORY_STATE_FILE" ]
	done
	install_check() {
		record recheck
		[ "$result" = resumed ]
	}
	for result in replaced retained interrupted resumed unhealthy replaced-running; do
		reset_events
		TEST_RUNNING=1 TEST_COORDINATOR='{}'
		: >"$MEMORY_STATE_FILE"
		apk_commit pre-commit core 101
		grep -qx 'restore:101' "$snapshot"
		transaction=101
		case "$result" in
			replaced) replace_file "$CORE_BINARY"; TEST_RUNNING=1 ;;
			interrupted) transaction=102 ;;
			resumed|unhealthy|replaced-running)
				[ "$result" != replaced-running ] || replace_file "$CORE_BINARY"
				TEST_RUNNING=1 TEST_COORDINATOR='{}'
				: >"$MEMORY_STATE_FILE"
				;;
		esac
		apk_commit post-commit core "$transaction"
		case "$result" in
			interrupted) assert_events "$(printf 'prestop\nlocked:apk_reconcile_locked 0\nofficial:disable')" ;;
			resumed) assert_events "$(printf 'prestop\nrecheck\nlocked:apk_reconcile_locked 0\nofficial:disable')" ;;
			unhealthy) assert_events "$(printf 'prestop\nrecheck\nlocked:apk_reconcile_locked 1\nofficial:disable\norchestrate')" ;;
			*) assert_events "$(printf 'prestop\nlocked:apk_reconcile_locked 1\nofficial:disable\norchestrate')" ;;
		esac
		rm -f "$MEMORY_STATE_FILE"
	done
	reset_events
	TEST_RUNNING=0 TEST_COORDINATOR=""
	apk_commit pre-commit core 103
	grep -qx 'stopped:103' "$snapshot"
	replace_file "$OFFICIAL_SERVICE"
	TEST_RUNNING=1
	apk_commit post-commit core 103
	assert_events "$(printf 'locked:apk_reconcile_locked stopped\nofficial:disable\nstop-wrapper:0')"
	# A bare APK upgrade can replace just the plugin. Its default_postinst
	# starts the coordinator, but both official package files stay unchanged.
	initscript="$test_tmp/plugin"
	: >"$initscript"
	for result in plugin unrelated; do
		reset_events
		TEST_RUNNING=0 TEST_COORDINATOR=""
		apk_commit pre-commit core 105
		grep -qx 'stopped:105' "$snapshot"
		[ "$result" != plugin ] || replace_file "$initscript"
		TEST_RUNNING=1 TEST_COORDINATOR='{}'
		apk_commit post-commit core 105
		if [ "$result" = plugin ]; then
			assert_events "$(printf 'locked:apk_reconcile_locked stopped\nofficial:disable\nstop-wrapper:0\ndelete-coordinator')"
		else
			# No package was replaced. Preserve a concurrent explicit start.
			assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
		fi
	done
	reset_events
	TEST_RUNNING=1 TEST_COORDINATOR='{}'
	apk_commit pre-commit core 104
	apk_commit post-commit core 104
	assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
)

# Upgrade, same-version reinstall and init-script-only replacement all count
# as core-package changes, regardless of the configured enabled state.
for change in upgrade reinstall script-only; do
	for TEST_ENABLED in 0 1; do
		TEST_RUNNING="$TEST_ENABLED"
		reset_events
		apk_commit pre-commit
		assert_events ''
		root_private_file "$snapshot"
		case "$change" in
			upgrade) printf 'next version\n' >>"$CORE_BINARY" ;;
			reinstall) replace_file "$CORE_BINARY" ;;
			script-only) replace_file "$OFFICIAL_SERVICE" ;;
		esac
		apk_commit post-commit
		[ ! -e "$snapshot" ]
		if [ "$TEST_ENABLED" = 1 ]; then
			assert_events "$(printf 'locked:apk_reconcile_locked 1\nofficial:disable\norchestrate')"
		else
			assert_events "$(printf 'locked:apk_reconcile_locked 1\nofficial:disable\nstop-wrapper:0\nmonitor')"
		fi
		grep -qx "Reconciled AdGuard Home service (enabled $TEST_ENABLED)" "$logs"
	done
done

# Matching enabled/running state repairs independent autostart without loading
# settings or restarting the core. Mismatched state is repaired on first install.
for TEST_ENABLED in 0 1; do
	TEST_RUNNING="$TEST_ENABLED"
	reset_events
	apk_commit pre-commit
	apk_commit post-commit
	assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
	[ ! -s "$logs" ]
	TEST_RUNNING=$((1 - TEST_ENABLED))
	reset_events
	apk_commit post-commit
	if [ "$TEST_ENABLED" = 1 ]; then
		assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable\norchestrate')"
	else
		assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable\nstop-wrapper:0\nmonitor')"
	fi
done

TEST_ENABLED=1 TEST_RUNNING=1 TEST_MONITORS=0
reset_events
network_ready
assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable\nmonitor')"
TEST_MONITORS=1

# A new pre-commit replaces interrupted state, without taking the service lock.
TEST_ENABLED=1 TEST_RUNNING=1
reset_events
apk_commit pre-commit
replace_file "$CORE_BINARY"
apk_commit pre-commit
[ "$(cat "$snapshot")" = "$(core_package_fingerprint)" ]
assert_events ''
apk_commit post-commit
assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"

# Autostart repair is still mandatory for unchanged packages and a healthy
# core. A failed disable must not be hidden by the no-restart fast path.
for TEST_ENABLED in 0 1; do
	TEST_RUNNING="$TEST_ENABLED"
	reset_events
	apk_commit pre-commit
	APK_TEST_FAILURE=disable
	if apk_commit post-commit; then exit 1; fi
	assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
	root_private_file "$snapshot"
	grep -qx 'Unable to reconcile AdGuard Home after the APK transaction' "$logs"
	! grep -q '^Reconciled ' "$logs" || exit 1
done

# Each failed reconciliation stays visibly failed and preserves the snapshot
# for diagnosis/retry; neither a success log nor snapshot removal may mask it.
for failure in guard config sections disable orchestrate stop monitor lock; do
	reset_events
	TEST_ENABLED=1 TEST_RUNNING=1
	case "$failure" in stop|monitor) TEST_ENABLED=0 TEST_RUNNING=0 ;; esac
	apk_commit pre-commit
	replace_file "$CORE_BINARY"
	APK_TEST_FAILURE="$failure"
	if apk_commit post-commit; then
		printf 'APK reconciliation ignored %s failure\n' "$failure" >&2
		exit 1
	fi
	root_private_file "$snapshot"
	grep -qx 'Unable to reconcile AdGuard Home after the APK transaction' "$logs"
	! grep -q '^Reconciled ' "$logs" || exit 1
done

# A stale unsafe snapshot must never be followed or overwritten.
reset_events
rm -f "$snapshot"
printf 'keep me\n' >"$test_tmp/unrelated"
ln -s "$test_tmp/unrelated" "$snapshot"
if apk_commit pre-commit; then exit 1; fi
[ "$(cat "$test_tmp/unrelated")" = 'keep me' ]
assert_events ''
rm -f "$snapshot"
if apk_commit invalid-phase; then exit 1; fi

# A missing package file must not block apk fix: record its absence, then
# recognize the repaired file as a change at post-commit.
for missing_path in "$CORE_BINARY" "$OFFICIAL_SERVICE"; do
	reset_events
	TEST_ENABLED=1 TEST_RUNNING=0
	mv "$missing_path" "$missing_path.missing"
	apk_commit pre-commit
	grep -Fxq "missing $missing_path" "$snapshot"
	assert_events ''
	mv "$missing_path.missing" "$missing_path"
	apk_commit post-commit
	assert_events "$(printf 'locked:apk_reconcile_locked 1\nofficial:disable\norchestrate')"
	[ ! -e "$snapshot" ]
done

# An actual metadata read error is different from absence and must not be
# turned into a successful transaction or replace a known-good snapshot.
reset_events
apk_commit pre-commit
previous_snapshot="$(cat "$snapshot")"
(
	ls() {
		[ "$*" != "-lni $CORE_BINARY" ] || return 1
		command ls "$@"
	}
	for phase in pre-commit post-commit; do
		if apk_commit "$phase"; then exit 1; fi
		[ "$(cat "$snapshot")" = "$previous_snapshot" ]
		assert_events ''
		[ ! -s "$logs" ]
	done
)
rm -f "$snapshot"

# Do not turn a pre-existing installation error into an unrelated APK
# failure. New gates and replacements must still reach the failing check.
(
	initscript="$test_tmp/coordinator"
	mkdir -m 0700 "$YAML_JOB_RUNTIME_DIR"
	: >"$initscript"
	reset_events
	apk_commit pre-commit
	: >"$YAML_JOB_RUNTIME_DIR/install-incomplete"
	if apk_commit post-commit; then exit 1; fi
	reset_events
	apk_commit pre-commit
	apk_commit post-commit
	assert_events ''
	grep -q 'Existing AdGuard Home installation is incomplete' "$logs"
	for path in "$initscript" "$CORE_BINARY"; do
		apk_commit pre-commit
		replace_file "$path"
		if apk_commit post-commit; then exit 1; fi
	done
	rm -f "$YAML_JOB_RUNTIME_DIR/install-incomplete" "$snapshot"
)

# The old pre-upgrade hook must leave no detached notification carrying
# stale policy. Only post-commit can claim the private, single-use intent.
(
	TEST_ENABLED=1 TEST_RUNNING=1 TEST_COORDINATOR='{}'
	PLUGIN_SECTION=luci MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
	config_get() {
		case "$1" in mode) mode=none ;; retired) retired="$new_port" ;; *) exit 1 ;; esac
	}
	new_port="" sync=1
	receipt="$YAML_JOB_RUNTIME_DIR/passwall-retired"
	PW_DNS_OLD=""
	(umask 077; printf '53335\n' >"$receipt")
	action=network_ready
	apk_reconcile_locked 0
	[ -z "$PW_DNS_OLD" ] && [ -s "$receipt" ] || exit 1
	action=apk_commit
	apk_reconcile_locked 0
	[ "$PW_DNS_OLD" = 53335 ] && [ ! -e "$receipt" ] || exit 1
	PW_DNS_OLD=""
	apk_reconcile_locked 0
	[ -z "$PW_DNS_OLD" ]
	(umask 077; printf '65536\n' >"$receipt")
	apk_reconcile_locked 0
	[ -z "$PW_DNS_OLD" ] && [ ! -e "$receipt" ] || exit 1
	(umask 077; printf '53335\n' >"$receipt")
	new_port=53335
	apk_reconcile_locked 0
	[ -z "$PW_DNS_OLD" ] && [ ! -e "$receipt" ] || exit 1
	(umask 077; printf '53335\n' >"$receipt")
	new_port=53336 sync=0
	apk_reconcile_locked 0
	[ "$PW_DNS_OLD:$passwall_sync" = 53335:0 ] && [ ! -e "$receipt" ] || exit 1
	for sync in "" unknown enabled; do
		PW_DNS_OLD=""
		(umask 077; printf '53335\n' >"$receipt")
		apk_reconcile_locked 0
		case "$sync" in enabled) [ "$passwall_sync" = 1 ] ;; *) [ "$passwall_sync" = 0 ] ;; esac
	done
	PW_DNS_OLD=""
	ln -s "$CORE_BINARY" "$receipt"
	apk_reconcile_locked 0
	[ -z "$PW_DNS_OLD" ] && [ -L "$receipt" ] || exit 1
	rm "$receipt"
)

# The common, clean interface event needs no disable subprocess. A dangling
# shutdown link still needs cleanup, even if its target was removed.
(
	TEST_ENABLED=1 TEST_RUNNING=1 TEST_COORDINATOR='{}'
	OFFICIAL_RC_DIR="$test_tmp/rc.d"
	mkdir "$OFFICIAL_RC_DIR"
	reset_events
	network_ready
	assert_events 'locked:apk_reconcile_locked 0'
	ln -s missing "$OFFICIAL_RC_DIR/K01adguardhome"
	reset_events
	network_ready
	assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
)

# The interface callback retries only while the coordinator still has
# a procd object; a queued event after a manual stop cannot resurrect it.
# Native rule matching is covered by scripts/tests/interface-trigger.integration.sh.
TEST_ENABLED=1 TEST_RUNNING=0 TEST_COORDINATOR='{}'
(
	ubus() { return 1; }
	if network_ready || apk_reconcile_locked 0; then exit 1; fi
	TEST_RUNNING=1 TEST_MONITORS=0
	if apk_reconcile_locked 0; then exit 1; fi
)
(
	official_running() { return 2; }
	reset_events
	if apk_reconcile_locked 0 || apk_commit pre-commit remove 777; then exit 1; fi
	assert_events official:disable
)
reset_events
network_ready
assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable\norchestrate')"
for TEST_ENABLED in 0 1; do
	TEST_RUNNING="$TEST_ENABLED"
	reset_events
	network_ready
	assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
done
TEST_COORDINATOR=''
reset_events
network_ready
assert_events ''
# An unrelated APK commit repairs independent autostart, while preserving a
# manual stop even when UCI still has enabled=1.
TEST_ENABLED=1 TEST_RUNNING=0
apk_commit pre-commit
apk_commit post-commit
assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable')"
[ ! -s "$logs" ]

# Boot prepares before netifd, then the native interface event starts the core.
# Manual start orchestrates directly. Disk shutdown stops/waits like RAM mode.
(
	for name in start_service service_started stop_wrapper_locked boot; do
		eval "$(function_body "$init_file" "$name")"
	done
	grep -qx START=18 "$init_file"
	prepare_wrapper_locked() { record prepare; [ "$TEST_ENABLED" = 1 ] || return 2; }
	declare_monitor_instance() { record declare-monitor; }
	fail_safe_locked() { record fail-safe; }
	start() { start_service && service_started; }
	(
		# Only the default post-upgrade start from this APK process should
		# exit before rc.common can declare a coordinator or DNS instance.
		eval "$(function_body "$init_file" apk_preserve_manual_stop |
			sed 's|/proc/$PPID/status|$test_tmp/parent-status|')"
		NORMALIZER_RUNTIME_DIR="$test_tmp/test-normalizer"
		YAML_JOB_RUNTIME_DIR="$test_tmp/test-yaml"
		mkdir -m 0700 "$NORMALIZER_RUNTIME_DIR" "$YAML_JOB_RUNTIME_DIR"
		snapshot="$NORMALIZER_RUNTIME_DIR/apk-core-before"
		printf 'Name:\tsh\nPPid:\t145\n' >"$test_tmp/parent-status"
		printf 'stopped:145\n' >"$snapshot"
		chmod 0600 "$snapshot"
		action=start APK_SCRIPT=post-upgrade PKG_UPGRADE=1 pkgname=luci-app-adguardhome
		TEST_ENABLED=1 WRAPPER_BOOT=0
		if apk_preserve_manual_stop; then exit 1; fi
		: >"$YAML_JOB_RUNTIME_DIR/removing"
		apk_preserve_manual_stop
		reset_events
		(start; exit 2)
		assert_events "$(printf 'official:disable\nlocked:prepare_wrapper_locked\nprepare')"
		action=install_check apk_preserve_manual_stop
		for op in boot restart reload network_ready; do
			if action="$op" apk_preserve_manual_stop; then exit 1; fi
		done
		if pkgname=adguardhome apk_preserve_manual_stop; then exit 1; fi
		if APK_SCRIPT=post-install apk_preserve_manual_stop; then exit 1; fi
		for marker in stopped:146 restore:145 stopped:0; do
			printf '%s\n' "$marker" >"$snapshot"
			if apk_preserve_manual_stop; then exit 1; fi
		done
	)
	for action in start boot; do
		for TEST_ENABLED in 0 1; do
			reset_events
			WRAPPER_BOOT=0
			"$action"
			if [ "$TEST_ENABLED" = 1 ]; then
				if [ "$action" = boot ]; then
					assert_events "$(printf 'official:disable\nlocked:prepare_wrapper_locked\nprepare\ndeclare-monitor')"
					TEST_COORDINATOR='{}' TEST_RUNNING=0
					reset_events
					network_ready
					assert_events "$(printf 'locked:apk_reconcile_locked 0\nofficial:disable\norchestrate')"
				else
					assert_events "$(printf 'official:disable\nlocked:prepare_wrapper_locked\nprepare\ndeclare-monitor\nlocked:orchestrate_core_locked\norchestrate')"
				fi
			else
				assert_events "$(printf 'official:disable\nlocked:prepare_wrapper_locked\nprepare')"
			fi
		done
	done
	reset_events
	TEST_ENABLED=1 WRAPPER_BOOT=0 APK_TEST_FAILURE=disable
	# An ordinary return still lets rc.common submit an empty instance map.
	if (start_service || :); then exit 1; fi
	assert_events 'official:disable'
	! grep -qx orchestrate "$events" || exit 1
	! grep -qx 'AdGuard Home coordinator started' "$logs" || exit 1

	load_settings() { MEMORY_ACTIVE="$TEST_RAM"; }
	querylog_release_slot() { :; }
	clear_recorded_integration_locked() { record cleanup; }
	wait_for_core_stopped() { record wait-stopped; TEST_RUNNING=0; [ "$APK_TEST_FAILURE" != wait ]; }
	memory_deactivate_locked() { record deactivate; }
	memory_verify_running_mount() { :; }
	memory_paths_verified() { :; }
	for shutdown_mode in 0 1; do
		for TEST_RAM in 0 1; do
			for TEST_RUNNING in 0 1; do
				reset_events
				stop_wrapper_locked "$shutdown_mode"
				[ "$(grep -cx official:stop "$events")" = 1 ]
				grep -qx wait-stopped "$events"
				[ "$TEST_RUNNING" = 0 ]
				[ "$TEST_RAM" = 0 ] || grep -qx deactivate "$events"
			done
		done
	done
	for failure in stop wait; do
		reset_events
		TEST_RUNNING=1 TEST_RAM=1 APK_TEST_FAILURE="$failure"
		if stop_wrapper_locked 1; then exit 1; fi
		! grep -qx deactivate "$events" || exit 1
	done
)

printf 'ok - APK fingerprints, private snapshots, reconciliation failures, network retries and unified start/stop\n'

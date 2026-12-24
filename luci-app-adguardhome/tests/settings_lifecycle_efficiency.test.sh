#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="$script_dir/../root/etc/init.d/AdGuardHome"
. "$script_dir/lib/function-body.sh"
# The fake binary has no trusted version. Never invoke a host manager
# or accept a version-specific serialization exception in this fixture.
eval "$(init_source "$init_file" | sed 's|/bin/sh /usr/share/luci-app-adguardhome/core-manager.sh version|echo unknown|g')"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
NORMALIZER_RUNTIME_DIR="$test_tmp/runtime"
work_dir="$test_tmp/work"
config_file="$work_dir/AdGuardHome.yaml"
CORE_BINARY="$test_tmp/core"
OFFICIAL_SERVICE="$test_tmp/service"
mkdir -m 0700 "$work_dir" "$NORMALIZER_RUNTIME_DIR"
mkdir "$work_dir/data"
printf 'core\n' >"$CORE_BINARY"
printf '#!/bin/sh\nexit 0\n' >"$OFFICIAL_SERVICE"
chmod 0700 "$OFFICIAL_SERVICE"
printf 'cert\n' >"$work_dir/certificate"
printf 'key\n' >"$work_dir/key"
printf 'tls:\n  enabled: true\n  certificate_path: %s/certificate\n  private_key_path: %s/key\n' \
	"$work_dir" "$work_dir" >"$config_file"
OFFICIAL_INPUT='config adguardhome config; gc=100'
uci() { [ "$*" = '-q show aghmanager.config' ]; printf '%s\n' "$OFFICIAL_INPUT"; }
official_pid() { printf '%s\n' "$$"; }
snapshot_config_file() {
	cp "$1" "$2"
	SNAPSHOT_CONFIG_HASH="$(yaml_file_hash "$2")"
}
tls_file_hash() { yaml_file_hash "$1"; }

# The real baseline covers YAML, all official options, both TLS files and the
# installed core/service package identity. A valid process PID alone is not enough.
baseline="$(core_runtime_fingerprint)"
remember_core_runtime "$baseline"
core_runtime_matches
for change in yaml official certificate key package data workdir; do
	case "$change" in
		yaml) printf '# external edit\n' >>"$config_file" ;;
		official) OFFICIAL_INPUT='config adguardhome config; gc=200' ;;
		certificate) printf 'renewed cert\n' >"$work_dir/certificate" ;;
		key) printf 'renewed key\n' >"$work_dir/key" ;;
		package) printf 'replacement core\n' >"$CORE_BINARY" ;;
		data) mv "$work_dir/data" "$work_dir/old-data"; mkdir "$work_dir/data" ;;
		workdir) mv "$work_dir" "$test_tmp/old-work"; cp -a "$test_tmp/old-work" "$work_dir" ;;
	esac
	if core_runtime_matches; then
		printf 'runtime baseline concealed %s drift\n' "$change" >&2
		exit 1
	fi
	baseline="$(core_runtime_fingerprint)"
	remember_core_runtime "$baseline"
	core_runtime_matches
done
if remember_core_runtime stale; then exit 1; fi
chmod 0644 "$NORMALIZER_RUNTIME_DIR/applied-runtime"
if core_runtime_matches; then exit 1; fi
chmod 0600 "$NORMALIZER_RUNTIME_DIR/applied-runtime"
saved_identity="$(core_runtime_identity)"
core_runtime_identity() { printf '%s-replaced\n' "$saved_identity"; }
if core_runtime_matches; then exit 1; fi

# Exercise actual settings dispatch. Only the process/IO boundaries are faked;
# changes in startup inputs, readiness or baseline availability take the full path.
events="$test_tmp/events"
record() { printf '%s\n' "$*" >>"$events"; }
counts="$test_tmp/counts"
states="$test_tmp/states"
count() { printf '%s\n' "$1" >>"$counts"; }
call_count() { awk -v name="$1" '$0 == name { count++ } END { print count+0 }' "$counts"; }
assert_count() { [ "$(call_count "$2")" = "$1" ] || {
	printf '%s: expected %s %s calls, got %s\n' "$change" "$1" "$2" "$(call_count "$2")" >&2
	exit 1
}; }
reset_settings_fixture() {
	rm -f "$NORMALIZER_RUNTIME_DIR/querylog-paused"
	querylog_process_identity "$$"
	printf '%s|verified\n' "$QUERYLOG_PROCESS" >"$NORMALIZER_RUNTIME_DIR/querylog-runtime"
	STORED_ENABLED=1 STORED_WORK=/persistent STORED_VERBOSE=0 STORED_RAM=1
	STORED_MODE=dnsmasq-upstream STORED_INTERVAL=60 STORED_SYNC=1 PW_DNS_NEW=""
	RAW_ENABLED=1 RAW_CONFIG=/persistent/AdGuardHome.yaml RAW_MEMORY=1 RAW_INTERVAL=60
	BASELINE_OK=1 SOCKET_OK=1 INTEGRATION_OK=1 DNS_APPLY_OK=1 RAM_ACTIVE=1 MOUNT_OK=1 RAM_VISIBLE=1
	DRIFT_AFTER_COMMIT=0 DRIFT_AFTER_REFRESH=0 DRIFT_AT_MATCH=0 PENDING_AT_CHECK=0
	: >"$events"
	: >"$counts"
	: >"$states"
}
uci() {
	case "$1:$2" in
		-q:export) return 0 ;;
		-q:changes)
			count delta
			if [ "$PENDING_AT_CHECK" -gt 0 ] &&
			   [ "$(call_count delta)" -ge "$PENDING_AT_CHECK" ]; then
				printf "aghmanager.config.enabled='1'\n"
			fi
			return 0 ;;
		-q:get) count raw-get ;;
		*) return 1 ;;
	esac
	case "$3" in
		aghmanager.config.enabled) printf '%s\n' "$RAW_ENABLED" ;;
		aghmanager.config.config_file) printf '%s\n' "$RAW_CONFIG" ;;
		aghmanager.config.work_dir) printf '%s\n' "$STORED_WORK" ;;
		aghmanager.config.verbose) printf '%s\n' "$STORED_VERBOSE" ;;
		aghmanager.luci.redirect) printf '%s\n' "$STORED_MODE" ;;
		aghmanager.luci.run_from_memory) printf '%s\n' "$RAW_MEMORY" ;;
		aghmanager.luci.memory_writeback_interval) printf '%s\n' "$RAW_INTERVAL" ;;
		*) return 1 ;;
	esac
}
config_load() { CONFIG_luci_passwall_sync="$STORED_SYNC"; [ "$1" = aghmanager ] && count config-load; }
validate_loaded_merged_sections() { return 0; }
config_get() {
	[ "$1" = current ] || return 1
	current="$(uci -q get "aghmanager.$2.$3")"
}
load_settings() {
	count "load:${1:-full}"
	uci_guard_no_delta "$OFFICIAL_CONFIG" || return $?
	service_enabled="$STORED_ENABLED" persistent_work_dir="$STORED_WORK"
	work_dir="$STORED_WORK" verbose="$STORED_VERBOSE" memory_requested="$STORED_RAM"
	redirect_mode="$STORED_MODE" memory_writeback_interval="$STORED_INTERVAL" passwall_sync="$STORED_SYNC"
	MEMORY_ACTIVE="$RAM_ACTIVE" MEMORY_BACKING_WORK_DIR=/persistent
}
uci_config_revision() { echo fixture; }
uci_revision_matches() { [ "$2" = fixture ]; }
settings_commit_persistent() {
	count write-guard
	uci_guard_no_delta "$OFFICIAL_CONFIG" || return $?
	count commit
	STORED_ENABLED="$1" STORED_WORK="$2" STORED_VERBOSE="$3"
	STORED_MODE="$4" STORED_RAM="$5" STORED_INTERVAL="$6" STORED_SYNC="${7:-1}"
	RAW_ENABLED="$1" RAW_CONFIG="$2/AdGuardHome.yaml" RAW_MEMORY="$5" RAW_INTERVAL="$6"
	[ "$DRIFT_AFTER_COMMIT" = 0 ] || BASELINE_OK=0
}
memory_run_with_official_path_guard() { echo unexpected-legacy-write-guard >&2; exit 6; }
refresh_managed_config_snapshot() {
	count snapshot
	[ "$DRIFT_AFTER_REFRESH" = 0 ] || BASELINE_OK=0
}
core_runtime_matches() {
	count fingerprint
	[ "$BASELINE_OK" = 1 ] && [ "$(call_count fingerprint)" != "$DRIFT_AT_MATCH" ]
}
validate_work_dir_mount_dependency() { [ "$MOUNT_OK" = 1 ]; }
load_runtime_dns_port() { dns_port=53335; }
official_socket_snapshot() { count owned-snapshot; }
official_memory_data_mount_visible() { [ "$MEMORY_ACTIVE" != 1 ] || [ "$RAM_VISIBLE" = 1 ]; }
official_owns_socket() { [ "$SOCKET_OK" = 1 ]; }
integration_matches_desired() {
	[ "$redirect_mode" != redirect ] || dns_ipv6_listening || return 1
	[ "$INTEGRATION_OK" = 1 ]
}
wait_for_core_ready() { [ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 0 ] || exit 1; record ready; }
apply_integration_locked() { [ "${OFFICIAL_SOCKET_SNAPSHOT_READY:-0}" = 0 ] || exit 1; record dns; [ "$DNS_APPLY_OK" = 1 ]; }
sync_monitor_instance() { [ "${OFFICIAL_SOCKET_SNAPSHOT_READY:-0}" = 0 ] || exit 1; record monitor; }
orchestrate_core_locked() { [ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 0 ] || exit 1; load_settings; record restart; }
restart_wrapper_locked() { [ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 0 ] || exit 1; load_settings; record full-restart; }
official_running() { return 0; }
monitors_running() { return 0; }
yaml_job_runtime_is_private() { return 0; }
yaml_job_pending_matches() { [ "$1:$2:$3" = "$token:$revision:$candidate" ]; }
write_yaml_job_state() { printf '%s\n' "$2" >>"$states"; }
log_error() { :; }
memory_paths_verified() { :; }
token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
for change in unchanged forced disk redirect interval dns dns-repair-unchanged core work ram missing-baseline dead-core wrong-bind fallback unmounted \
             normalized-enabled normalized-interval missing-field drift-after-commit drift-after-refresh \
             dns-before-drift dns-final-drift dns-repair-failure paused-log stale-writer; do
	reset_settings_fixture
	requested_work=/persistent requested_verbose=0 requested_ram=1
	requested_mode=dnsmasq-upstream requested_interval=60 force_restart=0
	case "$change" in
		forced) force_restart=1 ;;
		paused-log) : >"$NORMALIZER_RUNTIME_DIR/querylog-paused" ;;
		stale-writer) printf '%s:0|stale\n' "$$" >"$NORMALIZER_RUNTIME_DIR/querylog-runtime" ;;
		disk) STORED_RAM=0 RAW_MEMORY=0 RAM_ACTIVE=0 requested_ram=0 ;;
		redirect) STORED_MODE=redirect requested_mode=redirect ;;
		interval) requested_interval=120 ;;
		dns) requested_mode=redirect; INTEGRATION_OK=0 ;;
		dns-repair-unchanged) INTEGRATION_OK=0 ;;
		core) requested_verbose=1 ;;
		work) requested_work=/other ;;
		ram) requested_ram=0 ;;
		missing-baseline) BASELINE_OK=0 ;;
		dead-core) SOCKET_OK=0 ;;
		wrong-bind) RAM_VISIBLE=0 ;;
		fallback) RAM_ACTIVE=0 ;;
		unmounted) MOUNT_OK=0 ;;
		normalized-enabled) RAW_ENABLED=yes ;;
		normalized-interval) RAW_INTERVAL=060 ;;
		missing-field) STORED_RAM=0 RAW_MEMORY='' RAM_ACTIVE=0 requested_ram=0 ;;
		drift-after-commit) requested_interval=120 DRIFT_AFTER_COMMIT=1 ;;
		drift-after-refresh) DRIFT_AFTER_REFRESH=1 ;;
		dns-before-drift) requested_mode=redirect INTEGRATION_OK=0 DRIFT_AT_MATCH=2 ;;
		dns-final-drift) requested_mode=redirect INTEGRATION_OK=0 DRIFT_AT_MATCH=3 ;;
		dns-repair-failure) requested_mode=redirect INTEGRATION_OK=0 DNS_APPLY_OK=0 ;;
	esac
	revision="$(settings_values_revision "$STORED_ENABLED" "$STORED_WORK" "$STORED_VERBOSE" \
		"$STORED_MODE" "$STORED_RAM" "$STORED_INTERVAL")"
	candidate="$(settings_values_revision 1 "$requested_work" "$requested_verbose" \
		"$requested_mode" "$requested_ram" "$requested_interval")"
	settings_update_job_locked 1 "$requested_work" "$requested_verbose" \
		"$requested_mode" "$requested_ram" "$requested_interval" "$revision" "$token" "$candidate" "$force_restart"
	case "$change" in
		forced) [ "$(cat "$events")" = full-restart ]; restarted=1 ;;
		unchanged|disk|redirect|interval|normalized-*|missing-field)
			[ "$(cat "$events")" = monitor ]; restarted=0 ;;
		dns|dns-repair-unchanged)
			[ "$(cat "$events")" = "$(printf 'dns\nmonitor')" ]; restarted=0 ;;
		dns-final-drift|dns-repair-failure)
			[ "$(cat "$events")" = "$(printf 'dns\nrestart')" ]; restarted=1 ;;
		*) [ "$(cat "$events")" = restart ]; restarted=1 ;;
	esac
	[ "$(tail -n 1 "$states")" = "success:${candidate}:${restarted}:${revision}:${candidate}" ]
	assert_count 1 snapshot
	assert_count "$restarted" load:full
	case "$change" in
		forced|core|work|ram|fallback|unmounted|paused-log|stale-writer) assert_count 2 load:light; assert_count 0 fingerprint ;;
		unchanged|disk|redirect|missing-baseline|dead-core|wrong-bind|drift-after-refresh)
			assert_count 2 load:light; assert_count 1 fingerprint ;;
		dns-repair-unchanged) assert_count 2 load:light; assert_count 3 fingerprint ;;
		dns|dns-final-drift) assert_count 3 load:light; assert_count 3 fingerprint ;;
		dns-before-drift|dns-repair-failure) assert_count 3 load:light; assert_count 2 fingerprint ;;
		*) assert_count 3 load:light; assert_count 1 fingerprint ;;
	esac
	case "$change" in
		interval|dns|dns-before-drift|dns-final-drift|dns-repair-failure|core|work|ram|normalized-*|missing-field|drift-after-commit)
			assert_count 1 write-guard; assert_count 1 commit ;;
		*) assert_count 0 write-guard; assert_count 0 commit ;;
	esac
	case "$change" in
		forced|core|work|ram|fallback|unmounted|missing-baseline|drift-after-commit|drift-after-refresh|paused-log|stale-writer)
			assert_count 0 owned-snapshot ;;
		dns|dns-repair-unchanged) assert_count 2 owned-snapshot ;;
		*) assert_count 1 owned-snapshot ;;
	esac
done

# Toggling automatic DNS sync in either direction preserves a healthy core
# and DNS route. Only re-enabling should enqueue a refresh for a stale peer.
for pair in 10 01 00 11; do
	reset_settings_fixture
	STORED_SYNC="${pair%?}"
	next_sync="${pair#?}"
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60 "$STORED_SYNC")"
	candidate="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60 "$next_sync")"
	settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
		"$revision" "$token" "$candidate" 0 "$next_sync"
	[ "$(tail -n 1 "$states")" = "success:${candidate}:0:${revision}:${candidate}" ]
	[ "$STORED_SYNC" = "$next_sync" ] && [ "$(cat "$events")" = monitor ] || exit 1
	case "$pair" in
		01) [ "$PW_DNS_NEW" = 53335 ] ;;
		*) [ -z "$PW_DNS_NEW" ] ;;
	esac
	case "$pair" in
		01|10) assert_count 1 commit; [ "$revision" != "$candidate" ] ;;
		*) assert_count 0 commit; [ "$revision" = "$candidate" ] ;;
	esac
done

# A successful rollback must restore the disabled preference too.
(
	reset_settings_fixture
	STORED_SYNC=0
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60 0)"
	candidate="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	restart_wrapper_locked() { record full-restart-failed; return 1; }
	if settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
	   "$revision" "$token" "$candidate" 1 1; then exit 1; fi
	assert_count 2 commit
	[ "$STORED_SYNC" = 0 ] && [ "$(tail -n 1 "$states")" = "failure:${revision}:${candidate}" ] || exit 1
)

# A failed forced restart must take the existing restore path and report
# failure even if the previous runtime was successfully restored.
(
	reset_settings_fixture
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	candidate="$revision"
	restart_wrapper_locked() { record full-restart-failed; return 1; }
	if settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
	   "$revision" "$token" "$candidate" 1; then
		exit 1
	fi
	[ "$(cat "$events")" = "$(printf 'full-restart-failed\nrestart')" ]
	[ "$(tail -n 1 "$states")" = "failure:${revision}:${candidate}" ]
)

# The no-op shortcut still rereads the persisted revision after runtime work;
# a failed final read must never report success.
(
	reset_settings_fixture
	change=final-read-failure
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	candidate="$revision"
	sync_monitor_instance() {
		record monitor
		load_settings() { count "load:${1:-full}"; return 1; }
	}
	if settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
		"$revision" "$token" "$candidate"; then
		exit 1
	fi
	[ "$(cat "$events")" = monitor ]
	[ "$(tail -n 1 "$states")" = "indeterminate:${revision}:${candidate}" ]
	assert_count 2 load:light
	assert_count 0 commit
)

# A plain save or DNS-only switch must avoid the stopped-copy planner.
# A failed input comparison falls back to a guarded restart. By then a
# different interval may already have been committed.
for change in capacity force-capacity yaml-drift preview-edit preview-pending late-copy late-edit late-monitor late-respawn late-recovery-edit; do (
	reset_settings_fixture
	MEMORY_STATE_VALIDATED=1 MEMORY_DATA_DIR=/ram/data
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	desired=dnsmasq-upstream seconds=60 flag=0
	case "$change" in
		capacity) desired=none ;;
		yaml-drift) seconds=120 BASELINE_OK=0 ;;
		late-respawn) flag=1 seconds=120; printf '%s:0|stale\n' "$$" >"$NORMALIZER_RUNTIME_DIR/querylog-runtime" ;;
		*) flag=1 seconds=120 ;;
	esac
	candidate="$(settings_values_revision 1 /persistent 0 "$desired" 1 "$seconds")"
	uci_config_revision() { echo original; }
	uci_revision_matches() {
		case "$change" in
			preview-edit) STORED_MODE=redirect ;;
			preview-pending) STORED_MODE=redirect PENDING_AT_CHECK=1 ;;
			*) return 0 ;;
		esac
		return 1
	}
	memory_writeback_plan() {
		[ "$1:$2:$3" = /ram/data:/persistent/data:preview ] || exit 9
		count preview
		case "$change" in late-*) return 0 ;; esac
		echo shortfall
	}
	memory_stop_error() { return 1; }
	restart_wrapper_locked() {
		[ "$SETTINGS_RAM_ROLLBACK" = armed ] || exit 1
		record stop
		SETTINGS_RAM_ROLLBACK=resume
		if [ "$change" = late-edit ]; then STORED_ENABLED=0 RAW_ENABLED=0; fi
		return 1
	}
	resume_yaml_runtime() {
		[ "$2:$3" = /persistent:0 ] || exit 1
		[ "$STORED_ENABLED" = 1 ] || return 1
		[ "$1:$STORED_INTERVAL" = 1:60 ] || exit 1
		record resume
		if [ "$change" = late-recovery-edit ]; then STORED_INTERVAL=180 RAW_INTERVAL=180; fi
	}
	monitors_running() { [ "$change" != late-monitor ]; }
	rc=0
	settings_update_job_locked 1 /persistent 0 "$desired" 1 "$seconds" \
		"$revision" "$token" "$candidate" "$flag" || rc=$?
	result="$(tail -n 1 "$states")"
	case "$change" in
		capacity)
			[ "$rc" = 0 ] && [ "$STORED_MODE" = none ] || exit 1
			assert_count 0 preview
			exit 0 ;;
		force-capacity|yaml-drift)
			[ "$result" = "failure:$revision:$candidate:capacity" ] && [ ! -s "$events" ] || exit 1
			[ "$STORED_INTERVAL" = 60 ]
			[ "$flag" = 0 ] || assert_count 0 commit ;;
		preview-edit|preview-pending)
			assert_count 0 commit
			if [ "$change" = preview-edit ]; then assert_count 1 snapshot; else assert_count 0 snapshot; fi
			[ "$STORED_MODE" = redirect ] && [ ! -s "$events" ] || exit 1 ;;
		late-edit)
			[ "$result" = "indeterminate:$revision:$candidate" ] &&
				[ "$(cat "$events")" = stop ] && [ "$STORED_ENABLED" = 0 ] || exit 1 ;;
		late-copy|late-monitor|late-respawn|late-recovery-edit)
			[ "$(cat "$events")" = "$(printf 'stop\nresume\nmonitor')" ]
			if [ "$change" = late-copy ] || [ "$change" = late-respawn ]; then
				[ "$result" = "failure:$revision:$candidate:resumed" ]
			else
				[ "$result" = "indeterminate:$revision:$candidate" ]
			fi ;;
	esac
	[ "$rc" = 1 ]
	if [ "$change" = late-recovery-edit ]; then [ "$STORED_INTERVAL" = 180 ] || exit 1; fi
	assert_count 1 preview
); done

# A concurrent committed edit still belongs to the user if the failure is
# unrelated to RAM. Neither a failed save nor a failed apply may replace it.
for fault in save apply; do (
	reset_settings_fixture
	STORED_RAM=0 RAW_MEMORY=0 RAM_ACTIVE=0
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 0 60)"
	external_edit() {
		STORED_ENABLED=0 RAW_ENABLED=0
		return 1
	}
	if [ "$fault" = save ]; then
		refresh_managed_config_snapshot() { external_edit; }
	fi
	restart_wrapper_locked() { record apply; external_edit; }
	rc=0
	settings_update_locked 1 /persistent 0 dnsmasq-upstream 0 120 "$revision" 1 || rc=$?
	[ "$rc" = 2 ] && [ "$STORED_ENABLED:$STORED_INTERVAL" = 0:120 ] || exit 1
	if [ "$fault" = save ]; then [ ! -s "$events" ]; else [ "$(cat "$events")" = apply ]; fi
	assert_count 1 commit
); done

# A core validation may overlap another commit. A new redirect or timer
# can be adopted in place. Other inputs must not enter a stale write.
for edit in mode interval staged verbose disabled invalid same; do (
	reset_settings_fixture
	STORED_RAM=0 RAW_MEMORY=0 RAM_ACTIVE=0
	SETTINGS_APPLY_ACTIVE=1
	load_settings light
	memory_run_with_official_path_guard() { record "sync:$redirect_mode:$memory_writeback_interval"; }
	case "$edit" in
		same) ;;
		mode) STORED_MODE=none ;;
		interval) RAW_INTERVAL=120 ;;
		invalid) RAW_INTERVAL=abc ;;
		disabled) RAW_ENABLED=0 ;;
		verbose) STORED_VERBOSE=1 RAW_INTERVAL=120 ;;
		staged) STORED_MODE=redirect PENDING_AT_CHECK=1 ;;
	esac
	rc=0
	sync_official_uci || rc=$?
	case "$edit" in
		same) [ "$rc:$(cat "$events")" = 0:sync:dnsmasq-upstream:60 ] ;;
		mode) [ "$rc:$(cat "$events")" = 0:sync:none:60 ] ;;
		interval) [ "$rc:$(cat "$events")" = 0:sync:dnsmasq-upstream:120 ] ;;
		*) [ "$rc" = 1 ] && [ ! -s "$events" ] || exit 1 ;;
	esac
	assert_count 0 commit
); done

# A failed force operation cannot leave a running writer without monitors,
# or start it when the user already stopped it.
for writer in live stopped; do (
	reset_settings_fixture
	STORED_RAM=0 RAW_MEMORY=0 RAM_ACTIVE=0
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 0 60)"
	official_running() { [ "$writer" = live ]; }
	monitors_running() { return 1; }
	restart_wrapper_locked() { record apply; STORED_VERBOSE=1; return 1; }
	rc=0
	settings_update_locked 1 /persistent 0 dnsmasq-upstream 0 120 "$revision" 1 || rc=$?
	[ "$rc:$STORED_VERBOSE:$STORED_INTERVAL" = 2:1:120 ]
	if [ "$writer" = live ]; then
		[ "$(cat "$events")" = "$(printf 'apply\nmonitor')" ]
	else
		[ "$(cat "$events")" = apply ]
	fi
	assert_count 1 commit
); done

# An independent commit accepted while the new process is becoming ready
# must also reach the last-known configuration copy. Never save an overlay.
for edit in committed snapshot-error pending; do (
	reset_settings_fixture
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	candidate="$revision"
	refresh_managed_config_snapshot() {
		record "snapshot:$STORED_INTERVAL"
		[ "$STORED_INTERVAL" != 120 ] || [ "$edit" != snapshot-error ]
	}
	restart_wrapper_locked() {
		record start
		STORED_INTERVAL=120 RAW_INTERVAL=120
		if [ "$edit" = pending ]; then PENDING_AT_CHECK=1; fi
		return 0
	}
	if settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
		"$revision" "$token" "$candidate" 1; then exit 1; fi
	[ "$(tail -n 1 "$states")" = "indeterminate:${revision}:${candidate}" ]
	if [ "$edit" = pending ]; then
		[ "$(cat "$events")" = "$(printf 'snapshot:60\nstart')" ]
	else
		[ "$(cat "$events")" = "$(printf 'snapshot:60\nstart\nsnapshot:120')" ]
	fi
	assert_count 0 commit
); done

# A healthy Apply must still repair official autostart if it was re-enabled.
(
	reset_settings_fixture
	mkdir "$test_tmp/rc.d"
	eval "$(function_body "$init_file" disable_official_if_linked | sed "s@/etc/rc.d@$test_tmp/rc.d@")"
	OFFICIAL_SERVICE="$test_tmp/official"
	export APPLY_EVENTS="$events"
	printf '%s\n' '#!/bin/sh' 'echo "$1" >>"$APPLY_EVENTS"' >"$OFFICIAL_SERVICE"
	chmod 0700 "$OFFICIAL_SERVICE"
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	settings_update_locked 1 /persistent 0 dnsmasq-upstream 1 60 "$revision"
	[ "$(cat "$events")" = monitor ]
	ln -s "$OFFICIAL_SERVICE" "$test_tmp/rc.d/S99aghmanager"
	ln -s "$OFFICIAL_SERVICE" "$test_tmp/rc.d/K01aghmanager"
	settings_update_locked 1 /persistent 0 dnsmasq-upstream 1 60 "$revision"
	[ "$(cat "$events")" = "$(printf 'monitor\ndisable\nmonitor')" ]
)

# A matching revision does not imply healthy background instances.
for final_fault in monitor core; do (
	reset_settings_fixture
	change=final-$final_fault
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	candidate="$revision"
	if [ "$final_fault" = monitor ]; then
		monitors_running() { return 1; }
	else
		official_running() { return 1; }
	fi
	if settings_update_job_locked 1 /persistent 0 dnsmasq-upstream 1 60 \
		"$revision" "$token" "$candidate" 1; then exit 1; fi
	[ "$(tail -n 1 "$states")" = "indeterminate:${revision}:${candidate}" ]
	[ "$(cat "$events")" = full-restart ]
	assert_count 0 commit
); done

# A stale revision or pending edit still fails before runtime repair. A pending
# edit appearing after the raw field reads also cannot authorize the no-op.
for change in stale pending-before-load pending-after-raw; do
	reset_settings_fixture
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	case "$change" in
		stale) revision=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
		pending-before-load) PENDING_AT_CHECK=1 ;;
		pending-after-raw) PENDING_AT_CHECK=3 ;;
	esac
	if settings_update_locked 1 /persistent 0 dnsmasq-upstream 1 60 "$revision"; then
		printf '%s unexpectedly applied settings\n' "$change" >&2
		exit 1
	fi
	[ ! -s "$events" ]
	assert_count 0 commit
	assert_count 0 fingerprint
	assert_count 0 snapshot
done

# The merged UCI view can look correct while an external DNS edit is still
# pending. Such a view cannot authorize the unchanged-settings shortcut.
(
	eval "$(function_body "$init_file" integration_status_locked)"
	reset_settings_fixture
	revision="$(settings_values_revision 1 /persistent 0 dnsmasq-upstream 1 60)"
	uci_guard_no_delta() { [ "$1" != "$pending_package" ]; }
	apply_integration_locked() { return 1; }
	for pending_package in dhcp firewall; do
		: >"$events"
		settings_update_locked 1 /persistent 0 dnsmasq-upstream 1 60 "$revision"
		grep -qx restart "$events"
		! grep -q '^monitor$' "$events"
	done
)

# A real non-boot prepare->service_started must copy fresh RAM in exactly once,
# never copy it back before the writer has run, and synchronize UCI only once.
for name in prepare_wrapper_locked service_started orchestrate_core_locked; do
	eval "$(function_body "$init_file" "$name")"
done
STORED_ENABLED=1 STORED_WORK=/persistent STORED_RAM=1 RAM_ACTIVE=0
START_PREPARED=1 START_DISABLED=0 WRAPPER_BOOT=0
CORE_RUNNING=0
load_settings() {
	count "startup-load:${1:-full}"
	service_enabled=1 persistent_work_dir=/persistent work_dir=/persistent
	persistent_config_file=/persistent/AdGuardHome.yaml config_file="$persistent_config_file"
	previous_work_dir=/persistent memory_requested=1 MEMORY_ACTIVE="$RAM_ACTIVE"
	MEMORY_BACKING_WORK_DIR=/persistent redirect_mode=dnsmasq-upstream
}
run_locked() { "$@"; }
official_running() { [ "$CORE_RUNNING" = 1 ]; }
memory_verify_running_mount() { :; }
clear_recorded_integration_locked() { :; }
wait_for_core_stopped() { CORE_RUNNING=0; }
memory_reconcile_requested_storage_locked() { :; }
memory_copy_stopped_data_locked() { record copy-back; }
ensure_config_file() { record ensure; }
validate_work_dir_mount_dependency() { record mount-check; }
check_core_config() { dns_port=53335; record check-config; }
sync_yaml_managed_fields_checked() { :; }
memory_prepare_or_fallback_locked() { record copy-in; RAM_ACTIVE=1 MEMORY_ACTIVE=1; }
sync_official_uci() { record uci-sync; }
core_runtime_fingerprint() { printf 'fixture\n'; }
remember_core_runtime() { record baseline; }
wait_for_core_ready() { CORE_RUNNING=1; record ready; }
start_official_core() { "$OFFICIAL_SERVICE" start; }
: >"$events"
: >"$counts"
prepare_wrapper_locked
[ ! -s "$events" ]
: >"$counts"
service_started
[ "$(grep -c '^copy-in$' "$events")" = 1 ]
! grep -q '^copy-back$' "$events"
[ "$(grep -c '^uci-sync$' "$events")" = 1 ]
[ "$(grep -c '^check-config$' "$events")" = 1 ]
assert_count 1 startup-load:full
grep -qx baseline "$events"

# Failure to retain this optimization record never turns a ready core into
# a failed activation or cancels its working DNS takeover.
remember_core_runtime() { return 1; }
orchestrate_core_locked
[ "$CORE_RUNNING" = 1 ]

# Bootstrap still checks YAML and restores DNS before its interface-up event,
# without creating a RAM generation or committing the official definition.
WRAPPER_BOOT=1 RAM_ACTIVE=0 CORE_RUNNING=0
clear_recorded_integration_locked() { record cleanup; }
: >"$events"
prepare_wrapper_locked
[ "$(cat "$events")" = "$(printf 'cleanup\nensure\ncheck-config')" ]
printf 'ok - runtime drift guard, selective settings apply and one stopped-core preparation\n'

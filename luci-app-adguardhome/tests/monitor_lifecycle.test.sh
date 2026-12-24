#!/bin/sh

set -eu
memory_verify_running_mount() { :; }
memory_paths_verified() { :; }
querylog_guard() { :; }

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM

# Execute the real lifecycle entry points without launching a core or monitor.
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
YAML_JOB_RUNTIME_DIR="$test_tmp"
printf '4.0.4\n' > "$test_tmp/version"
for name in official_unregistered \
	record_ready_core_runtime monitor_needed declare_monitor_instance sync_monitor_instance installation_complete apk_preserve_manual_stop start_service \
	finish_core_start orchestrate_core_locked reconcile_core_locked monitor_interval_locked; do
	eval "$(function_body "$init_file" "$name" | sed "s|/usr/share/luci-app-adguardhome/version|$test_tmp/version|g")"
done

initscript=/etc/init.d/AdGuardHome
OFFICIAL_SERVICE=/bin/true
mkdir "$test_tmp/rc.d"
eval "$(function_body "$init_file" disable_official_if_linked | sed "s@/etc/rc.d@$test_tmp/rc.d@")"
TEST_ENABLED=0
TEST_RUNNING=0
TEST_RAM=0
TEST_INTERVAL=60
TEST_MODE=dnsmasq-upstream
TEST_BACKING=/etc/AdGuardHome
TEST_COMMIT_FAIL=0
PREPARE_CALLS=0
CORE_STARTS=0
MONITOR_STARTS=0
MONITOR_PID=0
LIVE_DEFINITION=""
TX_DEFINITION=""
printf '\n' >"$test_tmp/definition"
printf '0 0\n' >"$test_tmp/monitor-state"

load_settings() {
	service_enabled="$TEST_ENABLED"
	persistent_work_dir=/etc/AdGuardHome
	persistent_config_file="$persistent_work_dir/AdGuardHome.yaml"
	work_dir="$persistent_work_dir"
	config_file="$persistent_config_file"
	previous_work_dir="$persistent_work_dir"
	MEMORY_ACTIVE="$TEST_RAM"
	MEMORY_BACKING_WORK_DIR="$TEST_BACKING"
	memory_requested="$TEST_RAM"
	memory_writeback_interval="$TEST_INTERVAL"
	redirect_mode="$TEST_MODE"
	MONITOR_SETTINGS_READY=1
}
prepare_yaml_job_runtime() { return 0; }
prepare_wrapper_locked() {
	PREPARE_CALLS=$((PREPARE_CALLS + 1))
	load_settings
	[ "$service_enabled" = 1 ] || return 2
}
run_locked() { "$@"; }
clear_recorded_integration_locked() { return 0; }
official_running() { [ "$TEST_RUNNING" = 1 ]; }
wait_for_core_stopped() { TEST_RUNNING=0; }
wait_for_core_ready() { TEST_RUNNING=1; CORE_STARTS=$((CORE_STARTS + 1)); }
memory_copy_stopped_data_locked() { return 0; }
memory_deactivate_locked() { TEST_RAM=0; MEMORY_ACTIVE=0; }
memory_reconcile_requested_storage_locked() { TEST_BACKING="$persistent_work_dir"; }
ensure_config_file() { return 0; }
start_official_core() { "$OFFICIAL_SERVICE" start; }
validate_work_dir_mount_dependency() { return 0; }
check_core_config() { dns_port=53335; }
core_runtime_fingerprint() { printf 'fixture\n'; }
remember_core_runtime() { return 0; }
sync_yaml_managed_fields_checked() { return 0; }
memory_prepare_or_fallback_locked() { MEMORY_BACKING_WORK_DIR="$persistent_work_dir"; }
load_runtime_dns_port() { dns_port=53335; }
official_socket_snapshot() { return 0; }
sync_official_uci() { return 0; }
apply_integration_locked() { return 0; }
dns_port_listening() { return 0; }
integration_matches_desired() { return 0; }
fail_safe_locked() { return 0; }
log_error() { printf '%s\n' "$*" >&2; }

# Model procd's name-keyed set: an identical instance declaration keeps its PID.
procd_open_service() {
	[ "$*" = "AdGuardHome $initscript" ] || return 1
	TX_DEFINITION=""
	TX_TRIGGERS=""
}
procd_open_instance() {
	case "$1" in
		monitor) [ -z "$TX_DEFINITION" ] || return 1; TX_DEFINITION=monitor ;;
		querylog_monitor) [ -n "$TX_DEFINITION" ] || return 1; TX_DEFINITION="$TX_DEFINITION;$1" ;;
		*) return 1 ;;
	esac
}
procd_set_param() { TX_DEFINITION="${TX_DEFINITION}|$*"; }
procd_close_instance() { return 0; }
read_monitor_state() {
	IFS= read -r LIVE_DEFINITION <"$test_tmp/definition"
	read -r MONITOR_STARTS MONITOR_PID <"$test_tmp/monitor-state"
}
commit_monitor_definition() {
	[ "$TEST_COMMIT_FAIL" = 0 ] || return 1
	read_monitor_state
	if [ "$TX_DEFINITION" != "$LIVE_DEFINITION" ]; then
		LIVE_DEFINITION="$TX_DEFINITION"
		MONITOR_PID=0
		if [ -n "$LIVE_DEFINITION" ]; then
			MONITOR_STARTS=$((MONITOR_STARTS + 1))
			MONITOR_PID="$MONITOR_STARTS"
		fi
	fi
	printf '%s\n' "$LIVE_DEFINITION" >"$test_tmp/definition"
	printf '%s %s\n' "$MONITOR_STARTS" "$MONITOR_PID" >"$test_tmp/monitor-state"
}
# The platform helper masks ubus failure during JSON cleanup. Apply must use
# its direct checked submission rather than inherit this return-status loss.
procd_close_service() { commit_monitor_definition || true; }
json_set_namespace() { [ "$*" = procd ]; }
json_close_object() { return 0; }
json_add_array() { [ "$*" = triggers ]; }
json_close_array() { return 0; }
# Native rule generation and event matching are covered by
# scripts/tests/interface-trigger.integration.sh; this test covers submission.
service_triggers() { TX_TRIGGERS=1; }
json_dump() {
	[ "$TX_TRIGGERS" = 1 ] || return 1
	printf '%s\n' "$TX_DEFINITION"
}
ubus() {
	[ "$1 $2 $3" = 'call service set' ] || return 1
	TX_DEFINITION="$4"
	commit_monitor_definition
}

# rc.common opens/closes the service transaction around start_service().
procd_open_service AdGuardHome "$initscript"
start_service
procd_close_service
[ "$START_PREPARED:$START_DISABLED:$MONITOR_PID:$PREPARE_CALLS" = 1:1:0:1 ]

TEST_ENABLED=1
orchestrate_core_locked
read_monitor_state
expected="monitor|command /bin/sh /usr/share/luci-app-adguardhome/monitor.sh 4.0.4|stdout 1|stderr 1|env AGH_MONITOR_VERSION=4.0.4|respawn 3600 5 0|term_timeout 5"
expected="$expected;querylog_monitor|command /bin/sh /usr/share/luci-app-adguardhome/querylog-monitor.sh 4.0.4|stdout 1|stderr 1|env AGH_MONITOR_VERSION=4.0.4|respawn 3600 5 0|term_timeout 5"
[ "$LIVE_DEFINITION" = "$expected" ]
[ "$MONITOR_STARTS:$MONITOR_PID:$CORE_STARTS" = 1:1:1 ]
orchestrate_core_locked
read_monitor_state
[ "$MONITOR_STARTS:$MONITOR_PID:$CORE_STARTS" = 1:1:2 ]

# Enabled start and monitor-initiated RAM/workdir reconciliation must submit
# exactly the same definition, without a second instance or self-restart.
procd_open_service AdGuardHome "$initscript"
start_service
procd_close_service
[ "$LIVE_DEFINITION" = "$expected" ]
[ "$START_PREPARED:$START_DISABLED:$MONITOR_STARTS:$MONITOR_PID" = 1:0:1:1 ]
TEST_RAM=1
TEST_BACKING=/etc/AdGuardHome-old
monitor_interval_locked >"$test_tmp/interval"
read_monitor_state
[ "$(cat "$test_tmp/interval")" = 60 ]
[ "$LIVE_DEFINITION" = "$expected" ]
[ "$MONITOR_STARTS:$MONITOR_PID:$CORE_STARTS" = 1:1:3 ]

TEST_ENABLED=0
orchestrate_core_locked
read_monitor_state
[ "$TEST_RUNNING:$MONITOR_PID:$MONITOR_STARTS" = 0:0:1 ]
[ -z "$LIVE_DEFINITION" ]
TEST_ENABLED=1
orchestrate_core_locked
read_monitor_state
[ "$MONITOR_STARTS:$MONITOR_PID" = 2:2 ]
TEST_ENABLED=0
reconcile_core_locked
read_monitor_state
[ "$TEST_RUNNING:$MONITOR_PID:$MONITOR_STARTS" = 0:0:2 ]
[ -z "$LIVE_DEFINITION" ]

# A failed monitor submission must fail both direct apply paths and disabled
# reconciliation. The existing active declaration must not be changed on failure.
TEST_ENABLED=1
orchestrate_core_locked
TEST_COMMIT_FAIL=1
for action in enabled-apply disabled-apply disabled-reconcile; do
	case "$action" in enabled-apply) TEST_ENABLED=1 ;; *) TEST_ENABLED=0 ;; esac
	rc=0
	case "$action" in
		disabled-reconcile) reconcile_core_locked || rc=$? ;;
		*) orchestrate_core_locked || rc=$? ;;
	esac
	[ "$rc" = 1 ] || { printf 'monitor commit failure was ignored: %s\n' "$action" >&2; exit 1; }
	read_monitor_state
	[ "$LIVE_DEFINITION" = "$expected" ] && [ "$MONITOR_STARTS:$MONITOR_PID" = 3:3 ]
done

# Exercise the real preparation result across a subshell, as run_locked does.
# No parent settings variables may be needed to select the monitor definition.
(
	for name in prepare_wrapper_locked service_started stop_wrapper_locked memory_writeback_locked_command; do
		eval "$(function_body "$init_file" "$name")"
	done
	run_locked() ( "$@"; )
	check_core_config() { return 0; }
	memory_discard_incomplete_runtime_locked() { return 0; }
	events="$test_tmp/idle-monitor-events"
	clear_recorded_integration_locked() { printf 'cleanup\n' >>"$events"; }
	wait_for_core_ready() { printf 'start\n' >>"$events"; }
	wait_for_core_stopped() { TEST_RUNNING=0; printf 'stop\n' >>"$events"; }
	TEST_COMMIT_FAIL=0
	TEST_ENABLED=1
	TEST_RUNNING=0
	TEST_BACKING=/etc/AdGuardHome
	for TEST_INTERVAL in 0 60; do
		for TEST_MODE in dnsmasq-upstream redirect none; do
			for TEST_RAM in 0 1; do
				unset service_enabled redirect_mode memory_requested
				: >"$events"
				procd_open_service AdGuardHome "$initscript"
				start_service
				[ "$START_PREPARED:$START_DISABLED" = 1:0 ]
				[ "$TX_DEFINITION" = "$expected" ]
				procd_close_service
				service_started
				read_monitor_state
				grep -qx start "$events"
				grep -qx cleanup "$events"
				[ "$LIVE_DEFINITION" = "$expected" ] && [ "$MONITOR_PID" -gt 0 ]
			done
		done
	done
	# Even with no takeover or schedule, protect the query log partition.
	TEST_MODE=none TEST_RAM=1
	: >"$events"
	for TEST_INTERVAL in 0 60 0; do
		load_settings
		sync_monitor_instance
		read_monitor_state
		[ "$LIVE_DEFINITION" = "$expected" ] && [ "$MONITOR_PID" -gt 0 ]
	done
	[ ! -s "$events" ]
	for TEST_MODE in redirect none dnsmasq-upstream none; do
		load_settings
		sync_monitor_instance
		read_monitor_state
		[ "$LIVE_DEFINITION" = "$expected" ] && [ "$MONITOR_PID" -gt 0 ]
	done
	[ ! -s "$events" ]
	# Space-only monitoring still runs the normal core-stop/cleanup hook.
	TEST_MODE=none TEST_RAM=0 TEST_RUNNING=1
	: >"$events"
	run_locked stop_wrapper_locked 0
	[ "$(cat "$events")" = "$(printf 'cleanup\nstop')" ]
	# Disabling only the schedule must keep manual write-back and the RAM-stop
	# boundary available even when the timer is disabled.
	TEST_RAM=1 TEST_INTERVAL=0 TEST_RUNNING=1
	memory_copy_live_data_locked() { printf 'writeback\n' >>"$events"; }
	memory_deactivate_locked() { printf 'deactivate\n' >>"$events"; }
	: >"$events"
	rc=0
	memory_writeback_locked_command "" 60 || rc=$?
	[ "$rc" = 2 ] && [ ! -s "$events" ] || exit 1
	memory_writeback_locked_command
	run_locked stop_wrapper_locked 0
	[ "$(cat "$events")" = "$(printf 'writeback\ncleanup\nstop\ndeactivate')" ]
)

# Apply/reload also repairs independent official autostart. Failure must leave
# the running core untouched rather than continue to cleanup/stop/start.
(
	eval "$(function_body "$init_file" reload_service)"
	OFFICIAL_SERVICE="$test_tmp/official"
	export MONITOR_TEST_OFFICIAL_LOG="$test_tmp/official-events" MONITOR_TEST_FAILURE=""
	printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$1" >>"$MONITOR_TEST_OFFICIAL_LOG"' \
		'[ "$MONITOR_TEST_FAILURE" != "$1" ]' >"$OFFICIAL_SERVICE"
	chmod 0755 "$OFFICIAL_SERVICE"
	clear_recorded_integration_locked() { printf 'cleanup\n' >>"$MONITOR_TEST_OFFICIAL_LOG"; }
	TEST_ENABLED=1 TEST_RUNNING=1 TEST_RAM=0 TEST_MODE=dnsmasq-upstream TEST_COMMIT_FAIL=0
	ln -s "$OFFICIAL_SERVICE" "$test_tmp/rc.d/S99aghmanager"
	for action in orchestrate_core_locked reload_service; do
		: >"$MONITOR_TEST_OFFICIAL_LOG"
		MONITOR_TEST_FAILURE=""
		"$action"
		[ "$(cat "$MONITOR_TEST_OFFICIAL_LOG")" = "$(printf 'disable\ncleanup\nstop\nstart')" ]
		: >"$MONITOR_TEST_OFFICIAL_LOG"
		MONITOR_TEST_FAILURE=disable
		previous_starts="$CORE_STARTS"
		if "$action"; then exit 1; fi
		[ "$(cat "$MONITOR_TEST_OFFICIAL_LOG")" = disable ]
		[ "$TEST_RUNNING:$CORE_STARTS" = "1:$previous_starts" ]
	done
	rm "$test_tmp/rc.d/S99aghmanager"
	ln -s "$test_tmp/missing" "$test_tmp/rc.d/K01aghmanager"
	if disable_official_if_linked; then exit 1; fi
	rm "$test_tmp/rc.d/K01aghmanager"
	rmdir "$test_tmp/rc.d"
	if disable_official_if_linked; then exit 1; fi
	mkdir "$test_tmp/rc.d"
	: >"$MONITOR_TEST_OFFICIAL_LOG"
	reload_service
	[ "$(cat "$MONITOR_TEST_OFFICIAL_LOG")" = "$(printf 'cleanup\nstop\nstart')" ]

	# On a forced restart only an empty registry before and after writer
	# verification can skip the second stop. Simulate a late registration
	# even when the new instance has no PID yet.
	sync_monitor_instance() { :; }
	wait_for_core_stopped() { printf 'wait\n' >>"$MONITOR_TEST_OFFICIAL_LOG"; }
	adguard_uid_process_exists() { printf 'uid\n' >>"$MONITOR_TEST_OFFICIAL_LOG"; [ "$scenario" = writer ]; }
	ubus() {
		[ "$*" = '-t 2 -S call service list {"name":"aghmanager"}' ] || return 1
		case "$scenario" in
			absent|writer) echo '{}' ;;
			trigger) echo '{"adguardhome":{}}' ;;
			active) echo '{"aghmanager":{"instances":{"core":{"running":true}}}}' ;;
			respawn) echo '{"aghmanager":{"instances":{"core":{"running":false}}}}' ;;
			late) if grep -qx uid "$MONITOR_TEST_OFFICIAL_LOG"; then echo '{"adguardhome":{}}'; else echo '{}'; fi ;;
			malformed) echo '{' ;;
			offline) echo '{}'; return 1 ;;
		esac
	}
	for scenario in absent trigger active respawn late writer malformed offline; do
		: >"$MONITOR_TEST_OFFICIAL_LOG"
		orchestrate_core_locked "" stopped
		case "$scenario" in
			absent) expected='cleanup\nuid\nstart' ;;
			late|writer) expected='cleanup\nuid\nstop\nwait\nstart' ;;
			*) expected='cleanup\nstop\nwait\nstart' ;;
		esac
		[ "$(cat "$MONITOR_TEST_OFFICIAL_LOG")" = "$(printf '%b' "$expected")" ]
	done
	: >"$MONITOR_TEST_OFFICIAL_LOG"
	rm "$OFFICIAL_SERVICE"
	if orchestrate_core_locked "" stopped; then exit 1; fi
	[ ! -s "$MONITOR_TEST_OFFICIAL_LOG" ]
)

# Force Apply only retires the old monitors after the actual orchestration
# path has restored DNS, published the writer and prepared the new map.
(
	eval "$(function_body "$init_file" restart_wrapper_locked)"
	eval "$(function_body "$init_file" retire_monitor_instances_locked)"
	eval "$(function_body "$init_file" coordinator_present)"
	events="$test_tmp/full-restart-events"
	TEST_RAM=0 TEST_ENABLED=1
	early_core_retry() { printf 'early\n' >>"$events"; [ "$scenario" != timer-failed ]; }
	log_error() { printf 'error\n' >>"$events"; }
	stop_wrapper_locked() { printf 'stop-data\n' >>"$events"; [ "$scenario" != stop-failed ]; }
	official_unregistered() { return 0; }
	adguard_uid_process_exists() { return 1; }
	start_official_core() { printf 'start\n' >>"$events"; [ "$scenario" != start-failed ]; }
	apply_integration_locked() { printf 'dns\n' >>"$events"; }
	record_ready_core_runtime() { printf 'binding\n' >>"$events"; }
	json_dump() {
		printf 'prepare\n' >>"$events"
		[ "$scenario" != prepare-failed ] || return 1
		printf '%s\n' "$TX_DEFINITION"
	}
	jsonfilter() {
		IFS= read -r listing && [ "$listing" = '{"AdGuardHome":{}}' ] || return 1
		printf '{}\n'
	}
	sleep() { printf 'wait\n' >>"$events"; }
	ubus() {
		case "$*" in
			*'service set'*)
				if [ "$TEST_ENABLED" = 1 ]; then
					[ "$4" = "$expected" ] || return 1
				else
					[ -z "$4" ] || return 1
				fi
				printf 'submit\n' >>"$events"
				[ "$scenario" != submit-failed ] ;;
			*'service delete'*) printf 'delete\n' >>"$events"; [ "$scenario" != delete-failed ] ;;
			*'service list'*)
				[ "$scenario" != query-failed ] || return 1
				count="$(cat "$test_tmp/queries")"
				printf '%s\n' "$((count + 1))" >"$test_tmp/queries"
				if [ "$scenario:$count" = malformed:1 ]; then
					printf '{\n'
				elif [ "$count" -ge "$cleared" ]; then
					printf '{}\n'
				else
					printf '{"AdGuardHome":{}}\n'
				fi
				;;
			*) return 1 ;;
		esac
	}
	for scenario in absent immediate normal slow timer-failed stuck stop-failed start-failed \
			prepare-failed query-failed delete-failed malformed submit-failed disabled; do
		: >"$events"
		printf '0\n' >"$test_tmp/queries"
		cleared=2 prefix='stop-data\nstart\ndns\nbinding\nprepare' suffix='\ndelete\nearly\nsubmit'
		case "$scenario" in
			absent) cleared=0; suffix='\nsubmit' ;;
			immediate) cleared=1; suffix='\ndelete\nsubmit' ;;
			slow) cleared=3; suffix='\ndelete\nearly\nwait\nsubmit' ;;
			timer-failed) suffix='\ndelete\nearly\nwait\nsubmit' ;;
			disabled) TEST_ENABLED=0; prefix='stop-data\nprepare' ;;
			stuck) cleared=99 ;;
		esac
		case "$scenario" in
			stop-failed|start-failed|prepare-failed|query-failed|delete-failed|malformed|submit-failed)
				if restart_wrapper_locked; then exit 1; fi
				case "$scenario" in
					stop-failed) prefix=stop-data ;;
					start-failed) prefix='stop-data\nstart\nerror' ;;
					delete-failed|malformed) prefix="$prefix\ndelete" ;;
					submit-failed) prefix="$prefix$suffix" ;;
				esac
				[ "$(cat "$events")" = "$(printf '%b' "$prefix")" ] ;;
			stuck)
				if restart_wrapper_locked; then exit 1; fi
				[ "$(grep -c '^wait$' "$events")" = 10 ]
				[ "$(grep -c '^early$' "$events")" = 1 ]
				[ "$(tail -n 1 "$events")" = error ]
				[ "$(head -n 5 "$events")" = "$(printf '%b' "$prefix")" ]
				! grep -q '^submit$' "$events" ;;
			*)
				restart_wrapper_locked
				[ "$(cat "$events")" = "$(printf '%b' "$prefix$suffix")" ] ;;
		esac
	done
)

printf 'ok - monitor duty selection, full restart, identical declarations and failed submission propagation\n'

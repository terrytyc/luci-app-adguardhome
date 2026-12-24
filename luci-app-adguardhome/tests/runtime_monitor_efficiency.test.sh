#!/bin/sh

if ! (eval 'exec 1000<&0 && exec 1000<&-') 2>/dev/null; then
	exec busybox ash "$0" "$@"
fi
set -eu
memory_verify_running_mount() { :; }
memory_paths_verified() { :; }
querylog_guard() { :; }

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
grep -qx MONITOR_INTERVAL=30 "$init_file"
for name in reconcile_core_locked monitor_interval_locked memory_read_committed_active monitor wait_for_core_ready \
	single_core_listener querylog_process_identity monitor_writer_hint monitor_dns_wait normalize_memory_writeback_interval; do
	eval "$(function_body "$init_file" "$name")"
done

events="${test_tmp}/reconcile"
record() { printf '%s\n' "$*" >>"$events"; }
load_settings() {
	[ "$*" = light ] || return 1
	record settings
	service_enabled="$TEST_ENABLED"
	MEMORY_ACTIVE="$TEST_MEMORY_ACTIVE"
	memory_requested="$TEST_MEMORY_REQUESTED"
	MEMORY_BACKING_WORK_DIR="$TEST_BACKING"
	persistent_work_dir=/etc/AdGuardHome
	work_dir="$persistent_work_dir"
	redirect_mode="$TEST_MODE"
	memory_writeback_interval="${TEST_INTERVAL:-60}"
	MONITOR_SETTINGS_READY=1
}
clear_recorded_integration_locked() { record cleanup; }
orchestrate_core_locked() { record orchestrate; }
official_running() { [ "$TEST_RUNNING" = 1 ]; }
pending_dns_running() { official_running; }
official_test_service() { record "service:$*"; }
wait_for_core_stopped() { record stopped; }
memory_deactivate_locked() { record "deactivate:$*"; }
sync_monitor_instance() { record monitor-sync; }
load_runtime_dns_port() { record dns-port; dns_port=53335; }
official_socket_snapshot() { OFFICIAL_SOCKET_PIDS=" $$"; record snapshot; }
dns_port_listening() { record socket; }
integration_matches_desired() { record integration; }
fail_safe_locked() { record failsafe; }
OFFICIAL_SERVICE=official_test_service
TEST_ENABLED=1
TEST_MEMORY_ACTIVE=0
TEST_MEMORY_REQUESTED=0
TEST_RUNNING=1
TEST_BACKING=/etc/AdGuardHome
TEST_MODE=none

reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\ncleanup')" ]
: >"$events"
TEST_MEMORY_ACTIVE=1
TEST_MEMORY_REQUESTED=1
reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\ncleanup')" ]
: >"$events"
TEST_BACKING=/etc/AdGuardHome-old
reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\norchestrate')" ]
: >"$events"
TEST_BACKING=/etc/AdGuardHome
TEST_ENABLED=0
reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\ncleanup\nservice:stop\nstopped\ndeactivate:\nmonitor-sync')" ]
# A respawn delay leaves no running process but retains a procd registration.
: >"$events"
TEST_RUNNING=0 TEST_MEMORY_ACTIVE=0 TEST_MEMORY_REQUESTED=0 reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\ncleanup\nservice:stop\nstopped\nmonitor-sync')" ]
(
	eval "$(function_body "$init_file" reload_service_if_present)"
	log_error() { :; }
	if reload_service_if_present "$test_tmp/missing-firewall" reload; then exit 1; fi
	RELOAD_SERVICES=0 reload_service_if_present "$test_tmp/missing-firewall" reload
)
: >"$events"
TEST_ENABLED=1
TEST_MODE=dnsmasq-upstream
reconcile_core_locked
[ "$(cat "$events")" = "$(printf 'settings\ndns-port\nsnapshot\nsocket\nintegration')" ]
(
	: >"$events"
	official_socket_snapshot() { record unavailable; return 2; }
	if reconcile_core_locked; then exit 1; fi
	[ "$(cat "$events")" = "$(printf 'settings\ndns-port\nunavailable')" ]
)

# A failed read can never establish DNS. Keep the previous route only when
# the owned sockets and the complete previously managed rule still agree.
(
	eval "$(function_body "$init_file" is_valid_port)"
	eval "$(function_body "$init_file" recorded_dns_listener)"
	PLUGIN_CONFIG=aghmanager PLUGIN_SECTION=luci MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
	FIREWALL_SECTION=AdGuardHome
	uci() {
		case "$TEST_MODE:$*" in
			'dnsmasq-upstream:-q get aghmanager.luci.managed_dnsmasq_upstream'|\
			'redirect:-q get firewall.AdGuardHome.dest_port') printf '%s\n' "$RECORDED_PORT" ;;
			*) return 1 ;;
		esac
	}
	load_runtime_dns_port() { record dns-port; return "$READ_RC"; }
	dns_port_listening() { record "socket:$dns_port"; [ "$TEST_RUNNING" = 1 ]; }
	integration_matches_desired() { record integration; [ "$MATCH" = 1 ]; }
	core_respawn_pending() { return 1; }
	for TEST_MODE in dnsmasq-upstream redirect; do
		: >"$events"
		READ_RC=2 TEST_RUNNING=1 MATCH=1 RECORDED_PORT=53335
		rc=0
		reconcile_core_locked || rc=$?
		[ "$rc" = 1 ]
		[ "$(cat "$events")" = "$(printf 'settings\ndns-port\nsnapshot\nsocket:53335\nintegration')" ]
		: >"$events"
		RECORDED_PORT=53 reconcile_core_locked
		[ "$(cat "$events")" = "$(printf 'settings\ndns-port\ncleanup')" ]
		: >"$events"
		MATCH=0
		reconcile_core_locked
		[ "$(tail -1 "$events")" = cleanup ]
		: >"$events"
		MATCH=1 TEST_RUNNING=0
		reconcile_core_locked
		[ "$(cat "$events")" = "$(printf 'settings\ndns-port\nsnapshot\nsocket:53335\ncleanup')" ]
		: >"$events"
		READ_RC=1 TEST_RUNNING=1
		reconcile_core_locked
		[ "$(cat "$events")" = "$(printf 'settings\ndns-port\ncleanup')" ]
		# A changed YAML port is not yet running after a rejected restart.
		# Only a fresh check of the old port and its original writer can
		# preserve an existing route. No case may apply a new route here.
		(
			load_runtime_dns_port() { dns_port=53336; }
			official_socket_snapshot() {
				record "snapshot:$dns_port"
				OFFICIAL_SOCKET_PIDS="$PIDS"
				[ "$dns_port" = 53336 ] || return "$OLD_RC"
			}
			dns_port_listening() {
				[ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 1 ] &&
					[ "$dns_port:$LISTEN" = 53335:1 ]
			}
			querylog_load_binding() { [ "$1" = 123 ]; }
			wait_for_core_ready() { exit 1; }
			apply_integration_locked() { exit 1; }
			PIDS=' 123' OLD_RC=0 LISTEN=1 MATCH=1 RECORDED_PORT=53335
			: >"$events"
			if reconcile_core_locked; then exit 1; fi
			[ "$(cat "$events")" = "$(printf 'settings\nsnapshot:53336\nsnapshot:53335\nintegration')" ]
			: >"$events"
			if OLD_RC=2 reconcile_core_locked; then exit 1; fi
			[ "$(tail -1 "$events")" = snapshot:53335 ]
			for reason in mismatch ambiguous absent closed changed same invalid missing; do
				(
					: >"$events"
					case "$reason" in
						mismatch) PIDS=' 124' ;;
						ambiguous) PIDS=' 123 124' ;;
						absent) OLD_RC=1 ;;
						closed) LISTEN=0 ;;
						changed) MATCH=0 ;;
						same) RECORDED_PORT=53336 ;;
						invalid) RECORDED_PORT=53 ;;
						missing) RECORDED_PORT='' ;;
					esac
					reconcile_core_locked
					[ "$(tail -1 "$events")" = cleanup ]
					case "$reason" in
						same|invalid|missing) [ "$(grep -c '^snapshot:' "$events")" = 1 ] ;;
					esac
				)
			done
		)
	done
)

# Start/apply readiness remains a short one-second stable-listener check,
# including none mode.  Only the long-lived monitor skips none-mode probes.
: >"$events"
READY_TIMEOUT=120
READY_STABLE_COUNT=3
runtime_settings_match() { record runtime-settings; }
log_error() { record "error:$*"; }
early_core_retry() { return 1; }
sleep() { record "sleep:$*"; }
wait_for_core_ready 53335 none /etc/AdGuardHome
[ "$(grep -c '^sleep:1$' "$events")" = 2 ]
[ "$(grep -c '^runtime-settings$' "$events")" = 3 ]
[ "$(grep -c '^socket$' "$events")" = 3 ]
[ "$(grep -c '^snapshot$' "$events")" = 3 ]

# A procd respawn need not leave a failed listener poll. Check both parts
# of the identity, even with the same address, port and supervisor. The
# real listener check must consume exactly the snapshot for this round.
(
	for name in dns_port_listening official_owns_socket official_owns_ipv4_reachable_socket; do
		eval "$(function_body "$init_file" "$name")"
	done
	OFFICIAL_SOCKET_PIDS=' 80' OFFICIAL_LISTENERS=stale
	QUERYLOG_PROCESS=80:10 QUERYLOG_PROCESS_STATE=S
	official_memory_data_mount_visible() { [ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 1 ] || exit 1; }
	official_socket_snapshot() {
		probes=$((probes + 1))
		OFFICIAL_SOCKET_PIDS=' 41'
		OFFICIAL_LISTENERS=' udp:53335:wildcard tcp:53335:wildcard '
		case "$scenario:$probes" in
			replace:1|replace:2) OFFICIAL_SOCKET_PIDS=' 42' ;;
			overlap:3) OFFICIAL_SOCKET_PIDS=' 41 42' ;;
			crash:3) return 1 ;;
			churn:*) OFFICIAL_SOCKET_PIDS=" $probes" ;;
		esac
		return 0
	}
	querylog_process_identity() {
		[ " $1" = "$OFFICIAL_SOCKET_PIDS" ] || exit 1
		QUERYLOG_PROCESS="$1:20" QUERYLOG_PROCESS_STATE=S
		case "$scenario:$probes" in
			reuse:1|reuse:2) QUERYLOG_PROCESS="$1:19" ;;
			gone:3) return 1 ;;
			T:3|t:3|Z:3|X:3|x:3) QUERYLOG_PROCESS_STATE="$scenario" ;;
		esac
		return 0
	}
	READY_TIMEOUT=6
	for scenario in same replace reuse overlap crash gone T t Z X x churn; do
		: >"$events"
		probes=0 rc=0 OFFICIAL_SOCKET_SNAPSHOT_READY=0
		[ "$scenario" != same ] || OFFICIAL_SOCKET_SNAPSHOT_READY=1
		wait_for_core_ready 53335 dnsmasq-upstream /etc/AdGuardHome || rc=$?
		case "$scenario" in
			same) expected=0:3:2:3 ;;
			replace|reuse) expected=0:5:4:5 ;;
			churn) expected=1:6:6:6 ;;
			*) expected=0:6:5:5 ;;
		esac
		[ "$rc:$probes:$(grep -c '^sleep:1$' "$events"):$(grep -c '^runtime-settings$' "$events")" = "$expected" ] ||
			{ echo "wrong readiness sequence: $scenario" >&2; exit 1; }
		[ "$QUERYLOG_PROCESS:$QUERYLOG_PROCESS_STATE" = 80:10:S ]
		[ "$OFFICIAL_SOCKET_PIDS:$OFFICIAL_LISTENERS" = ' 80:stale' ]
	done
)

# Only a slow first transition gets two early retries. Keep
# the original number of one-second waits, including when the timer is absent.
(
	eval "$(function_body "$init_file" wait_for_core_stopped)"
	eval "$(function_body "$init_file" wait_for_dnsmasq_frontend)"
	early_core_retry() { record "early:$1"; }
	for path in fast second slow never; do
		case "$path" in fast) misses=1;; second) misses=2;; slow) misses=3;; never) misses=100;; esac
		: >"$events"
		short=2
		[ "$misses" != 1 ] || short=1
		READY_TIMEOUT=6
		probes=0
		dns_port_listening() {
			record socket
			probes=$((probes + 1))
			[ "$probes" -gt "$misses" ]
		}
		rc=0
		wait_for_core_ready 53335 none /etc/AdGuardHome || rc=$?
		[ "$(grep -c '^early:' "$events")" = "$short" ]
		[ "$(grep '^early:' "$events" | tail -1)" = "early:$short" ]
		if [ "$path" = never ]; then
			[ "$rc" = 1 ] && [ "$probes" = 8 ] || exit 1
			[ "$(grep -c '^sleep:1$' "$events")" = 6 ]
		else
			[ "$rc" = 0 ]
			[ "$(grep -c '^runtime-settings$' "$events")" = 3 ]
			[ "$(grep -c '^sleep:1$' "$events")" = "$((misses - short + 2))" ]
		fi
		probes=0
		: >"$events"
		dnsmasq_frontend_listening() { probes=$((probes + 1)); [ "$probes" -gt "$misses" ]; }
		rc=0
		wait_for_dnsmasq_frontend cfg1 || rc=$?
		[ "$(grep -c '^early:' "$events")" = "$short" ]
		[ "$(grep '^early:' "$events" | tail -1)" = "early:$short" ]
		if [ "$path" = never ]; then
			[ "$rc" = 1 ] && [ "$probes" = 8 ] || exit 1
			[ "$(grep -c '^sleep:1$' "$events")" = 5 ]
		else
			[ "$rc" = 0 ]
			[ "$(grep -c '^sleep:1$' "$events" || :)" = "$((misses - short))" ]
		fi
		probes=0
		: >"$events"
		official_stopped() { probes=$((probes + 1)); [ "$probes" -gt "$misses" ]; }
		adguard_uid_process_exists() { return 1; }
		rc=0
		wait_for_core_stopped || rc=$?
		[ "$(grep -c '^early:' "$events")" = "$short" ]
		[ "$(grep '^early:' "$events" | tail -1)" = "early:$short" ]
		if [ "$path" = never ]; then
			[ "$rc" = 1 ] && [ "$probes" = 12 ] || exit 1
			[ "$(grep -c '^sleep:1$' "$events")" = 10 ]
		else
			[ "$rc" = 0 ]
			[ "$(grep -c '^sleep:1$' "$events" || :)" = "$((misses - short))" ]
		fi
	done
	# A PID-free procd response does not waive the UID check.
	: >"$events"
	official_stopped() { return 0; }
	adguard_uid_process_exists() { return 0; }
	if wait_for_core_stopped; then exit 1; fi
	[ "$(grep -c '^early:' "$events")" = 2 ]
	[ "$(grep -c '^sleep:1$' "$events")" = 10 ]
)

# A failed listener resets the consecutive-success count without rereading
# settings/YAML. Every successful listener probe still validates its inputs.
(
	: >"$events"
	probes=0
	dns_port_listening() {
		record socket
		probes=$((probes + 1))
		[ "$probes" -ne 2 ]
	}
	wait_for_core_ready 53335 none /etc/AdGuardHome
	[ "$(grep -c '^runtime-settings$' "$events")" = 4 ]
	[ "$(grep -c '^socket$' "$events")" = 5 ]
	[ "$(grep -c '^sleep:1$' "$events")" = 4 ]
	: >"$events"
	probes=0
	dns_port_listening() {
		record socket
		probes=$((probes + 1))
		[ "$probes" -gt 30 ]
	}
	wait_for_core_ready 53335 none /etc/AdGuardHome
	[ "$(grep -c '^runtime-settings$' "$events")" = 3 ]
	[ "$(grep -c '^socket$' "$events")" = 33 ]
	[ "$(grep -c '^sleep:1$' "$events")" = 32 ]
	: >"$events"
	READY_TIMEOUT=3
	dns_port_listening() { record socket; return 1; }
	if wait_for_core_ready 53335 none /etc/AdGuardHome; then
		printf 'an unavailable listener passed readiness\n' >&2
		exit 1
	fi
	! grep -q '^runtime-settings$' "$events" || exit 1
	[ "$(grep -c '^socket$' "$events")" = 3 ]
	[ "$(grep -c '^sleep:1$' "$events")" = 3 ]
	: >"$events"
	checks=0
	runtime_settings_match() {
		[ "$*" = '53335 none /etc/AdGuardHome' ] || return 1
		record runtime-settings
		checks=$((checks + 1))
		[ "$checks" -ne 2 ]
	}
	dns_port_listening() { record socket; }
	if wait_for_core_ready 53335 none /etc/AdGuardHome; then
		printf 'readiness concealed a settings change between rounds\n' >&2
		exit 1
	fi
	[ "$(grep -c '^runtime-settings$' "$events")" = 2 ]
	[ "$(grep -c '^socket$' "$events")" = 2 ]
	[ "$(grep -c '^sleep:1$' "$events")" = 1 ]
)

# Readiness is not authorization to install DNS takeover.  The real apply
# path must freshly reject YAML/core changes after the wait, and must remove
# takeover again if either changes while the resolver reload is in progress.
(
	eval "$(function_body "$init_file" read_settings)"
	eval "$(function_body "$init_file" runtime_settings_match)"
	eval "$(function_body "$init_file" apply_integration_locked)"
	load_settings() {
		[ "$*" = 'light 1' ] || return 1
		record runtime-settings
		service_enabled=1
		redirect_mode=dnsmasq-upstream
		work_dir=/etc/AdGuardHome
	}
	load_runtime_dns_port() { dns_port="$TEST_PORT"; }
	dns_port_listening() { record socket; [ "$TEST_CORE_RUNNING" = 1 ]; }
	set_dnsmasq_upstream() {
		record upstream
		case "$scenario" in
			yaml-during) TEST_PORT=55353 ;;
			core-during) TEST_CORE_RUNNING=0 ;;
		esac
	}
	for scenario in unchanged yaml-before core-before yaml-during core-during; do
		: >"$events"
		TEST_PORT=53335
		TEST_CORE_RUNNING=1
		wait_for_core_ready 53335 dnsmasq-upstream /etc/AdGuardHome
		[ "$(grep -c '^runtime-settings$' "$events")" = 3 ]
		[ "$(grep -c '^socket$' "$events")" = 3 ]
		[ "$(grep -c '^sleep:1$' "$events")" = 2 ]
		: >"$events"
		case "$scenario" in
			yaml-before) TEST_PORT=55353 ;;
			core-before) TEST_CORE_RUNNING=0 ;;
		esac
		if [ "$scenario" = unchanged ]; then
			apply_integration_locked 53335 dnsmasq-upstream /etc/AdGuardHome
			expected='runtime-settings\nsocket\ncleanup\nupstream\nruntime-settings\nsocket'
		else
			if apply_integration_locked 53335 dnsmasq-upstream /etc/AdGuardHome; then
				printf 'DNS takeover accepted changed readiness: %s\n' "$scenario" >&2
				exit 1
			fi
			case "$scenario" in
				yaml-before) expected='runtime-settings\ncleanup' ;;
				core-before) expected='runtime-settings\nsocket\ncleanup' ;;
				yaml-during) expected='runtime-settings\nsocket\ncleanup\nupstream\nruntime-settings\ncleanup' ;;
				core-during) expected='runtime-settings\nsocket\ncleanup\nupstream\nruntime-settings\nsocket\ncleanup' ;;
			esac
		fi
		[ "$(cat "$events")" = "$(printf '%b' "$expected")" ]
	done
)

# The cheap writer hint only avoids stopped-RAM recovery on a normal tick.
# Stale records and a paused writer must still run the conservative probe.
(
	NORMALIZER_RUNTIME_DIR="$test_tmp"
	MEMORY_STATE_FILE="$test_tmp/memory-state"
	: >"$MEMORY_STATE_FILE"
	querylog_recover_stopped() { record stopped; }
	querylog_guard() { record "$1"; }
	reconcile_core_locked() {
		record reconcile
		MONITOR_SETTINGS_READY=1 service_enabled=1 config_file=yaml
		memory_requested=1 MEMORY_ACTIVE=1 memory_writeback_interval=60
		MEMORY_BACKING_WORK_DIR=/work persistent_work_dir=/work
	}
	querylog_process_identity() {
		QUERYLOG_PROCESS=123:456 QUERYLOG_PROCESS_STATE="$procstate"
	}
	for procstate in S T Z stale absent; do
		: >"$events"
		case "$procstate" in
			absent) rm -f "$test_tmp/querylog-runtime" ;;
			stale) echo '123:455|wrong' >"$test_tmp/querylog-runtime" ;;
			*) echo '123:456|valid' >"$test_tmp/querylog-runtime" ;;
		esac
		[ "$(monitor_interval_locked)" = 60 ]
		if [ "$procstate" = S ]; then
			[ "$(cat "$events")" = "$(printf 'reconcile\nbacking')" ]
		else
			[ "$(cat "$events")" = "$(printf 'stopped\nreconcile\nbacking')" ]
		fi
	done
)
# The scheduling result must survive command substitution without relying on
# variable changes escaping run_locked's subshell.  Only an active, matching
# RAM generation gets a nonzero interval, and reconciliation output is private.
(
	TEST_MODE=none
	TEST_ENABLED=1
	TEST_MEMORY_ACTIVE=1
	TEST_MEMORY_REQUESTED=1
	TEST_BACKING=/etc/AdGuardHome
	TEST_INTERVAL=60
	clear_recorded_integration_locked() { printf 'unrelated reconcile output\n'; }
	[ "$(monitor_interval_locked)" = 60 ]
	TEST_MEMORY_ACTIVE=0
	[ "$(monitor_interval_locked)" = 0 ]
	TEST_MEMORY_ACTIVE=1
	TEST_MEMORY_REQUESTED=0
	[ "$(monitor_interval_locked)" = 0 ]
	TEST_MEMORY_REQUESTED=1
	TEST_ENABLED=0
	[ "$(monitor_interval_locked)" = 0 ]
	TEST_ENABLED=1
	TEST_BACKING=/etc/AdGuardHome-old
	[ "$(monitor_interval_locked)" = 0 ]
	TEST_BACKING=/etc/AdGuardHome
	TEST_INTERVAL=0
	[ "$(monitor_interval_locked)" = 0 ]
	load_settings() { return 2; }
	querylog_check_running() { echo checked >"$test_tmp/busy-guard"; }
	[ "$(monitor_interval_locked)" = busy ]
	[ ! -e "$test_tmp/busy-guard" ] # The independent procd instance handles this.
	load_settings() { return 1; }
	[ "$(monitor_interval_locked)" = 0 ]
)

# Drive real monitor control flow with deterministic clock/interval fixtures.
# These test rounds never enter production code as a loop counter or scheduler.
fixture_monitor() {
	function_body "$init_file" monitor |
		sed -e 's/while :; do/while monitor_next_round; do/' \
			-e "s|/proc/uptime|$test_tmp/uptime|g" \
			-e "s|/var/run/luci-app-adguardhome-core/check|$test_tmp/last-attempt|g" \
			-e "s|/etc/luci-app-adguardhome-core/no-auto|$test_tmp/no-auto|g" \
			-e "s|/usr/share/luci-app-adguardhome/core-manager.sh|$test_tmp/core-manager.sh|g"
}
(
	eval "$(fixture_monitor)"
	printf 'echo "$1" >>"%s/checks"\n' "$test_tmp" >"$test_tmp/core-manager.sh"
	date() { echo "$((1000000000 + now))"; }
	ROUND=0
	monitor_next_round() {
		ROUND=$((ROUND + 1))
		case "$ROUND" in
			1) now=179 ;;
			2) now=180 ;;
			3) now=86579; echo '1000000180 ok 1.0.3' >"$test_tmp/last-attempt" ;;
			4) now=86580; touch "$test_tmp/no-auto" ;;
			5) now=86581; rm "$test_tmp/no-auto" ;;
			6) now=86880 ;;
			*) return 1 ;;
		esac
		printf '%s.20 99.50\n' "$now" >"$test_tmp/uptime"
	}
	monitor_timer_open() { :; }
	monitor_terminate() { exit 0; }
	run_locked() { echo 0; }
	monitor_dns_wait() {
		wait
		case "$ROUND" in
			1) [ ! -e "$test_tmp/checks" ] ;;
			2|3|4|5) [ "$(cat "$test_tmp/checks")" = scheduled ] ;;
			6) [ "$(cat "$test_tmp/checks")" = "$(printf 'scheduled\nscheduled')" ] ;;
		esac
	}
	monitor
	# Monitor restarted at hour 23. Only one hour remains before the due check.
	rm "$test_tmp/checks"
	ROUND=0
	monitor_next_round() {
		ROUND=$((ROUND + 1))
		case "$ROUND" in
			1) now=82980 ;;
			2) now=86579 ;;
			3) now=86580 ;;
			*) return 1 ;;
		esac
		printf '%s.20 99.50\n' "$now" >"$test_tmp/uptime"
	}
	monitor_dns_wait() {
		wait
		case "$ROUND" in
			1|2) [ ! -e "$test_tmp/checks" ] ;;
			3) [ "$(cat "$test_tmp/checks")" = scheduled ] ;;
		esac
	}
	monitor
	rm "$test_tmp/last-attempt"
)
rm "$test_tmp/core-manager.sh"
echo 'ok - scheduled core checks use the existing monitor, boot delay and saved opt-out'
events="${test_tmp}/monitor"
(
	MONITOR_INTERVAL=30 MONITOR_TIMER_READY=1 NORMALIZER_RUNTIME_DIR=$test_tmp
	file="$test_tmp/querylog-runtime"
	mkfifo "$file"
	monitor_writer_hint
	[ -z "$MONITOR_HINT" ]
	rm "$file"
	querylog_process_identity "$$"
	writer=$QUERYLOG_PROCESS
	printf '%s|ok\n' "$writer" >"$file"
	monitor_writer_hint
	[ "$MONITOR_HINT" = "$writer" ]
	calls=0
	monitor_wait() {
		[ "$1" = 2 ]
		calls=$((calls + 1))
		if [ "$calls" = 3 ]; then printf '%s:0|stale\n' "$$" >"$file"; fi
	}
	monitor_dns_wait
	[ "$calls" = 3 ] && [ -z "$MONITOR_HINT" ] || exit 1
	monitor_dns_wait
	[ "$calls" = 18 ]
	monitor_wait() { record "timer:$1"; MONITOR_TIMER_READY=0; }
	monitor_dns_wait
	[ "$(cat "$events")" = "$(printf 'timer:2\ntimer:28')" ]
	rm "$file" "$events"
)
(
	ROUND=0
	MONITOR_INTERVAL=30
	# Only bound the otherwise-infinite loop; all production scheduling branches
	# and the real lock-result wrapper are executed unchanged.
	eval "$(fixture_monitor)"
	eval "$(function_body "$init_file" monitor_dns_wait | sed "s|/var/lock/passwall|$test_tmp/passwall|g")"
	: >"$test_tmp/passwall.lock"
	: >"$test_tmp/passwall2.lock"
	monitor_next_round() {
		ROUND=$((ROUND + 1))
		[ "$ROUND" -le 16 ]
	}
	monitor_terminate() { exit 0; }
	querylog_check_running() { record "guard:$ROUND"; }
	reconcile_core_locked() {
		record "reconcile:$ROUND"
		case "$ROUND" in 6|7) PW_DNS_DEFERRED=4 ;; 8|14) PW_DNS_DEFERRED=5 ;; esac
		MONITOR_SETTINGS_READY=1
		service_enabled=1
		memory_requested=1
		MEMORY_ACTIVE=1
		MEMORY_BACKING_WORK_DIR=/etc/AdGuardHome
		persistent_work_dir=/etc/AdGuardHome
		memory_writeback_interval=1
		case "$ROUND" in
			1) MEMORY_ACTIVE=0; memory_writeback_interval=60 ;;
			2) service_enabled=0; memory_writeback_interval=60 ;;
			5) memory_writeback_interval=0 ;;
			13|15) memory_writeback_interval=60 ;;
			14) MONITOR_SETTINGS_BUSY=1; MONITOR_SETTINGS_READY=0 ;;
			9) record dns-reconcile-failed; return 1 ;;
			16) MONITOR_SETTINGS_READY=0; record settings-failed; return 1 ;;
		esac
	}
	run_locked() {
		case "$1" in
			monitor_interval_locked) "$1" ;;
			memory_writeback_locked_command)
				[ -z "$2" ] && [ "$3" = "$interval" ] || exit 1
				record "writeback:$ROUND"
				case "$ROUND" in
					8) printf '1,2:3\n'; return 1 ;;
					10) [ -z "$4" ] || exit 1; printf '4,5:6\n' ;;
					12) [ "$4" = 4,5:6 ] || exit 1; return 2 ;;
					*) [ -z "$4" ] || exit 1 ;;
				esac
				;;
			*) exit 1 ;;
		esac
	}
	uci() {
		record unexpected-uci
		return 1
	}
	normalize_memory_writeback_interval() {
		record unexpected-normalization
		return 1
	}
	monotonic_seconds() {
		local previous=0
		previous="$(grep -c "^clock:${ROUND}$" "$events" || true)"
		record "clock:$ROUND"
		case "$ROUND:$previous" in
			3:0) printf '100\n' ;; 4:0) printf '159\n' ;;
			6:0) printf '200\n' ;; 7:0) printf '259\n' ;;
			8:0) printf '260\n' ;; 8:1) printf '265\n' ;;
			9:0) printf '324\n' ;; 10:0) printf '325\n' ;;
			10:1) printf '330\n' ;; 11:0) printf '389\n' ;;
			12:0) printf '390\n' ;; 12:1) printf '395\n' ;;
			13:0) printf '400\n' ;; 14:0) printf '3999\n' ;;
			15:0) printf '4000\n' ;; 15:1) printf '4005\n' ;;
			*) record unexpected-clock; return 1 ;;
		esac
	}
	monitor_timer_open() { :; }
	monitor_wait() {
		case "$ROUND" in
			6|7|8|14) [ "$*" = 1 ] || exit 1 ;;
			*) [ "$*" = 30 ] || exit 1 ;;
		esac
		record "state:${ROUND}:${next_writeback}:${last_interval}"
	}
	monitor
)
[ "$(grep -c '^reconcile:' "$events")" = 16 ]
[ "$(grep -c '^clock:' "$events")" = 15 ]
! grep -q '^guard:' "$events" || exit 1
grep -qx 'state:14:4000:60' "$events"
if grep -Eq '^clock:(1|2|5|14|16)$|^unexpected-(clock|uci|normalization)$' "$events"; then
	printf 'inactive write-back still reads the clock/UCI or scheduling leaked\n' >&2
	exit 1
fi
[ "$(grep '^writeback:' "$events")" = "$(printf 'writeback:8\nwriteback:10\nwriteback:12\nwriteback:15')" ]
for expected in state:3:160:1 state:5:0:0 state:6:260:1 state:8:325:1 state:9:325:1 \
	state:10:390:1 state:12:455:1 state:13:4000:60 state:15:7605:60 state:16:0:0; do
	grep -qx "$expected" "$events"
done
grep -q 'retrying in 60 seconds' "$events"
grep -qx dns-reconcile-failed "$events"
grep -qx settings-failed "$events"

# A due write and the subsequent poll both meet a lock holder. Neither
# attempt started. Retry after unlock without shifting the deadline.
(
	eval "$(fixture_monitor)"
	ROUND=0
	monitor_next_round() { ROUND=$((ROUND + 1)); [ "$ROUND" -le 4 ]; }
	monitor_timer_open() { :; }
	monitor_terminate() { exit 0; }
	monotonic_seconds() { if [ "$ROUND" = 1 ]; then echo 100; else echo 160; fi; }
	run_locked() {
		case "$1:$ROUND" in
			monitor_interval_locked:3|memory_writeback_locked_command:2) return 75 ;;
			monitor_interval_locked:*) echo 1 ;;
			memory_writeback_locked_command:4) record caught-up ;;
			*) record unexpected; return 1 ;;
		esac
	}
	monitor_dns_wait() {
		case "$ROUND:$1:$next_writeback" in
			1::160|2:6:160|3:6:160|4::220) ;;
			*) exit 1 ;;
		esac
	}
	monitor
)
grep -qx caught-up "$events"
printf 'ok - live lock-result scheduling, inactive RAM bypass and unchanged retry timing\n'

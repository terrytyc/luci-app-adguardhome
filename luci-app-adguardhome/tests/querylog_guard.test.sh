#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
init="$script_dir/../root/etc/init.d/AdGuardHome"
eval "$(init_source "$init")"
fixture="$(mktemp -d /tmp/agh-querylog-deadline.XXXXXX)"
trap 'rm -rf "$fixture"' EXIT
export fixture
INTEGRATION_LOCK="$fixture/integration.lock"
MEMORY_BACKING_WORK_DIR="$fixture/work"
MEMORY_WORK_DIR="$fixture/ram/work"
MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
mkdir -p "$MEMORY_BACKING_WORK_DIR/data" "$MEMORY_DATA_DIR"
init_source "$init" >"$fixture/init"
awk -f "$script_dir/../scripts/querylog-monitor.awk" "$fixture/init" >"$fixture/monitor"
busybox ash -n "$fixture/monitor"
printf 'QUERYLOG_MONITOR_BYTES %s\n' "$(wc -c <"$fixture/monitor")"
# Keep the resident entry point independent of the full lifecycle code.
if grep -Eq '^(start_service|stop_service|run_locked_body)\(\)' "$fixture/monitor"; then
	printf 'unexpected lifecycle code in the query log monitor\n' >&2
	exit 1
fi
for name in querylog_guard querylog_check_running querylog_monitor querylog_writer_current official_core_pids; do
	[ "$(function_body "$fixture/monitor" "$name")" = "$(function_body "$init" "$name")" ]
done
if sed '/^official_core_pids() {/d' "$fixture/init" |
	awk -f "$script_dir/../scripts/querylog-monitor.awk" >/dev/null; then
	exit 1
fi

# Keep real lock ownership, session creation, signalling and result pipes.
# Substitute only the account/ucode boundary and shorten the test deadline.
cat >"$fixture/probe" <<'SH'
#!/bin/sh
set -eu
[ "$1:$2:$3:$4:$5:$6:$7:$8:$9" = '-S:-c:853:853:-n:AGHQueryLog:-x:/usr/bin/ucode:--:/usr/share/luci-app-adguardhome/querylog.uc' ]
shift 9
for fd in /proc/self/fd/[0-9]*; do
	for file in integration.lock control.lock; do
		if [ "$fd" -ef "$fixture/$file" ]; then exit 97; fi
	done
done
# The calling transaction must still hold both locks throughout the check.
for file in integration.lock control.lock; do
	if /usr/bin/flock -n "$fixture/$file" /bin/true; then exit 98; fi
done
case "$PROBE" in
	success) [ "$1" != save ] || printf '. 2\n' ;;
	paths) [ "$AGH_QUERYLOG_DATA" = "$expected_data" ] ;;
	live)
		[ "$1" = live ]
		if [ "$#" = 3 ]; then
			printf '%s/work|proof\n' "$fixture"
		else
			[ "$4" = "$fixture/work|proof" ]
			printf 'verified\n' >"$fixture/authorized"
		fi
		;;
	failed) printf 'partial 2\n'; exit 7 ;;
	stalled)
		printf 'partial 2\n'
		trap '' TERM
		sleep 15 &
		printf '%s %s\n' "$$" "$!" >"$fixture/pids"
		wait "$!"
		;;
esac
SH
chmod 0700 "$fixture/probe"
eval "$(function_body "$init" querylog_guard |
	sed -e "s@/sbin/start-stop-daemon@$fixture/probe@g" -e 's/sleep 8$/sleep 1/' \
		-e 's/-t 8 ignored/-t 1 ignored/' \
		-e 's@/usr/bin/setsid /bin/sh@/usr/bin/setsid busybox ash@g')"
mktemp() { return 1; }
log_error() { printf '%s\n' "$*" >>"$fixture/log"; }
reconcile_core_locked() {
	MONITOR_SETTINGS_READY=1 service_enabled=1 memory_requested=1 MEMORY_ACTIVE=1
	persistent_work_dir="$MEMORY_BACKING_WORK_DIR" memory_writeback_interval=37
	config_file="$persistent_work_dir/AdGuardHome.yaml"
}
assert_released() {
	/usr/bin/flock -n "$INTEGRATION_LOCK" /bin/true
	[ /proc/self/fd/187 -ef "$fixture/control.lock" ]
	if /usr/bin/flock -n "$fixture/control.lock" /bin/true; then exit 1; fi
}
assert_stopped() {
	[ -s "$fixture/pids" ]
	read -r leader descendant <"$fixture/pids"
	rm "$fixture/pids"
	for pid in "$leader" "$descendant"; do
		for attempt in 1 2 3 4 5; do
			[ -r "/proc/$pid/stat" ] || break
			grep -q ') Z ' "/proc/$pid/stat" 2>/dev/null && break
			[ "$attempt" != 5 ] || exit 1
			sleep 1
		done
	done
}
exec 187>"$fixture/control.lock"
/usr/bin/flock -x 187
export PROBE=success
[ "$(run_locked querylog_guard save /work /backing)" = '. 2' ]
assert_released
(
	export PROBE=paths expected_data="$MEMORY_DATA_DIR"
	MEMORY_ACTIVE=1
	for mode in inspect record respawn stopped save backing ram; do
		run_locked querylog_guard "$mode" "$MEMORY_BACKING_WORK_DIR" "$MEMORY_BACKING_WORK_DIR/data"
	done
	# The independent monitor follows the running command even before
	# any UCI state has been loaded or after a requested mode change.
	MEMORY_ACTIVE=0
	QUERYLOG_RUNTIME_DATA="$MEMORY_DATA_DIR" run_locked querylog_guard live "$MEMORY_BACKING_WORK_DIR" "$$"
	expected_data="$MEMORY_BACKING_WORK_DIR/data"
	for mode in inspect record respawn disk; do
		run_locked querylog_guard "$mode" "$MEMORY_BACKING_WORK_DIR"
	done
)
# Redirected callers give BusyBox ash additional saved descriptors.
run_locked querylog_guard save /work /backing >"$fixture/decision" 2>&1
[ "$(cat "$fixture/decision")" = '. 2' ]
assert_released
PROBE=live
if run_locked querylog_guard live /work 99999999; then exit 1; fi
[ ! -e "$fixture/authorized" ]
run_locked querylog_guard live /work "$$"
[ "$(cat "$fixture/authorized")" = verified ]
assert_released
PROBE=failed
rc=0
decision="$(run_locked querylog_guard save /work /backing)" || rc=$?
[ "$rc" = 7 ] && [ -z "$decision" ] || exit 1
assert_released
# The read-only probes stream directly. A partial reply must not turn a
# failing or timed-out probe into a successful binding or respawn decision.
for mode in inspect record respawn; do
	rc=0
	decision="$(run_locked querylog_guard "$mode" /work 42)" || rc=$?
	[ "$rc" = 7 ] || exit 1
	assert_released
done
PROBE=stalled
rc=0
decision="$(run_locked querylog_guard record /work)" || rc=$?
[ "$rc" = 124 ] || exit 1
assert_stopped
assert_released
(
	NORMALIZER_RUNTIME_DIR="$fixture/timers"
	mkdir -m 700 "$NORMALIZER_RUNTIME_DIR"
	monitor_timer_open
	rc=0
	run_locked querylog_guard backing /work /backing || rc=$?
	[ "$rc" = 124 ] && [ -p /proc/self/fd/185 ] || exit 1
	assert_stopped
	assert_released
)
rc=0
decision="$(run_locked querylog_guard save /work /backing)" || rc=$?
[ "$rc" = 124 ] && [ -z "$decision" ] || exit 1
assert_stopped
assert_released
if run_locked querylog_before_writeback "$MEMORY_DATA_DIR" \
	"$MEMORY_BACKING_WORK_DIR/data" "$fixture/plan"; then
	exit 1
fi
assert_stopped
assert_released
# A timed-out pressure check does not drop the monitor's write-back deadline.
[ "$(run_locked monitor_interval_locked)" = 37 ]
assert_stopped
assert_released
PROBE=success
[ "$(run_locked monitor_interval_locked)" = 37 ]
[ "$(run_locked querylog_guard save /work /backing)" = '. 2' ]
assert_released
exec 187>&-
# A stopped write-back needs two simultaneously open markers. Only a real
# ENOSPC on the second one can consume the spare. Preserve other files.
(
	NORMALIZER_RUNTIME_DIR="$fixture/normalizer"
	mkdir -m 0700 "$NORMALIZER_RUNTIME_DIR"
	slot="$NORMALIZER_RUNTIME_DIR/querylog-spare"
	if [ "$(id -u)" = 0 ]; then
		querylog_reserve_slot
		root_private_file "$slot" && [ ! -s "$slot" ]
		querylog_reserve_slot
		mktemp() {
			if [ ! -e "$fixture/first" ]; then
				: >"$fixture/first"
				echo "$fixture/first"
			elif [ -e "$slot" ]; then
				echo "$failure" >&2
				return 1
			else
				: >"$fixture/second"
				echo "$fixture/second"
			fi
		}
		failure='Permission denied'
		if querylog_tmp_ready pair; then exit 1; fi
		[ -f "$slot" ] && [ ! -e "$fixture/first" ]
		failure='No space left on device'
		querylog_tmp_ready pair
		[ ! -e "$slot" ] && [ ! -e "$fixture/first" ] && [ ! -e "$fixture/second" ]
		querylog_reserve_slot
		printf 'foreign\n' >"$slot"
		if querylog_release_slot; then exit 1; fi
		[ "$(cat "$slot")" = foreign ]
		rm "$slot"
		ln -s "$fixture/work" "$slot"
		if querylog_reserve_slot || querylog_release_slot; then exit 1; fi
		[ -L "$slot" ]
		rm "$slot"
		querylog_reserve_slot
		querylog_release_slot
		[ ! -e "$slot" ]
	fi
)
# No full scan or stop until the running instance has had an opportunity
# to reclaim its log. A failed allocation must preserve the active core.
(
	MEMORY_STATE_FILE="$fixture/state"
	: >"$MEMORY_STATE_FILE"
	events="$fixture/stop-events"
	querylog_check_running() { echo "$1" >>"$events"; }
	querylog_recover_stopped() { echo "stopped-$1" >>"$events"; }
	querylog_tmp_ready() { echo "allocation-${1:-first}" >>"$events"; [ "$full" = 0 ]; }
	load_settings() { echo settings >>"$events"; MEMORY_ACTIVE=1; }
	clear_recorded_integration_locked() { :; }
	memory_verify_running_mount() { :; }
	memory_paths_verified() { :; }
	OFFICIAL_SERVICE=stop_fixture_core
	stop_fixture_core() { echo "$1" >>"$events"; }
	wait_for_core_stopped() { :; }
	memory_deactivate_locked() { echo saved >>"$events"; }
	querylog_release_slot() { echo released >>"$events"; }
	full=1
	if stop_wrapper_locked 1; then exit 1; fi
	[ "$(cat "$events")" = "$(printf 'live\nstopped-emergency\nallocation-first')" ]
	: >"$events"
	full=0
	stop_wrapper_locked 1
	[ "$(cat "$events")" = "$(printf 'live\nstopped-emergency\nallocation-first\nsettings\nstop\nstopped-emergency\nallocation-pair\nsaved\nreleased')" ]
)
# Even with the integration lock held indefinitely, pressure relief must
# reach the running service and close its own inherited rc.common lock.
(
	exec 1000>"$fixture/rc.lock"
	/usr/bin/flock -x 1000
	exec 188>"$INTEGRATION_LOCK"
	/usr/bin/flock -x 188
	run_locked() { exit 93; }
	querylog_check_running() {
		[ "$1" = live ] || exit 94
		/usr/bin/flock -n "$fixture/rc.lock" /bin/true || exit 95
		echo live >"$fixture/live"
		exit 0
	}
	querylog_monitor
)
[ "$(cat "$fixture/live")" = live ]
# Emergency cleanup must fail closed with unavailable service state, a
# remaining writer or unverified mounts. No temporary marker is available.
(
	MEMORY_RUNTIME_DIR="$fixture"
	MEMORY_STATE_FILE="$fixture/state"
	: >"$MEMORY_STATE_FILE"
	pidof() { echo "$$"; }
	df() {
		case "$scenario" in
			available) echo 'tmpfs 32768 0 32768 0% /tmp' ;;
			df-failure) return 1 ;;
			*) echo 'tmpfs 32768 32768 0 100% /tmp' ;;
		esac
	}
	ubus() {
		case "$scenario" in
			ubus-failure) echo '{}'; return 1 ;;
			malformed) echo invalid ;;
			running|stopped) echo instances ;;
			*) echo '{}' ;;
		esac
	}
	jsonfilter() {
		[ "$2" = instances ] || return 1
		case "$4" in
			'@.aghmanager.instances') echo instance ;;
			'@.aghmanager.instances[*].running')
				if [ "$scenario" = stopped ]; then echo false; else echo true; fi ;;
			*) return 1 ;;
		esac
	}
	memory_state_load() {
		[ "$1" = light ] && [ "$scenario" != invalid-state ] || return 2
		MEMORY_STATE_PERSISTENT_WORK_DIR="$fixture/work"
	}
	validate_work_dir_mount_dependency() { [ "$scenario" != unmounted ]; }
	adguard_uid_process_exists() { [ "$scenario" = uid ]; }
	querylog_guard() { printf '%s\n' "$*" >>"$fixture/recover"; }
	for scenario in available df-failure uid ubus-failure malformed running invalid-state unmounted; do
		querylog_recover_stopped
		[ ! -e "$fixture/recover" ]
	done
	scenario=absent
	: >"$fixture/mount-mismatch"
	querylog_recover_stopped
	[ ! -e "$fixture/recover" ]
	rm "$fixture/mount-mismatch"
	for scenario in absent stopped; do
		querylog_recover_stopped
		[ "$(cat "$fixture/recover")" = "stopped $fixture/work" ]
		rm "$fixture/recover"
	done
)
(
	NORMALIZER_RUNTIME_DIR="$fixture/runtime-writer"
	mkdir -m 0700 "$NORMALIZER_RUNTIME_DIR"
	record="$NORMALIZER_RUNTIME_DIR/querylog-runtime"
	umask 077
	root_private_directory() { [ -d "$1" ]; }
	root_private_file() { [ -f "$1" ]; }
	querylog_process_identity "$$"
	printf '%s|bound\nyaml-revision|baseline\n' "$QUERYLOG_PROCESS" >"$record"
	querylog_writer_current
	querylog_load_binding "$$"
	[ "$AGH_QUERYLOG_BINDING" = bound ]
	printf '%s:0|bound\nyaml-revision|baseline\n' "$$" >"$record"
	official_running() { return 0; }
	if querylog_writer_current || querylog_load_binding "$$" || querylog_load_binding; then exit 1; fi
	official_running() { return 1; }
	if querylog_load_binding "$$"; then exit 1; fi
	querylog_load_binding
	[ "$AGH_QUERYLOG_STOPPED_YAML" = yaml-revision ]
)
# procd launches the new monitor before the new writer. Exercise an entire
# tick, including pause and heartbeat publication, with the prior RAM record.
(
	NORMALIZER_RUNTIME_DIR="$fixture/restart"
	mkdir -m 0700 "$NORMALIZER_RUNTIME_DIR"
	umask 077
	writer_file="$NORMALIZER_RUNTIME_DIR/querylog-runtime"
	pause_file="$NORMALIZER_RUNTIME_DIR/querylog-paused"
	tick_file="$NORMALIZER_RUNTIME_DIR/querylog-tick"
	alerts="$fixture/restart-log"
	monitor_timer_open() { return 1; }
	monitor_wait() { [ "$1" = 15 ] || exit 90; exit 0; }
	root_private_directory() { [ -d "$1" ]; }
	root_private_file() { [ -f "$1" ]; }
	log_error() { printf '%s\n' "$*" >>"$alerts"; }
	querylog_guard() { exit 91; }
	ubus() {
		case "$scenario" in
			absent) echo '{}' ;;
			empty) echo '{"aghmanager":{"instances":{}}}' ;;
			stopped) echo '{"aghmanager":{"instances":{"core":{"running":false}}}}' ;;
			malformed) echo invalid ;;
			down) echo '{}'; return 1 ;;
			rebound) printf '100:1|new\n' >"$writer_file"; return 1 ;;
		esac
	}
	uci_root="${ADGUARDHOME_TEST_UCI_ROOT:-}"
	jsonfilter() {
		if [ -n "$uci_root" ]; then
			"$uci_root/lib/ld-musl-x86_64.so.1" --library-path "$uci_root/lib:$uci_root/usr/lib" \
				"$uci_root/usr/bin/jsonfilter" "$@"
		else
			[ "$scenario" = stopped ] && [ "$2" = '@.aghmanager.instances[*].running' ] || return 1
			echo false
		fi
	}
	printf '99999999:1|old\nrevision|baseline\n' >"$writer_file"
	cp "$writer_file" "$fixture/original"
	for scenario in absent empty stopped; do
		(querylog_monitor)
		[ -s "$tick_file" ] && [ ! -e "$pause_file" ] && [ ! -e "$alerts" ] || exit 1
		cmp "$writer_file" "$fixture/original"
		# The monitor exception must never authorize a direct cleanup.
		if querylog_check_running live; then exit 1; fi
	done
	: >"$pause_file"
	(querylog_monitor)
	[ -e "$pause_file" ] && [ ! -e "$alerts" ] || exit 1
	rm "$pause_file"
	scenario=rebound
	(querylog_monitor)
	[ ! -e "$pause_file" ] && [ ! -e "$alerts" ] || exit 1
	# A rebind between supervisor lookup and the live record read must
	# not attribute the old supervisor's mismatch to the new writer.
	(
		CORE_BINARY=/usr/libexec/agh-manager/AdGuardHome
		ubus() { echo snapshot; }
		jsonfilter() { printf '101\n%s\n--config\n%s/AdGuardHome.yaml\n--work-dir\n%s\n' "$CORE_BINARY" "$fixture/work" "$MEMORY_WORK_DIR"; }
		validate_managed_work_dir_namespace() { :; }
		validate_work_dir_mount_dependency() { :; }
		querylog_live_record() {
			querylog_process_identity "$$"
			printf '%s|replacement\n' "$QUERYLOG_PROCESS" >"$writer_file"
			cat "$writer_file"
		}
		pid_is_supervised_descendant() { return 1; }
		querylog_monitor
	)
	grep -q '|replacement$' "$writer_file"
	[ ! -e "$pause_file" ] && [ ! -e "$alerts" ] || exit 1
	querylog_process_identity "$$"
	printf '%s|bound\n' "$QUERYLOG_PROCESS" >"$writer_file"
	for scenario in absent down malformed; do
		(querylog_monitor)
		[ -e "$pause_file" ]
		case "$scenario" in
			absent) grep -q 'process is unverified' "$alerts" ;;
			down) grep -q 'procd lookup' "$alerts" ;;
			malformed) grep -q 'procd response' "$alerts" ;;
		esac
		rm "$pause_file" "$alerts"
	done
	# Only the first unverified binding inside a coordinator transaction
	# can defer its warning. Keep protection paused and cap the grace.
	(
		INTEGRATION_LOCK="$fixture/held"
		exec 8>"$INTEGRATION_LOCK"
		flock -x 8
		querylog_check_running() { return 3; }
		monitor_wait() {
			[ -e "$pause_file" ] || exit 92
			case "$1" in
				5) [ ! -e "$alerts" ] || exit 93 ;;
				15) grep -q 'process is unverified' "$alerts" && exit 0; exit 94 ;;
				*) exit 95 ;;
			esac
		}
		querylog_monitor
	)
	rm "$pause_file" "$alerts"
	querylog_check_running() { QUERYLOG_CHECK_STAGE="space probe"; return 124; }
	(querylog_monitor)
	[ -e "$pause_file" ]
	grep -q 'timed out' "$alerts"
	querylog_check_running() { return 0; }
	(querylog_monitor)
	[ ! -e "$pause_file" ]
)
printf 'ok - no-file query log deadline, lock isolation and monitor recovery\n'

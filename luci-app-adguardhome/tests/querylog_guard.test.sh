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
MEMORY_BACKING_DATA_MOUNT="$fixture/backing"
mkdir "$MEMORY_BACKING_WORK_DIR" "$MEMORY_BACKING_DATA_MOUNT"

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
	sed -e "s@/sbin/start-stop-daemon@$fixture/probe@g" -e 's/sleep 8$/sleep 1/')"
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
PROBE=failed
rc=0
decision="$(run_locked querylog_guard save /work /backing)" || rc=$?
[ "$rc" = 7 ] && [ -z "$decision" ] || exit 1
assert_released
PROBE=stalled
rc=0
decision="$(run_locked querylog_guard save /work /backing)" || rc=$?
[ "$rc" = 124 ] && [ -z "$decision" ] || exit 1
assert_stopped
assert_released
if run_locked querylog_before_writeback "$MEMORY_BACKING_WORK_DIR/data" \
	"$MEMORY_BACKING_DATA_MOUNT" "$fixture/plan"; then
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
printf 'ok - no-file query log deadline, lock isolation and monitor recovery\n'

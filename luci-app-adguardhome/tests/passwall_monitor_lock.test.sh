#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
if ! (eval 'exec 199<&0 && exec 199<&-') 2>/dev/null; then exec busybox ash "$0" "$@"; fi
set -eu
here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
box="$(mktemp -d /tmp/agh-monitor-lock.XXXXXX)"
trap 'rm -rf "$box"' EXIT HUP INT TERM
. "$here/lib/function-body.sh"
init_source "$here/../root/etc/init.d/AdGuardHome" |
	sed "s|/var/lock/|$box/|g" >"$box/init"
for name in run_locked run_locked_body finish_dns_handoff open_integration_lock_descriptor monitor_interval_locked monitor_dns_wait \
	reconcile_core_locked integration_matches_desired dnsmasq_live_repair_allowed dnsmasq_integration_matches \
	dnsmasq_repair_lock dnsmasq_recover_registered clear_recorded_integration_locked clear_managed_dnsmasq_upstream passwall_dns_idle; do
	eval "$(function_body "$box/init" "$name")"
done

# Real advisory locks and subshell boundaries. Stop before any DNS edits.
action=monitor INTEGRATION_LOCK="$box/integration" NORMALIZER_RUNTIME_DIR="$box"
UCI_CONFIG_DIRECTORY="$box" PLUGIN_CONFIG=aghmanager PLUGIN_SECTION=luci
MANAGED_DNSMASQ_UPSTREAM=port MANAGED_DNSMASQ_OWNER=owner
FIREWALL_SECTION=agh FIREWALL_OWNER_OPTION=name FIREWALL_OWNER_VALUE=ours
DNSMASQ_SECTION=cfg0 DNSMASQ_UCI=dhcp.cfg0 DNSMASQ_OWNER_OPTION=owner
installation_complete() { :; }
load_settings() {
	[ "$mode" != busy ] || return 2
	MONITOR_SETTINGS_READY=1 service_enabled=1 memory_requested=1 MEMORY_ACTIVE=1
	MEMORY_BACKING_WORK_DIR="$box" persistent_work_dir="$box" memory_writeback_interval=13
	config_file="" redirect_mode=dnsmasq-upstream dns_port=53335
}
load_runtime_dns_port() { :; }
official_socket_snapshot() { [ "$mode" != withdraw ]; }
dns_port_listening() { :; }
core_respawn_pending() { return 1; }
pending_dns_running() { return 1; }
memory_read_committed_active() { return 1; }
log_error() { :; }
uci() { case "$3" in *.port) echo 53335 ;; *.owner) echo token ;; *) return 1 ;; esac; }
uci_guard_config_file_valid() { :; }
uci_guard_no_delta() { :; }
uci_config_revision() { echo revision; }
uci_revision_matches() { [ "$*" = 'dhcp revision' ]; }
load_dnsmasq_section() { :; }
config_get() { case "$1" in noresolv) noresolv=1 ;; current_owner) current_owner=token ;; scalar) scalar=127.0.0.1#53335 ;; esac; }
config_list_foreach() { [ "$mode" = scalar ] || EXPECTED_UPSTREAM_COUNT=1; }
ubus() { if [ "$mode" = crash ]; then echo '{"running":false}'; else echo '{}'; fi; }
jsonfilter() {
	cat >/dev/null
	case "$2" in
		*.running) echo false ;; *.respawn) return 1 ;;
		*.command*) echo /usr/sbin/dnsmasq ;; *.exit_code) echo 1 ;;
	esac
}
passwall_shared_dns() { PW_CONF_DIR=dir; }
dnsmasq_generated_matches() { return 1; }
dnsmasq_frontend_listening() { :; }
is_valid_port() { echo withdraw >"$box/reached"; return 1; }
dnsmasq_retry_allowed() { echo "$1" >"$box/reached"; return 1; }
wait_for_core_ready() { echo unexpected >"$box/reapply"; return 1; }

MONITOR_INTERVAL=1 MONITOR_TIMER_READY=0 MONITOR_HINT=""
monitor_wait() { echo "$1" >>"$box/waits"; }
for app in passwall passwall2; do
	code=4; [ "$app" != passwall2 ] || code=5
	exec 7>"$box/$app.lock"
	for mode in withdraw busy crash shared scalar; do
		value=13 path=withdraw
		case "$mode" in
			busy) value=busy ;;
			crash) path=dnsmasq-retries ;;
			shared|scalar) path=dnsmasq-shared-retries ;;
		esac
		rm -f "$box/reached"
		flock -x 7
		result="$(run_locked monitor_interval_locked)"
		[ "$result" = "$code $value" ] && [ ! -e "$box/reached" ] ||
			{ echo "$app/$mode held [$result]" >&2; exit 1; }
		flock -u 7
		result="$(run_locked monitor_interval_locked)"
		[ "$result" = "$value" ] && [ "$(cat "$box/reached")" = "$path" ] && [ ! -e "$box/reapply" ] ||
			{ echo "$app/$mode released [$result]" >&2; exit 1; }
	done
	# A timeout must not sleep for a second interval. A released lock
	# must promptly resume with one debounce, without holding the lock.
	: >"$box/waits"
	flock -x 7
	monitor_dns_wait "$code"
	[ ! -s "$box/waits" ] && [ -z "$MONITOR_SLEEP_PID" ] || exit 1
	flock -u 7
	monitor_dns_wait "$code"
	[ "$(cat "$box/waits")" = 1 ] && [ -z "$MONITOR_SLEEP_PID" ] || exit 1
	flock -n -x 7
	exec 7>&-
done
echo 'ok - PassWall locks preserve withdrawal, staged RAM state and both dnsmasq repair paths'

# A concurrent dnsmasq action, and a failed lock open, must both defer
# repair without consuming the retry budget or falling through to takeover.
for mode in crash shared scalar; do
	rm -f "$box/reached"
	exec 8>"$box/procd_dnsmasq.lock"
	flock -x 8
	[ "$(run_locked monitor_interval_locked)" = 13 ] &&
		[ ! -e "$box/reached" ] && [ ! -e "$box/reapply" ] || exit 1
	exec 8>&-
	rm "$box/procd_dnsmasq.lock"
	mkdir "$box/procd_dnsmasq.lock"
	[ "$(run_locked monitor_interval_locked 2>/dev/null)" = 13 ] &&
		[ ! -e "$box/reached" ] && [ ! -e "$box/reapply" ] || exit 1
	rmdir "$box/procd_dnsmasq.lock"
done
echo 'ok - an unavailable dnsmasq lock defers automatic repair'

# Force Apply deletes the current procd instance under this lock. Neither
# monitor command may queue a job which could outlive that instance.
exec 7>"$INTEGRATION_LOCK"
flock -x 7
# A regression must fail the test instead of hanging the entire runner.
(sleep 2; flock -u 7) &
release=$!
for job in monitor_interval_locked memory_writeback_locked_command; do
	rc=0
	run_locked "$job" || rc=$?
	[ "$rc" = 75 ] || exit 1
done
wait "$release"
exec 7>&-
mode=shared
[ "$(run_locked monitor_interval_locked)" = 13 ]
echo 'ok - monitor cannot block its own replacement behind an integration lock'

# A real crash must not hold the coordinator lock during procd backoff.
# Recheck the current owner on the second round, without infinite deferral.
(
	mode=withdraw
	rm -f "$box/reached"
	core_respawn_pending() { return 0; }
	sleep() { exit 99; }
	[ "$(run_locked monitor_interval_locked)" = respawn ] && [ ! -f "$box/reached" ] || exit 1
	flock -n -x 7 7>"$INTEGRATION_LOCK"
	[ "$(run_locked monitor_interval_locked retried)" = 13 ] &&
		[ "$(cat "$box/reached")" = withdraw ] || exit 1
)
echo 'ok - procd respawn releases the integration lock before waiting'

(
	monitor_timer_open() { :; }
	stop_wrapper_locked() { :; }
	orchestrate_core_locked() { PW_DNS_NEW=53335; }
	notify_passwall() { echo "${1:-event}" >>"$box/dispatch"; }
	echo '53335 0' >"$box/passwall-pending"
	AGH_CORE_TRANSACTION=1 run_locked stop_wrapper_locked
	[ ! -e "$box/dispatch" ]
	AGH_CORE_TRANSACTION=1 run_locked orchestrate_core_locked
	run_locked stop_wrapper_locked
	[ "$(cat "$box/dispatch")" = "$(printf 'event\nretry')" ]
)
echo 'ok - internal stops keep the switch grace period without suppressing new events or manual retries'

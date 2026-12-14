#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"
# Give the process used for /proc checks real, distinct --config and
# --work-dir arguments. Only the outer shell owns the temporary directory.
if [ "$#" = 0 ]; then
	test_tmp="$(mktemp -d)"
	trap 'rm -rf "$test_tmp"' EXIT
	busybox ash "$0" --config "$test_tmp/A/AdGuardHome.yaml" --work-dir "$test_tmp/runtime/work"
	exit
fi
test_tmp="${2%/A/AdGuardHome.yaml}"
MEMORY_WORK_DIR="$4"

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"

for name in official_core_pids official_socket_snapshot official_owns_socket \
	official_owns_ipv4_reachable_socket official_memory_data_mount_visible \
	dns_port_listening dns_ipv6_listening web_listening read_settings runtime_settings_match; do
	eval "$(function_body "$init_file" "$name")"
done

# Readiness still loads fresh settings/YAML each time, but requests the light
# mount-identity check instead of traversing the active data tree every second.
load_settings() {
	[ "$*" = 'light 1' ]
	service_enabled=1
	work_dir=/etc/AdGuardHome
	redirect_mode=none
}
load_runtime_dns_port() { dns_port="$TEST_PORT"; }
TEST_PORT=53335
runtime_settings_match 53335 none /etc/AdGuardHome
TEST_PORT=55353
if runtime_settings_match 53335 none /etc/AdGuardHome; then
	printf 'readiness concealed a fresh DNS port change\n' >&2
	exit 1
fi

# The exact filter is additionally exercised against the target jsonfilter in
# the SDK/rootfs check (supply JSONFILTER_BINARY and optionally its musl loader).
pid_body="$(function_body "$init_file" official_pid)"
printf '%s\n' "$pid_body" |
	grep -Fq "@.adguardhome.instances[@.running=true].pid"
pid_text_calls="${test_tmp}/pid-text-calls"
: >"$pid_text_calls"
(
	eval "$pid_body"
	awk() { printf 'awk\n' >>"$pid_text_calls"; return 1; }
	ubus() { printf '%b' "$PID_OUTPUT"; }
	jsonfilter() {
		[ "$1" = -s ] && [ "$3 $4" = '-e @.adguardhome.instances[@.running=true].pid' ] || return 1
		printf '%s\n' "$2"
	}
	for PID_OUTPUT in '20\n' '20'; do
		[ "$(official_pid)" = 20 ]
	done
	for PID_OUTPUT in '20\n30\n' '0' '00020' '  20 other-fields\n' '' '\n20\n' 'invalid\n20\n' '-1\n20\n' '20x\n' '20\r\n'; do
		if official_pid; then exit 1; fi
	done
	ubus() { echo 20; return 1; }
	if official_pid; then exit 1; fi
)
[ ! -s "$pid_text_calls" ]
if [ -n "${JSONFILTER_BINARY:-}" ]; then
	jsonfilter() {
		if [ -n "${JSONFILTER_LOADER:-}" ]; then
			"$JSONFILTER_LOADER" --library-path "$JSONFILTER_LIBRARY_PATH" \
				"$JSONFILTER_BINARY" "$@"
		else
			"$JSONFILTER_BINARY" "$@"
		fi
	}
	(
		eval "$pid_body"
		eval "$(function_body "$init_file" official_running)"
		ubus() {
			printf '%s\n' '{"adguardhome":{"instances":{"stopped":{"running":false,"pid":10},"core":{"running":true,"pid":20},"other":{"running":true,"pid":30}}}}'
		}
		official_running
		if official_pid; then exit 1; fi
		ubus() { echo '{"adguardhome":{"instances":{"core":{"running":true,"pid":20}}}}'; }
		[ "$(official_pid)" = 20 ]
		ubus() {
			printf '%s\n' '{"adguardhome":{"instances":{"core":{"running":false,"pid":20}}}}'
		}
		[ -z "$(official_pid)" ]
		if official_running; then exit 1; fi
		ubus() { printf '%s\n' '{"adguardhome":{"instances":{}}}'; }
		[ -z "$(official_pid)" ]
	)
fi

# Keep one real procfs smoke check, then substitute only the /proc status root
# to exercise disappearing/malformed parents and the original 64-level bound.
descendant_body="$(function_body "$init_file" pid_is_supervised_descendant)"
(
	# UCI already points at B, but procd still runs A until a successful
	# reload. Only the actual supervised process can authorize log cleanup.
	eval "$descendant_body"
	eval "$(function_body "$init_file" querylog_check_running)"
	eval "$(function_body "$init_file" memory_verify_running_mount)"
	CORE_BINARY="$(readlink "/proc/$$/exe")"
	running="$test_tmp/A"
	persistent_work_dir="$test_tmp/B"
	MEMORY_RUNTIME_DIR="$test_tmp/runtime"
	MEMORY_WORK_DIR="$MEMORY_RUNTIME_DIR/work"
	MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	command_work="$running"
	command_config="$running/AdGuardHome.yaml"
	mkdir -p "$running/data" "$persistent_work_dir/data" "$MEMORY_DATA_DIR"
	: >"$running/AdGuardHome.yaml"
	: >"$persistent_work_dir/AdGuardHome.yaml"
	ubus() {
		if [ -n "${JSONFILTER_BINARY:-}" ]; then
			printf '{"adguardhome":{"instances":{"core":{"running":true,"pid":%s,"command":["%s","--config","%s","--work-dir","%s"]}}}}\n' \
				"$$" "$CORE_BINARY" "$command_config" "$command_work"
		else
			printf '%s\n' "$$" "$CORE_BINARY" --config "$command_config" --work-dir "$command_work"
		fi
	}
	if [ -z "${JSONFILTER_BINARY:-}" ]; then jsonfilter() { cat; }; fi
	pidof() { printf '%s\n' "$$"; }
	official_pid() { printf '%s\n' "$$"; }
	validate_managed_work_dir_namespace() { [ "$1" = "$running" ]; }
	validate_work_dir_mount_dependency() { [ "${missing_mount:-0}" != 1 ]; }
	querylog_guard() {
		[ "$QUERYLOG_RUNTIME_DATA" = "$command_work/data" ] || return 1
		printf '%s\n' "$*"
	}
	[ "$(querylog_check_running)" = "disk $running" ]
	[ "$(querylog_check_running live)" = "live $running $$" ]
	missing_mount=1
	if querylog_check_running live; then exit 1; fi
	missing_mount=0
	command_work="$persistent_work_dir"
	if querylog_check_running live; then exit 1; fi
	command_work="$MEMORY_WORK_DIR"
	command_config="$running/other.yaml"
	if querylog_check_running live; then exit 1; fi
	command_config="$running/AdGuardHome.yaml"
	memory_state_load() { MEMORY_STATE_PERSISTENT_WORK_DIR="$running"; }
	[ "$(querylog_check_running)" = "ram $running $running/data" ]
	[ "$(querylog_check_running live)" = "live $running $$" ]
	(
		official_core_pids() { OFFICIAL_SOCKET_PIDS="$$ $$"; }
		if querylog_check_running live; then exit 1; fi
	)
	# Disappearance after discovery blocks just this pass. A positively
	# verified different directory must still block even future stopped copies.
	MEMORY_ACTIVE=1 MEMORY_BACKING_WORK_DIR="$running"
	memory_runtime_dir_valid() { return 0; }
	log_error() { :; }
	sleep 0 &
	gone=$!
	wait "$gone"
	official_core_pids() { OFFICIAL_SOCKET_PIDS="$gone"; }
	if memory_verify_running_mount "$$"; then exit 1; fi
	[ ! -e "$MEMORY_RUNTIME_DIR/mount-mismatch" ]
	official_core_pids() { OFFICIAL_SOCKET_PIDS="$$"; }
	memory_verify_running_mount "$$"
	MEMORY_BACKING_WORK_DIR="$persistent_work_dir"
	if memory_verify_running_mount "$$"; then exit 1; fi
	[ -f "$MEMORY_RUNTIME_DIR/mount-mismatch" ]
)
(
	eval "$descendant_body"
	real_parent="$(awk '$1 == "PPid:" { print $2; exit }' "/proc/$$/status")"
	if [ "$real_parent" -gt 1 ]; then
		pid_is_supervised_descendant "$$" "$real_parent"
	fi
)
(
	status_root="${test_tmp}/status"
	# The substitution changes only the fixture location, not parent parsing.
	# shellcheck disable=SC2016
	eval "$(printf '%s\n' "$descendant_body" |
		sed 's#"/proc/${candidate}/status"#"${status_root}/${candidate}/status"#g')"
	awk() { printf 'awk\n' >>"$pid_text_calls"; return 1; }
	status_record() {
		mkdir -p "${status_root}/$1"
		printf '%b' "$2" >"${status_root}/$1/status"
	}
	reject_parent() {
		if pid_is_supervised_descendant "$1" "$2"; then
			printf 'invalid parent chain accepted: %s -> %s\n' "$1" "$2" >&2
			exit 1
		fi
	}
	status_record 10 'Name:\tAdGuardHome\nPPid:\t20 extra\nPPid:\t99\n'
	status_record 20 'PPid:\t30'
	status_record 30 'PPid:\t1\n'
	pid_is_supervised_descendant 10 30
	pid_is_supervised_descendant 10 10
	reject_parent 10 99
	reject_parent bad 30
	reject_parent 10 bad
	for record in 'Name: absent\n' 'PPid:\nPPid: 30\n' 'PPid: invalid\n' \
		'PPid: -1\n' 'PPid: 0\n' 'PPid: 1\n' 'PPid: 20\n' ''; do
		status_record 20 "$record"
		reject_parent 10 30
	done
	status_record 20 'PPid: 21\n'
	reject_parent 10 30
	status_record 20 'PPid: 10\n'
	reject_parent 10 30
	chain_pid=1000
	while [ "$chain_pid" -lt 1064 ]; do
		status_record "$chain_pid" "PPid: $((chain_pid + 1))\n"
		chain_pid=$((chain_pid + 1))
	done
	pid_is_supervised_descendant 1000 1063
	reject_parent 1000 1064
)
[ ! -s "$pid_text_calls" ]

calls="${test_tmp}/calls"
CORE_BINARY=/usr/bin/AdGuardHome
MEMORY_ACTIVE=0
LIVE=1
AUTHENTICATED=1
EXECUTABLE="$CORE_BINARY"
SOCKET_INODE=123
dns_port=53335
OFFICIAL_SOCKET_PIDS=stale
OFFICIAL_SOCKET_INODES=stale

official_pid() {
	printf 'service\n' >>"$calls"
	[ "$LIVE" = 1 ] && printf '%s\n' "$$"
}
pidof() { printf 'pidof\n' >>"$calls"; printf '%s\n' "$$"; }
pid_is_supervised_descendant() {
	printf 'identity\n' >>"$calls"
	[ "$1:$2:$AUTHENTICATED" = "$$:$$:1" ]
}
readlink() {
	case "$1" in
		"/proc/$$/exe") printf '%s\n' "$EXECUTABLE" ;;
		"/proc/$$/fd/"*)
			printf 'fd:%s\n' "$1" >>"$calls"
			printf 'socket:[%s]\n' "$SOCKET_INODE"
			;;
		*) return 1 ;;
	esac
}
# Real descriptor scans are covered by runtime_process_efficiency.test.sh.
socket_inodes() {
	printf 'fd:%s\n' "$*" >>"$calls"
	printf '%s %s\n' "${TEST_LOOPBACK:-0100007F}" "$SOCKET_INODE"
}
# Run the production awk expression unchanged over deterministic kernel-table
# fixtures, while the PID/FD collection uses this real shell's /proc directory.
awk() {
	local argument matched=0
	for argument in "$@"; do
		shift
		case "$argument" in
			/proc/net/*) argument="${test_tmp}/${argument##*/}"; matched=1 ;;
		esac
		set -- "$@" "$argument"
	done
	[ "$matched" = 0 ] || printf 'tables\n' >>"$calls"
	command awk "$@"
}
table() {
	printf 'sl local_address rem_address st tx_queue tr retrnsmt uid timeout inode\n' >"${test_tmp}/$1"
	[ "$#" -gt 1 ] || return 0
	printf '0: %s:%04X 00000000:0000 %s 0:0 0:0 0 0 0 %s\n' \
		"$2" "$dns_port" "$3" "${4:-123}" >>"${test_tmp}/$1"
}
reject_dns() {
	if dns_port_listening; then
		printf 'unsafe/foreign/incomplete listener accepted: %s\n' "$1" >&2
		exit 1
	fi
}

redirect_mode=dnsmasq-upstream
table udp 0100007F 07
table tcp 0100007F 0A
table udp6
table tcp6
dns_port_listening
[ "$(grep -cx service "$calls")" = 1 ]
[ "$(grep -cx pidof "$calls")" = 1 ]
[ "$(grep -cx identity "$calls")" = 1 ]
[ "$(grep -cx tables "$calls")" = 1 ]
# UDP and TCP must not scan the same FD more than once in one check.
[ "$(grep -c '^fd:' "$calls")" = "$(grep '^fd:' "$calls" | sort -u | wc -l)" ]
[ "$OFFICIAL_SOCKET_PIDS:$OFFICIAL_SOCKET_INODES" = stale:stale ]
LIVE=0
reject_dns stopped
[ "$(grep -cx service "$calls")" = 2 ]
LIVE=1
TEST_LOOPBACK=7F000001
reject_dns opposite-byte-order
table udp 7F000001 07
table tcp 7F000001 0A
dns_port_listening
TEST_LOOPBACK=0100007F
reject_dns reverse-order-on-little-endian
table udp 0100007F 07
table tcp 0100007F 0A
AUTHENTICATED=0
reject_dns foreign-parent
AUTHENTICATED=1
EXECUTABLE=/usr/bin/foreign
reject_dns foreign-executable
EXECUTABLE="$CORE_BINARY (deleted)"
dns_port_listening
SOCKET_INODE=456
reject_dns foreign-inode
SOCKET_INODE=123
table tcp 0100007F 01
reject_dns non-listening-tcp
table tcp
reject_dns missing-tcp
table udp 0101A8C0 07
table tcp 0101A8C0 0A
reject_dns lan-only-upstream
table udp
table tcp
table udp6 00000000000000000000000000000001 07
table tcp6 00000000000000000000000000000001 0A
reject_dns ipv6-loopback-only
table udp6 00000000000000000000000000000000 07
table tcp6 00000000000000000000000000000000 0A
dns_port_listening
dns_ipv6_listening

redirect_mode=redirect
dns_port_listening
table udp6
table tcp6
table udp 0100007F 07
table tcp 0100007F 0A
reject_dns redirect-loopback-only
table udp 00000000 07
table tcp 00000000 0A
dns_port_listening
redirect_mode=none
table udp 0101A8C0 07
table tcp 0101A8C0 0A
dns_port_listening

# Both directories can be visible inside the jail. Require the core's actual
# command to match, even when DNS and every directory are reachable.
MEMORY_ACTIVE=1
MEMORY_BACKING_WORK_DIR="${test_tmp}/A"
MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
dns_port_listening
MEMORY_BACKING_WORK_DIR="${test_tmp}/B"
reject_dns wrong-config
MEMORY_BACKING_WORK_DIR="${test_tmp}/A"
MEMORY_WORK_DIR="${test_tmp}/A"
MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
reject_dns wrong-memory-workdir
MEMORY_WORK_DIR="$4"
MEMORY_ACTIVE=0

is_valid_port() { [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
web_listening 53335
[ "$dns_port" = 53335 ]
if web_listening 53336; then
	printf 'web readiness accepted a different port\n' >&2
	exit 1
fi
[ "$dns_port" = 53335 ]

# All three ports share one procfs pass for this request only. A new pass
# must clear the previous matches even if service discovery now fails.
(
	: >"$calls"
	http_port=3000 https_port=443
	printf '1: 0100007F:0BB8 00000000:0000 0A 0:0 0:0 0 0 0 123\n' >>"$test_tmp/tcp"
	printf '2: 00000000000000000000000000000001:01BB 0:0 0A 0:0 0:0 0 0 0 123\n' >>"$test_tmp/tcp6"
	official_socket_snapshot
	OFFICIAL_SOCKET_SNAPSHOT_READY=1
	dns_port_listening && web_listening 3000 && web_listening 443 || exit 1
	[ "$(grep -cx tables "$calls")" = 1 ]
	table tcp
	table tcp6
	official_socket_snapshot
	if web_listening 3000 || web_listening 443 || dns_port_listening; then exit 1; fi
	[ "$(grep -cx tables "$calls")" = 2 ]
	table tcp 0100007F 0A
	official_socket_snapshot
	web_listening 53335
	LIVE=0
	if official_socket_snapshot || web_listening 53335; then exit 1; fi
	[ "$(grep -cx tables "$calls")" = 3 ]
)

# The complete read-only redirect round, not just one helper, reuses its
# owned socket set. Every later round and every mutating boundary is fresh.
(
	eval "$(function_body "$init_file" reconcile_core_locked)"
	core_respawn_pending() { return 1; }
	load_settings() {
		service_enabled=1 MEMORY_ACTIVE=0 memory_requested=0 redirect_mode=redirect
		work_dir=/etc/AdGuardHome
	}
	load_runtime_dns_port() { dns_port=53335; }
	clear_recorded_integration_locked() { printf 'cleanup\n' >>"$calls"; }
	integration_matches_desired() { dns_ipv6_listening; [ "$MATCHES" = 1 ]; }
	wait_for_core_ready() {
		[ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 0 ] && dns_port_listening
	}
	apply_integration_locked() {
		[ "$OFFICIAL_SOCKET_SNAPSHOT_READY" = 0 ] && dns_ipv6_listening
	}
	LIVE=1 MATCHES=1
	table udp 00000000 07
	table tcp 00000000 0A
	table udp6 00000000000000000000000000000000 07
	table tcp6 00000000000000000000000000000000 0A
	: >"$calls"
	reconcile_core_locked
	[ "$(grep -cx service "$calls")" = 1 ]
	reconcile_core_locked
	[ "$(grep -cx service "$calls")" = 2 ]
	MATCHES=0
	reconcile_core_locked
	[ "$(grep -cx service "$calls")" = 5 ]
	LIVE=0
	reconcile_core_locked
	[ "$(grep -cx service "$calls")" = 6 ]
	[ "$(grep -cx cleanup "$calls")" = 1 ]
)

# Installation uses the same snapshot across DNS and integration checks, but
# its first listener check must still reject an unrelated RAM generation.
(
	YAML_JOB_RUNTIME_DIR="$test_tmp"
	for name in installation_complete install_check integration_status_locked; do
		eval "$(function_body "$init_file" "$name")"
	done
	monitors_running() { :; }
	open_integration_read_lock() { :; }
	read_settings() { :; }
	load_runtime_dns_port() { dns_port=53335; }
	uci_guard_no_delta() { :; }
	uci() {
		case "$2" in
			export) return 0 ;;
			get) printf '%s\n' "$redirect_mode" ;;
			*) return 1 ;;
		esac
	}
	integration_matches_desired() { [ "$redirect_mode" != redirect ] || dns_ipv6_listening; }
	log_error() { :; }
	service_enabled=1 MEMORY_ACTIVE=1
	memory_paths_verified() { :; }
	PLUGIN_CONFIG=adguardhome PLUGIN_SECTION=luci
	MEMORY_BACKING_WORK_DIR="${test_tmp}/A"
	MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	table udp 00000000 07
	table tcp 00000000 0A
	table udp6 00000000000000000000000000000000 07
	table tcp6 00000000000000000000000000000000 0A
	for redirect_mode in none dnsmasq-upstream redirect; do
		: >"$calls"
		install_check
		[ "$(grep -cx service "$calls")" = 1 ]
		install_check
		[ "$(grep -cx service "$calls")" = 2 ]
	done
	MEMORY_BACKING_WORK_DIR="${test_tmp}/B"
	: >"$calls"
	rc=0; install_check 2>"$test_tmp/install-error" || rc=$?
	[ "$rc" = 1 ] && [ "$(grep -cx service "$calls")" = 1 ]
	grep -q 'is not using the active RAM work directory' "$test_tmp/install-error"
)

printf 'ok - builtin PID readers, parent-chain bounds and fresh owned socket checks\n'

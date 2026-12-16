#!/bin/sh
# shellcheck disable=SC2016,SC2034

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
fail_safe_body="$(function_body "$init_file" fail_safe_locked)"
stopped_copy_body="$(function_body "$init_file" memory_copy_stopped_data_locked)"
dnsmasq_clear_body="$(function_body "$init_file" clear_managed_dnsmasq_upstream)"
passwall_dns_idle() { :; }
dnsmasq_withdraw_policy() { DNSMASQ_RELOAD=reload; }
wait_for_dnsmasq_frontend() { :; }
for dns_action in withdraw_dnsmasq_config write_dnsmasq_marker write_dnsmasq_upstream delete_dnsmasq_marker restore_dnsmasq_config; do
	eval "$(function_body "$init_file" "$dns_action")"
done
dnsmasq_set_body="$(function_body "$init_file" set_dnsmasq_upstream)"
dnsmasq_marker_body="$(function_body "$init_file" clear_dnsmasq_recovery_marker)"
stop_wrapper_body="$(function_body "$init_file" stop_wrapper_locked)"
orchestrate_body="$(function_body "$init_file" orchestrate_core_locked)"

test_tmp="$(mktemp -d "${TMPDIR:-/tmp}/luci-agh-failure-boundaries.XXXXXX")"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM

# OpenWrt's generated pre-deinstall calls default_prerm before the package
# body.  Refuse that first stop before it can touch DNS state or the core when
# any configuration the stop may mutate has an external pending delta.
for pending_config in adguardhome dhcp firewall; do
	(
		eval "$stop_wrapper_body"
		events="$test_tmp/pre-deinstall-$pending_config.events"
		: >"$events"
		APK_SCRIPT=pre-deinstall
		PLUGIN_CONFIG=adguardhome
		OFFICIAL_SERVICE="$test_tmp/official-service"
		uci_guard_no_delta() {
			printf 'guard:%s\n' "$1" >>"$events"
			[ "$1" != "$pending_config" ]
		}
		load_settings() { printf 'load\n' >>"$events"; }
		clear_recorded_integration_locked() { printf 'cleanup\n' >>"$events"; }
		wait_for_core_stopped() { printf 'wait\n' >>"$events"; }
		memory_deactivate_locked() { printf 'memory\n' >>"$events"; }
		if stop_wrapper_locked 0; then
			printf 'pre-deinstall accepted pending %s changes\n' "$pending_config" >&2
			exit 1
		fi
		if grep -Eq '^(load|cleanup|wait|memory)$' "$events"; then
			printf 'pre-deinstall changed runtime state with pending %s changes\n' \
				"$pending_config" >&2
			exit 1
		fi
		[ "$(tail -n 1 "$events")" = "guard:$pending_config" ] || exit 1
	)
done

# With clean UCI, default_prerm still gets only a side-effect-free preflight.
# The package hook opts into the real stop after its gate and trap are ready.
(
	eval "$stop_wrapper_body"
	events="$test_tmp/pre-deinstall-phase.events"
	: >"$events"
	export TEST_EVENTS="$events"
	APK_SCRIPT=pre-deinstall
	PLUGIN_CONFIG=adguardhome
	OFFICIAL_SERVICE="$test_tmp/pre-deinstall-service"
	printf '%s\n' '#!/bin/sh' 'printf "service:%s\n" "$1" >>"$TEST_EVENTS"' \
		>"$OFFICIAL_SERVICE"
	chmod 0700 "$OFFICIAL_SERVICE"
	uci_guard_no_delta() { printf 'guard:%s\n' "$1" >>"$events"; }
	load_settings() { printf 'load\n' >>"$events"; MEMORY_ACTIVE=0; }
	clear_recorded_integration_locked() { printf 'cleanup\n' >>"$events"; }
	wait_for_core_stopped() { printf 'wait\n' >>"$events"; }
	stop_wrapper_locked 0
	[ "$(cat "$events")" = "$(printf 'guard:adguardhome\nguard:dhcp\nguard:firewall')" ] || {
		printf 'default pre-deinstall stop crossed the preflight boundary\n' >&2
		exit 1
	}
	: >"$events"
	LUCI_ADGUARDHOME_PRERM_PHASE=bounded stop_wrapper_locked 0
	[ "$(cat "$events")" = "$(printf 'guard:adguardhome\nguard:dhcp\nguard:firewall\nload\ncleanup\nservice:stop\nwait')" ] || {
		printf 'bounded pre-deinstall phase did not perform the verified stop\n' >&2
		exit 1
	}
)

# A failed resolver cleanup must leave the still-serving core untouched.
(
	eval "$fail_safe_body"
	events="$test_tmp/fail-safe.events"
	: >"$events"
	export TEST_EVENTS="$events"
	OFFICIAL_SERVICE="$test_tmp/official-service"
	printf '%s\n' '#!/bin/sh' 'printf "service:%s\n" "$1" >>"$TEST_EVENTS"' >"$OFFICIAL_SERVICE"
	chmod 0700 "$OFFICIAL_SERVICE"
	clear_recorded_integration_locked() {
		printf 'cleanup\n' >>"$events"
		return 1
	}
	wait_for_core_stopped() { printf 'wait\n' >>"$events"; }
	if fail_safe_locked; then
		printf 'fail-safe accepted a failed resolver cleanup\n' >&2
		exit 1
	fi
	[ "$(cat "$events")" = cleanup ] || {
		printf 'fail-safe stopped the core after resolver cleanup failed\n' >&2
		exit 1
	}
)

# YAML rollback prepares the restored file once, then restores only a runtime
# that was previously running and remains enabled. Ordinary resume keeps its
# earlier no-op cases, including a core that is already running.
(
	for name in record_ready_core_runtime finish_core_start resume_core_and_dns resume_yaml_runtime rollback_yaml_update attempt_yaml_rollback; do
		eval "$(function_body "$init_file" "$name")"
	done
	events="$test_tmp/yaml-recovery.events"
	backup="$test_tmp/yaml-recovery.backup"
	config_file="$test_tmp/yaml-recovery.yaml"
	OFFICIAL_SERVICE=recovery_service
	YAML_TARGET_REVISION=candidate
	YAML_BACKUP_REVISION=original
	yaml_file_hash() { echo original; }
	yaml_bound_target_matches() { :; }
	active_config_hash() { echo candidate; }
	FAIL_STEP=''
	step() { printf '%s\n' "$1" >>"$events"; [ "$FAIL_STEP" != "$1" ]; }
	load_settings() {
		step load || return 1
		service_enabled="$TEST_ENABLED" redirect_mode=dnsmasq-upstream work_dir=/persistent
	}
	load_runtime_dns_port() { step port || return 1; dns_port=53335; }
	sync_official_uci() { step sync; }
	official_running() { [ "$CORE_RUNNING" = 1 ]; }
	recovery_service() { step "$1" || return 1; CORE_RUNNING=0; }
	start_official_core() { step start || return 1; CORE_RUNNING=1; }
	core_runtime_fingerprint() { printf 'fixture\n'; }
	remember_core_runtime() { return 0; }
	wait_for_core_stopped() { step stopped; }
	wait_for_core_ready() {
		[ "$*" = '53335 dnsmasq-upstream /persistent' ] && step ready
	}
	apply_integration_locked() {
		[ "$*" = '53335 dnsmasq-upstream /persistent' ] && step dns
	}
	clear_recorded_integration_locked() { step cleanup; }
	restore_yaml_backup() { step restore && cp "$1" "$config_file"; }
	secure_active_config() { step secure; }
	remove_yaml_backup() { step remove && rm -f "$1"; }
	log_error() { :; }
	for was_running in 0 1; do
		for TEST_ENABLED in 0 1; do
			printf 'previous YAML\n' >"$backup"
			printf 'candidate YAML\n' >"$config_file"
			YAML_BACKUP_CLEANUP="$backup" CORE_RUNNING=1
			: >"$events"
			attempt_yaml_rollback "$backup" "$was_running"
			[ "$YAML_UPDATE_RECOVERY" = restored ]
			expected="$(printf 'cleanup\nstop\nstopped\nrestore\nsecure\nload\nport\nsync')"
			if [ "$was_running:$TEST_ENABLED" = 1:1 ]; then
				expected="$(printf '%s\nstart\nready\ndns' "$expected")"
				[ "$CORE_RUNNING" = 1 ]
			else
				[ "$CORE_RUNNING" = 0 ]
			fi
			expected="$(printf '%s\nremove' "$expected")"
			[ "$(cat "$events")" = "$expected" ] || {
				printf 'unexpected YAML rollback sequence (%s:%s):\n%s\n' \
					"$was_running" "$TEST_ENABLED" "$(cat "$events")" >&2
				exit 1
			}
			[ "$(cat "$config_file")" = 'previous YAML' ] && [ ! -e "$backup" ]
			for running_now in 0 1; do
				CORE_RUNNING="$running_now"
				: >"$events"
				resume_yaml_runtime "$was_running"
				expected=''
				if [ "$was_running" = 1 ]; then
					expected=load
					if [ "$TEST_ENABLED" = 1 ]; then
						expected="$(printf '%s\nport\nsync' "$expected")"
						[ "$running_now" = 1 ] || expected="$(printf '%s\nstart' "$expected")"
						expected="$(printf '%s\nready\ndns' "$expected")"
					fi
				fi
				[ "$(cat "$events")" = "$expected" ]
			done
		done
	done
	TEST_ENABLED=1
	for FAIL_STEP in cleanup load port sync start ready dns; do
		printf 'previous YAML\n' >"$backup"
		printf 'candidate YAML\n' >"$config_file"
		YAML_BACKUP_CLEANUP="$backup" CORE_RUNNING=1
		: >"$events"
		if attempt_yaml_rollback "$backup" 1; then exit 1; fi
		[ "$YAML_UPDATE_RECOVERY" = failed ]
		[ "$(tail -n 1 "$events")" = "$FAIL_STEP" ]
		[ "$(cat "$backup")" = 'previous YAML' ] && [ -z "$YAML_BACKUP_CLEANUP" ]
		if [ "$FAIL_STEP" = cleanup ]; then
			[ "$CORE_RUNNING" = 1 ]
			[ "$(cat "$config_file")" = 'candidate YAML' ]
			[ "$(cat "$events")" = cleanup ]
		fi
		! grep -qx remove "$events"
	done

	# Activation failed after the new log path was validated but before
	# launch. The restored writer must bind to the previous YAML immediately.
	eval "$(function_body "$init_file" start_official_core)"
	validate_work_dir_mount_dependency() { :; }
	validate_dedicated_work_dir() { :; }
	querylog_guard() { [ "$*" = 'inspect /persistent' ] && cat "$config_file"; }
	querylog_bind_runtime() { step "bind:$QUERYLOG_START_PATH"; }
	recovery_service() { [ "$1" = start ] && CORE_RUNNING=1; }
	CORE_RUNNING=0 MEMORY_ACTIVE=0 FAIL_STEP=''
	QUERYLOG_START_PATH=/persistent/new-logs
	printf '%s\n' "$QUERYLOG_START_PATH" >"$config_file"
	printf '%s\n' /persistent/old-logs >"$backup"
	: >"$events"
	attempt_yaml_rollback "$backup" 1
	[ "$CORE_RUNNING" = 1 ] && grep -qx 'bind:/persistent/old-logs' "$events" || {
		printf 'rollback did not rebind log protection to the restored YAML\n' >&2
		exit 1
	}
)

# A stopped-core RAM write-back failure keeps the RAM generation intact, so
# the orchestrator must restore that same runtime before reporting failure.
(
	eval "$(function_body "$init_file" finish_core_start)"
	eval "$orchestrate_body"
	eval "$(function_body "$init_file" disable_official_if_linked | sed "s@/etc/rc.d@$test_tmp@")"
	eval "$(function_body "$init_file" official_unregistered)"
	events="$test_tmp/orchestrate-writeback.events"
	export TEST_EVENTS="$events"
	OFFICIAL_SERVICE="$test_tmp/orchestrate-service"
	ln -s "$OFFICIAL_SERVICE" "$test_tmp/S99adguardhome"
	printf '%s\n' '#!/bin/sh' 'printf "service:%s\n" "$1" >>"$TEST_EVENTS"' \
		>"$OFFICIAL_SERVICE"
	chmod 0700 "$OFFICIAL_SERVICE"
	load_settings() {
		MEMORY_ACTIVE=1
		service_enabled=1
		memory_requested=1
		MEMORY_BACKING_WORK_DIR=/persistent
		persistent_work_dir=/persistent
	}
	clear_recorded_integration_locked() { printf 'cleanup\n' >>"$events"; }
	wait_for_core_stopped() { printf 'wait\n' >>"$events"; }
	memory_copy_stopped_data_locked() { printf 'copy\n' >>"$events"; return 1; }
	memory_verify_running_mount() { :; }
	memory_paths_verified() { :; }
	resume_yaml_runtime() { printf 'resume:%s\n' "$1" >>"$events"; }
	sync_monitor_instance() { printf 'monitors\n' >>"$events"; }
	log_error() { printf 'error:%s\n' "$*" >>"$events"; }
	# Force Apply removes both monitors before reaching the write-back.
	eval "$(function_body "$init_file" restart_wrapper_locked)"
	stop_wrapper_locked() { [ "$*" = '0 restart' ]; }
	adguard_uid_process_exists() { return 1; }
	jsonfilter() { cat; }
	ubus() {
		case "$*" in
			*'service list {"name":"adguardhome"}') echo "$official" ;;
			*'service list'*) [ "$registered" = 0 ] || echo registered ;;
			*'service delete'*) registered=0; printf 'delete\n' >>"$events" ;;
			*) return 1 ;;
		esac
	}
	for official in '{}' '{"adguardhome":{}}'; do
		registered=1
		: >"$events"
		if restart_wrapper_locked; then
			printf 'orchestrator accepted a failed stopped RAM write-back\n' >&2
			exit 1
		fi
		expected='delete\nservice:disable\ncleanup\n'
		[ "$official" = '{}' ] || expected="${expected}service:stop\nwait\n"
		[ "$(cat "$events")" = "$(printf '%b' "${expected}copy\nresume:1\nmonitors")" ] || {
			printf 'orchestrator did not restore service after stopped RAM write-back failure\n' >&2
			exit 1
		}
	done
)

# A stopped RAM copy is not complete until both pruning and the durability
# barrier succeed.  The retry-after-quarantine path uses the same boundary.
(
	eval "$stopped_copy_body"
	eval "$(function_body "$init_file" memory_save_stopped_data_locked)"
	events="$test_tmp/stopped-copy.events"
	: >"$events"
	memory_copy_live_data_locked() { printf 'copy\n' >>"$events"; }
	memory_prune_stopped_data_locked() { printf 'prune\n' >>"$events"; }
	memory_durability_barrier() { printf 'sync\n' >>"$events"; return 1; }
	memory_quarantine_stopped_conflicts_locked() {
		printf 'unexpected-quarantine\n' >>"$events"
		return 1
	}
	if memory_copy_stopped_data_locked; then
		printf 'stopped RAM write-back ignored a failed durability barrier\n' >&2
		exit 1
	fi
	[ "$(cat "$events")" = "$(printf 'copy\nprune\nsync')" ] || exit 1

	: >"$events"
	copy_attempt=0
	memory_copy_live_data_locked() {
		copy_attempt=$((copy_attempt + 1))
		printf 'copy\n' >>"$events"
		[ "$copy_attempt" -gt 1 ] || return 3
	}
	memory_quarantine_stopped_conflicts_locked() { printf 'quarantine\n' >>"$events"; }
	memory_durability_barrier() { printf 'sync\n' >>"$events"; }
	memory_copy_stopped_data_locked
	[ "$(cat "$events")" = "$(printf 'copy\nquarantine\ncopy\nprune\nsync')" ] || exit 1
)

# Model a sudden power loss at the DHCP commit.  The recovery marker must have
# crossed a durability barrier before that commit can become persistent.
dns_root="$test_tmp/dns"
mkdir -p "$dns_root/pending" "$dns_root/committed" "$dns_root/durable"
: >"$dns_root/events"
# This fixture tracks the ordering of durable writes. Real libuci isolation
# and compare-before-publish are exercised in dns_uci_delta.test.sh.
MANAGED_DNSMASQ_OWNER=managed_dnsmasq_owner
DNSMASQ_OWNER_OPTION=luci_adguardhome_owner
uci_config_revision() { printf 'fixture\n'; }
uci_revision_matches() { [ "$2" = fixture ]; }
uci_private() {
	[ "$1:$2" != get:dhcp.cfg.luci_adguardhome_owner ] || return 1
	uci -q "$@"
}
dns_edit_config() {
	local package="$1"
	shift 2
	if ! "$@" || ! uci -q commit "$package"; then
		printf 'discard:%s\n' "$package" >>"$events"
		pending_deletes=""
		return 1
	fi
	DNS_APPLIED_REVISION=fixture
}
crash_rc=0
(
	eval "$dnsmasq_set_body"
	PLUGIN_CONFIG=adguardhome
	PLUGIN_SECTION=luci
	MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
	MANAGED_DNSMASQ_NORESOLV_PRESENT=managed_dnsmasq_noresolv_present
	MANAGED_DNSMASQ_NORESOLV_VALUE=managed_dnsmasq_noresolv_value
	dns_port=53335
	load_dnsmasq_section() { DNSMASQ_UCI=dhcp.cfg; }
	dnsmasq_takeover_is_safe() { :; }
	uci_guard_no_delta() { :; }
	refresh_managed_config_snapshot() { printf 'snapshot\n' >>"$dns_root/events"; }
	reload_service_if_present() { printf 'reload\n' >>"$dns_root/events"; }
	memory_durability_barrier() {
		printf 'barrier\n' >>"$dns_root/events"
		for marker in upstream owner noresolv-present noresolv-value; do
			cp "$dns_root/committed/$marker" "$dns_root/durable/$marker"
		done
	}
	uci() {
		[ "${1:-}" != -q ] || shift
		command="${1:-}"
		shift || true
		printf '%s:%s\n' "$command" "$*" >>"$dns_root/events"
		case "$command:$*" in
			get:dhcp.cfg.noresolv)
				printf '0\n'
				return 0
				;;
			set:adguardhome.luci.managed_dnsmasq_upstream=*)
				printf '%s\n' "${1#*=}" >"$dns_root/pending/upstream"
				;;
			set:adguardhome.luci.managed_dnsmasq_owner=*)
				printf '%s\n' "${1#*=}" >"$dns_root/pending/owner"
				;;
			set:adguardhome.luci.managed_dnsmasq_noresolv_present=*)
				printf '%s\n' "${1#*=}" >"$dns_root/pending/noresolv-present"
				;;
			set:adguardhome.luci.managed_dnsmasq_noresolv_value=*)
				printf '%s\n' "${1#*=}" >"$dns_root/pending/noresolv-value"
				;;
			commit:adguardhome)
				for marker in upstream owner noresolv-present noresolv-value; do
					cp "$dns_root/pending/$marker" "$dns_root/committed/$marker"
				done
				;;
			commit:dhcp)
				# Simulate the process disappearing immediately as DHCP becomes durable.
				exit 73
				;;
		esac
	}
	set_dnsmasq_upstream
) || crash_rc=$?
[ "$crash_rc" = 73 ] || {
	printf 'DNS crash simulation exited with %s instead of 73\n' "$crash_rc" >&2
	exit 1
}
[ "$(cat "$dns_root/durable/upstream")" = 53335 ]
[ -s "$dns_root/durable/owner" ]
grep -Fqx "set:dhcp.cfg.luci_adguardhome_owner=$(cat "$dns_root/durable/owner")" "$dns_root/events"
[ "$(cat "$dns_root/durable/noresolv-present")" = 1 ]
[ "$(cat "$dns_root/durable/noresolv-value")" = 0 ]
barrier_line="$(grep -n '^barrier$' "$dns_root/events" | cut -d: -f1)"
dhcp_change_line="$(grep -n '^add_list:dhcp.cfg.server=' "$dns_root/events" | cut -d: -f1)"
[ "$barrier_line" -lt "$dhcp_change_line" ] || {
	printf 'DNS state changed before its recovery marker became durable\n' >&2
	exit 1
}

# Clearing an established takeover must persist and reload the restored DHCP
# state before deleting its recovery marker.  A failed barrier keeps it intact.
for clear_case in success barrier-fail; do
	events="$test_tmp/clear-$clear_case.events"
	: >"$events"
	(
		eval "$dnsmasq_clear_body"
		eval "$dnsmasq_marker_body"
		PLUGIN_CONFIG=adguardhome
		PLUGIN_SECTION=luci
		MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
		MANAGED_DNSMASQ_NORESOLV_PRESENT=managed_dnsmasq_noresolv_present
		MANAGED_DNSMASQ_NORESOLV_VALUE=managed_dnsmasq_noresolv_value
		is_valid_port() { :; }
		load_dnsmasq_section() { DNSMASQ_SECTION=cfg DNSMASQ_UCI=dhcp.cfg; }
		remove_managed_dnsmasq_upstream() { :; }
		dnsmasq_restored_state_matches() { :; }
		uci_guard_no_delta() { :; }
		log_error() { :; }
		refresh_managed_config_snapshot() { printf 'snapshot\n' >>"$events"; }
		memory_durability_barrier() {
			printf 'barrier\n' >>"$events"
			[ "$clear_case" = success ]
		}
		reload_service_if_present() { printf 'reload\n' >>"$events"; }
		uci() {
			[ "${1:-}" != -q ] || shift
			command="${1:-}"
			shift || true
			printf '%s:%s\n' "$command" "$*" >>"$events"
			case "$command:$*" in
				get:adguardhome.luci.managed_dnsmasq_upstream) printf '53335\n' ;;
				get:adguardhome.luci.managed_dnsmasq_noresolv_present) printf '1\n' ;;
				get:adguardhome.luci.managed_dnsmasq_noresolv_value) printf '0\n' ;;
			esac
		}
		if [ "$clear_case" = success ]; then
			clear_managed_dnsmasq_upstream
		elif clear_managed_dnsmasq_upstream; then
			printf 'DNS cleanup ignored a failed durability barrier\n' >&2
			exit 1
		fi
	)
	if [ "$clear_case" = barrier-fail ]; then
		if grep -Eq '^delete:adguardhome[.]luci[.]managed_dnsmasq_|^commit:adguardhome$' "$events"; then
			printf 'DNS cleanup deleted its marker after a failed durability barrier\n' >&2
			exit 1
		fi
		continue
	fi
	commit_line="$(grep -n '^commit:dhcp$' "$events" | cut -d: -f1)"
	barrier_line="$(grep -n '^barrier$' "$events" | cut -d: -f1)"
	reload_line="$(grep -n '^reload$' "$events" | cut -d: -f1)"
	delete_line="$(grep -n '^delete:adguardhome.luci.managed_dnsmasq_upstream$' "$events" | cut -d: -f1)"
	if ! { [ "$commit_line" -lt "$barrier_line" ] &&
	       [ "$barrier_line" -lt "$reload_line" ] &&
	       [ "$reload_line" -lt "$delete_line" ]; }; then
		printf 'DNS cleanup removed its marker before durable restoration and reload\n' >&2
		exit 1
	fi
done

# Rollback failure is retryable only while the durable ownership marker stays
# published.  Exercise the real rollback body at both failure boundaries.
for rollback_failure in commit restart; do
	events="$test_tmp/rollback-$rollback_failure.events"
	: >"$events"
	(
		eval "$dnsmasq_clear_body"
		is_valid_port() { :; }
		load_dnsmasq_section() { DNSMASQ_SECTION=cfg DNSMASQ_UCI=dhcp.cfg; }
		uci_guard_no_delta() { :; }
		eval "$dnsmasq_marker_body"
		PLUGIN_CONFIG=adguardhome
		PLUGIN_SECTION=luci
		MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
		MANAGED_DNSMASQ_NORESOLV_PRESENT=managed_dnsmasq_noresolv_present
		MANAGED_DNSMASQ_NORESOLV_VALUE=managed_dnsmasq_noresolv_value
		DNSMASQ_UCI=dhcp.cfg
		dns_port=53335
		remove_managed_dnsmasq_upstream() { :; }
		dnsmasq_restored_state_matches() { :; }
		refresh_managed_config_snapshot() { printf 'snapshot\n' >>"$events"; }
		memory_durability_barrier() { printf 'barrier\n' >>"$events"; }
		reload_service_if_present() {
			printf 'reload\n' >>"$events"
			[ "$rollback_failure" != restart ]
		}
		uci() {
			[ "${1:-}" != -q ] || shift
			command="${1:-}"
			shift || true
			printf '%s:%s\n' "$command" "$*" >>"$events"
			case "$command:$*" in
				get:adguardhome.luci.managed_dnsmasq_upstream) printf '53335\n' ;;
				get:adguardhome.luci.managed_dnsmasq_noresolv_present) printf '1\n' ;;
				get:adguardhome.luci.managed_dnsmasq_noresolv_value) printf '0\n' ;;
			esac
			[ "$rollback_failure:$command:$*" != commit:commit:dhcp ]
		}
		if clear_managed_dnsmasq_upstream; then
			printf 'DNS rollback unexpectedly succeeded after %s failure\n' \
				"$rollback_failure" >&2
			exit 1
		fi
	)
	if grep -Eq '^delete:adguardhome[.]luci[.]managed_dnsmasq_|^commit:adguardhome$' "$events"; then
		printf 'DNS rollback deleted its marker after %s failure\n' "$rollback_failure" >&2
		exit 1
	fi
	if [ "$rollback_failure" = commit ]; then
		grep -Fqx 'discard:dhcp' "$events" || {
			printf 'failed DNS rollback commit left its temporary UCI delta\n' >&2
			exit 1
		}
		if grep -Fqx reload "$events"; then exit 1; fi
	else
		grep -Fqx 'commit:dhcp' "$events"
		grep -Fqx barrier "$events"
		grep -Fqx reload "$events"
	fi
done

# Marker deletion is one checked UCI transaction. Delete/commit failures must
# discard the private candidate and retain the committed record; a later
# snapshot failure is reported after the marker commit rather than hidden.
for marker_failure in delete commit snapshot; do
	events="$test_tmp/marker-$marker_failure.events"
	: >"$events"
	(
		eval "$dnsmasq_marker_body"
		PLUGIN_CONFIG=adguardhome
		PLUGIN_SECTION=luci
		MANAGED_DNSMASQ_UPSTREAM=managed_dnsmasq_upstream
		MANAGED_DNSMASQ_NORESOLV_PRESENT=managed_dnsmasq_noresolv_present
		MANAGED_DNSMASQ_NORESOLV_VALUE=managed_dnsmasq_noresolv_value
		marker_state=complete
		pending_deletes=""
		refresh_managed_config_snapshot() {
			printf 'snapshot\n' >>"$events"
			[ "$marker_failure" != snapshot ]
		}
		uci() {
			[ "${1:-}" != -q ] || shift
			command="${1:-}"
			shift || true
			printf '%s:%s\n' "$command" "$*" >>"$events"
			case "$command" in
				get) return 0 ;;
				delete)
					if [ "$marker_failure" = delete ] &&
					   [ "$*" = adguardhome.luci.managed_dnsmasq_upstream ]; then
						return 1
					fi
					pending_deletes="${pending_deletes}${pending_deletes:+ }$*"
					;;
				commit)
					[ "$marker_failure" != commit ] || return 1
					marker_state=""
					pending_deletes=""
					;;
			esac
		}
		if clear_dnsmasq_recovery_marker fixture; then
			printf 'marker cleanup ignored %s failure\n' "$marker_failure" >&2
			exit 1
		fi
		[ -z "$pending_deletes" ] || {
			printf 'marker cleanup left a UCI delta after %s failure\n' \
				"$marker_failure" >&2
			exit 1
		}
		if [ "$marker_failure" = snapshot ]; then
			[ -z "$marker_state" ] || exit 1
		else
			[ "$marker_state" = complete ] || exit 1
			grep -Fqx 'discard:adguardhome' "$events" || exit 1
		fi
	)
done

printf 'ok - runtime failure boundaries preserve serving and recoverable state\n'

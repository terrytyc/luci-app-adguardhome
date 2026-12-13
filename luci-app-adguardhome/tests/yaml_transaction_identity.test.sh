#!/bin/sh
set -e

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
eval "$(init_source "$script_dir/../root/etc/init.d/AdGuardHome")"
temporary="$(mktemp -d /tmp/agh-transaction-identity.XXXXXX)"
trap 'rm -rf "$temporary"' EXIT
first="$temporary/A"
second="$temporary/B"
NORMALIZER_RUNTIME_DIR="$temporary/runtime"
NORMALIZER_LOCK="$NORMALIZER_RUNTIME_DIR/normalizer.flock"
mkdir -m 0700 "$first" "$second" "$NORMALIZER_RUNTIME_DIR"
events="$temporary/events"
config_a="$first/AdGuardHome.yaml"
config_b="$second/AdGuardHome.yaml"
printf 'dns:\n  port: 53335\n# independent B\n' >"$config_b"
chmod 0600 "$config_b"
metadata_b="$(ls -lidn "$config_b")"
hash_b="$(yaml_file_hash "$config_b")"
token=22222222222222222222222222222222
stage="$config_a.luci-$token"
OFFICIAL_SERVICE=fixture_service

# Use real held-FD captures, hashing, permission updates, stage replacement,
# transaction guards and rollback. Simulate the router, UCI and schema upgrader.
load_settings() {
	work_dir="$selected"
	config_file="$work_dir/AdGuardHome.yaml"
	redirect_mode="$mode" service_enabled=1 MEMORY_ACTIVE=0
}
log_error() { printf '%s\n' "$*" >>"$events"; }
validate_work_dir_mount_dependency() { :; }
run_bounded() { shift 2; "$@"; }
official_running() { [ "$running" = 1 ]; }
fixture_service() { log_error "$1"; running=0; }
wait_for_core_stopped() { [ "$running" = 0 ]; }
start_official_core() {
	log_error start
	running=1
	if [ "$scenario" = restore ] && grep -q '^schema_version:' "$config_file"; then
		cp "$config_file" "$config_file.new"
		printf '# canonical\n' >>"$config_file.new"
		mv "$config_file.new" "$config_file"
	fi
}
sync_official_uci() { log_error sync; }
secure_active_paths() { :; }
secure_active_config() { :; }
core_runtime_fingerprint() { echo fixture; }
record_ready_core_runtime() { :; }
dns_port_listening() { :; }
check_core_config_file() {
	TLS_DESIRED_MOUNTS=''
	[ "$2" = "$(yaml_file_hash "$1")" ] || return 1
	[ -z "$3" ] || [ "/proc/self/fd/$3" -ef "$1" ] || return 1
	if [ "$3" = 184 ] && [ "$1" = "$stage" ]; then
		root_private_file "$1" || return 1
		log_error private-stage
	fi
	if [ "$1" = "$config_a" ] && [ -n "$3" ]; then
		case "$scenario" in
			activation) selected="$second" ;;
			activation-change) printf '# external edit\n' >>"$config_a" ;;
		esac
	fi
	[ "$scenario" != invalid ] || return 1
	if grep -q '^schema_version: 34$' "$1"; then return 3; fi
	dns_port=53335
	return 0
}
normalize_installer_config() {
	[ "$running" = 0 ] || exit 1
	log_error normalize
	[ "$scenario" != migration-failed ] || return 1
	sed 's/^schema_version: 34$/schema_version: 35/' "$1" >"$1.result"
	mv "$1.result" "$1"
}
wait_for_core_ready() {
	case "$scenario" in
		wait) selected="$second" ;;
		replace-parent)
			mv "$first" "$temporary/detached"
			mkdir "$first"
			cp "$temporary/detached/AdGuardHome.yaml" "$config_a"
			return 1 ;;
	esac
	runtime_settings_match "$@"
}
clear_recorded_integration_locked() {
	log_error "clear:$mode"
	if [ "$integration" = 1 ] && [ "$scenario" = signal ]; then return 1; fi
	integration=0
}
apply_integration_locked() {
	integration=1
	case "$scenario" in
		final) selected="$second" ;;
		changed) printf '# external edit\n' >>"$config_a" ;;
		signal) abort_yaml_update ;;
		restore)
			# Fail once after an atomic canonical rewrite by the core.
			[ "$YAML_INSTALLED" != 1 ] || grep -q '^# previous$' "$config_file" ;;
	esac
}

for scenario in activation activation-change wait final replace-parent changed signal restore \
	migration migration-stopped migration-failed invalid; do
	for mode in dnsmasq-upstream redirect; do
		selected="$first" running=1 integration=0 schema=35
		case "$scenario" in migration*) schema=34 ;; esac
		[ "$scenario" != migration-stopped ] || running=0
		: >"$events"
		printf 'dns:\n  port: 53335\n# previous\n' >"$config_a"
		printf 'dns:\n  port: 53335\nschema_version: %s\n' "$schema" >"$stage"
		previous="$(yaml_file_hash "$config_a")"
		submitted="$(yaml_file_hash "$stage")"
		exec 9<"$stage"
		result=0
		(
			rc=0
			yaml_update_locked "$previous" "$submitted" "$stage" 9 || rc=$?
			[ "$config_file" = "$config_a" ] || exit 99
			log_error "result:$rc:$YAML_UPDATE_RECOVERY"
			finalize_yaml_update_process
			[ ! -e /proc/self/fd/184 ] || exit 99
			exit "$rc"
		) || result=$?
		exec 9<&-
		[ ! -e "$stage" ]
		[ "$(ls -lidn "$config_b")" = "$metadata_b" ]
		[ "$(yaml_file_hash "$config_b")" = "$hash_b" ]
		case "$scenario" in
			migration|migration-stopped)
				[ "$result" = 0 ] && grep -qx 'result:0:' "$events" || exit 1
				grep -qx normalize "$events"
				grep -qx private-stage "$events"
				ls -ldn "$config_a" | grep -Eq '^-rw-r----- +1 +0 +853 '
				grep -qx 'schema_version: 35' "$config_a"
				if [ "$scenario" = migration-stopped ]; then
					! grep -Eq '^(start|stop)$' "$events" || exit 1
				else
					grep -qx start "$events"
				fi ;;
			invalid)
				[ "$result" = 2 ]
				! grep -Eq '^(start|stop|normalize|clear:.*)$' "$events" || exit 1
				[ "$(yaml_file_hash "$config_a")" = "$previous" ] ;;
			restore|migration-failed)
				[ "$result" = 1 ]
				grep -qx 'result:1:restored' "$events"
				grep -qx start "$events"
				[ "$(yaml_file_hash "$config_a")" = "$previous" ] ;;
			*)
				[ "$result" = 1 ]
				[ "$(grep -cx stop "$events")" = 1 ]
				case "$scenario" in
					activation*) ! grep -Eq '^(sync|start)$' "$events" || exit 1 ;;
				esac
				if [ "$scenario" = signal ]; then
					[ "$(grep -cx "clear:$mode" "$events")" = 2 ]
				else
					grep -qx 'result:1:failed' "$events"
				fi
				backup="$(sed -n 's/^Preserved the previous YAML after rollback failure: //p' "$events")"
				[ "$(yaml_file_hash "$backup")" = "$previous" ]
				root_private_file "$backup"
				remove_yaml_backup "$backup"
				if [ "$scenario" = changed ] || [ "$scenario" = activation-change ]; then
					grep -qx '# external edit' "$config_a"
				else
					[ "$(yaml_file_hash "$config_a")" = "$submitted" ]
				fi
				if [ "$scenario" = replace-parent ]; then
					rm "$config_a"
					rmdir "$first"
					mv "$temporary/detached" "$first"
				fi ;;
		esac
	done
done
printf 'ok - bound YAML rollback, interrupted DNS cleanup, isolated stage upgrade and stopped saves\n'

#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"
. "$script_dir/lib/function-body.sh"
for name in official_stopped check_core_config prepare_stopped_migration migrate_active_config; do
	eval "$(function_body "$init_file" "$name")"
done
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
config_file="$test_tmp/active.yaml"
NORMALIZER_RUNTIME_DIR="$test_tmp/runtime"
running=0
reject=0
race=0
log_error() { :; }
official_running() { [ "$running" = 1 ]; }
normalizer_lock_directory_is_private() { [ -d "$NORMALIZER_RUNTIME_DIR" ]; }
snapshot_config_file() {
	cp "$1" "$2"
	SNAPSHOT_CONFIG_HASH="$(cat "$1")"
}
check_core_config_file() {
	TLS_CHECKED=1
	case "$(cat "$1")" in current) return 0 ;; old) return 3 ;; *) return 1 ;; esac
}
normalize_installer_config() {
	printf 'normalize\n' >>"$test_tmp/calls"
	[ "$reject" = 0 ] || return 1
	printf 'current\n' >"$1"
	[ "$race" = 0 ] || printf 'concurrent\n' >"$config_file"
}
install_config_candidate() {
	[ "$(cat "$config_file")" = "$2" ] || return 1
	cp "$1" "$config_file"
}

# Current configurations need no writable migration and preserve TLS state.
printf 'current\n' >"$config_file"
check_core_config
[ "$TLS_CHECKED" = 1 ]
[ ! -e "$test_tmp/calls" ]
printf 'invalid\n' >"$config_file"
if check_core_config; then exit 1; fi
[ ! -e "$test_tmp/calls" ]

# Fresh OpenWrt installation with an old YAML copied over before first enable:
# no existing migration directory or upgrade history is required.
printf 'old\n' >"$config_file"
check_core_config
[ "$(cat "$config_file")" = current ]
[ "$(wc -l <"$test_tmp/calls")" = 1 ]

printf 'old\n' >"$config_file"
running=1
if check_core_config; then exit 1; fi
[ "$(cat "$config_file")" = old ]
[ "$(wc -l <"$test_tmp/calls")" = 1 ]

running=0
reject=1
if check_core_config; then exit 1; fi
[ "$(cat "$config_file")" = old ]

reject=0
race=1
if check_core_config; then exit 1; fi
[ "$(cat "$config_file")" = concurrent ]
# Moving a restored YAML may require both schema and managed-path changes.
# Only a verified migration request (3) may enter the writable sandbox.
eval "$(function_body "$init_file" sync_yaml_managed_fields_checked)"
previous_work_dir=/etc/old
work_dir="$test_tmp"
validate_work_dir_mount_dependency() { :; }
yaml_file_hash() { cat "$1"; }
active_config_hash() { cat "$config_file"; }
sync_yaml_workdir_pattern() { sed -i 's@/etc/old@/etc/new@g' "$1"; }
check_core_config_file() {
	case "$(cat "$1")" in
		"old /etc/new") return 3 ;;
		"current /etc/new") return 0 ;;
		*) return 1 ;;
	esac
}
normalize_installer_config() {
	[ "$(cat "$1")" = 'old /etc/old' ] || return 1
	printf 'current /etc/old\n' >"$1"
	[ "$race" = 0 ] || printf 'concurrent\n' >"$config_file"
}
printf 'old /etc/old\n' >"$config_file"
if sync_yaml_managed_fields_checked; then exit 1; fi
[ "$(cat "$config_file")" = concurrent ]
race=0
printf 'old /etc/old\n' >"$config_file"
sync_yaml_managed_fields_checked
[ "$(cat "$config_file")" = 'current /etc/new' ]
printf 'ok - startup schema migration preserves current, invalid and concurrent YAML\n'

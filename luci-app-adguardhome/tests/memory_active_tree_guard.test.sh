#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"

[ -f "$init_file" ] || {
	printf 'init script not found: %s\n' "$init_file" >&2
	exit 1
}

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
tree_body="$(function_body "$init_file" memory_active_tree_valid)"
layout_body="$(function_body "$init_file" memory_active_layout_valid)"
state_body="$(function_body "$init_file" memory_state_load)"
binds_body="$(function_body "$init_file" memory_state_binds_persistent)"
load_body="$(function_body "$init_file" load_settings)"
copy_body="$(function_body "$init_file" memory_copy_live_data_locked)"

# The single-quoted pattern intentionally matches the literal production
# variable reference.
# shellcheck disable=SC2016
[ "$(printf '%s\n' "$tree_body" |
	grep -Fc 'uid853_tree_is_plain "$MEMORY_WORK_DIR"')" -eq 1 ] || {
	printf 'active RAM validation is not guarded by the plain-tree mount scan\n' >&2
	exit 1
}

printf '%s\n' "$tree_body" | grep -Fq 'memory_active_layout_valid' || exit 1
printf '%s\n' "$layout_body" | grep -Fq '[ "$found" = 1 ] || return 1' || exit 1
printf '%s\n' "$layout_body" | grep -Fq 'tree_is_mount_free "$MEMORY_WORK_DIR"' || exit 1
printf '%s\n' "$layout_body" | grep -Fq 'memory_bindings_valid "$backing"' || exit 1
if printf '%s\n' "$layout_body" | grep -Eq 'uid853_tree|find '; then
	printf 'light RAM layout validation still traverses the data tree\n' >&2
	exit 1
fi

# The copy authenticates state and folds source type checks into the conflict
# walk. The persistent target still has its own ownership and hard-link check.
for name in reconcile_core_locked memory_writeback_locked_command \
	memory_checkpoint_locked_command memory_cleanup_locked_command; do
	function_body "$init_file" "$name" | grep -Fq 'load_settings light' || exit 1
done
function_body "$init_file" memory_status | grep -Fq 'read_settings' || exit 1
printf '%s\n' "$load_body" | grep -Fq 'local MEMORY_STATE_CHECK="${1:-full}"' || exit 1
[ "$(printf '%s\n' "$load_body" |
	grep -Fc 'validate_managed_work_dir_namespace "$configured_work_dir"')" = 1 ] || exit 1
printf '%s\n' "$binds_body" | grep -Fq 'memory_state_load "${MEMORY_STATE_CHECK:-full}"' || exit 1
[ "$(printf '%s\n' "$copy_body" | grep -Fc 'memory_state_load light || exit 1')" = 1 ] || exit 1
for guard in 'memory_writeback_plan "$source" "$target" "$phase"' 'tree_is_mount_free "$MEMORY_WORK_DIR"'; do
	printf '%s\n' "$copy_body" | grep -Fq "$guard" || exit 1
done
planner="$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc"
grep -Fq 'walk(source, backing, (name, src, dst)' "$planner" || exit 1
grep -Fq "src.type != 'file' && src.type != 'directory'" "$planner" || exit 1
grep -Fq 'access(path,' "$planner" || exit 1
if printf '%s\n' "$copy_body" | grep -Fq 'memory_walk_data'; then exit 1; fi
[ "$(printf '%s\n' "$copy_body" | grep -Fc 'uid853_mounted_tree_is_writable "$target"')" = 1 ] || exit 1
if printf '%s\n' "$copy_body" | grep -Eq 'uid853_tree_is_plain|memory_active_tree_valid'; then
	printf 'live RAM source is redundantly scanned outside its full state load\n' >&2
	exit 1
fi

# The record is parsed once without shell evaluation, sed/grep subprocesses,
# or loss of duplicate-key/version/numeric/inode checks.
if printf '%s\n' "$state_body" | grep -Eq '(sed |grep |wc |eval )'; then
	printf 'RAM state loading still contains repeated text subprocesses\n' >&2
	exit 1
fi
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
(
	eval "$layout_body"
	MEMORY_WORK_DIR="$test_tmp/work"
	MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	ADGUARD_UID="$(id -u)"
	ADGUARD_GID="$(id -g)"
	mkdir -m 700 "$MEMORY_WORK_DIR" "$MEMORY_DATA_DIR"
	memory_runtime_dir_valid() { return 0; }
	memory_bindings_valid() { [ "$1" = /etc/AdGuardHome ]; }
	tree_is_mount_free() { [ "$1" = "$MEMORY_WORK_DIR" ] && [ "$nested" = 0 ]; }
	ls() {
		printf 'ls\n' >>"$test_tmp/metadata-calls"
		if [ "${partial:-0}" = 1 ]; then command ls -ldn "$MEMORY_WORK_DIR"
		else command ls "$@"; fi
	}
	memory_active_layout_valid /etc/AdGuardHome
	[ "$(cat "$test_tmp/metadata-calls")" = ls ]
	for path in "$MEMORY_WORK_DIR" "$MEMORY_DATA_DIR"; do
		chmod 755 "$path"
		if memory_active_layout_valid /etc/AdGuardHome; then exit 1; fi
		chmod 700 "$path"
	done
	partial=1
	if memory_active_layout_valid /etc/AdGuardHome; then exit 1; fi
	partial=0
	MEMORY_MOUNTS_SUSPENDED=1
	nested=1
	if memory_active_layout_valid /etc/AdGuardHome; then exit 1; fi
	nested=0
	memory_active_layout_valid /etc/AdGuardHome
)
(
	eval "$(function_body "$init_file" memory_private_state_file)"
	eval "$(grep -E '^MAX_(WORK_DIR|MEMORY_STATE)_LENGTH=' "$init_file")"
	: >"$test_tmp/sized"
	ls() { printf '%s\n' "-rw------- 1 0 0 $bytes file"; }
	bytes=4308
	memory_private_state_file "$test_tmp/sized"
	bytes=4309
	if memory_private_state_file "$test_tmp/sized"; then exit 1; fi
)
(
	eval "$(function_body "$init_file" memory_source_size_kib)"
	persistent_work_dir="$test_tmp/size"
	mkdir -p "$persistent_work_dir/data"
	root_held_tree_is_plain() { return 0; }
	tree_is_mount_free() { return 0; }
	run_bounded() {
		if [ "$3" = /bin/sh ]; then
			shift 3
			busybox ash "$@"
			return
		fi
		printf '%s\n' "$DU_OUTPUT"
		return "$DU_STATUS"
	}
	DU_STATUS=0
	DU_OUTPUT="$(printf '4096\t/proc/self/fd/8/.')"
	[ "$(memory_source_size_kib)" = 4096 ]
	DU_STATUS=7
	if memory_source_size_kib >/dev/null; then
		printf 'RAM capacity accepted a partial summary from a failed du\n' >&2
		exit 1
	fi
	DU_STATUS=0
	for DU_OUTPUT in '' 'invalid size'; do
		if memory_source_size_kib >/dev/null; then exit 1; fi
	done
	DU_OUTPUT="$(printf '0\t/proc/self/fd/8/.')"
	[ "$(memory_source_size_kib)" = 0 ]
	# Force a 64 MiB apparent size without allocating 64 MiB.
	dd if=/dev/null of="$persistent_work_dir/data/sparse.db" bs=1M seek=64 2>/dev/null
	[ "$(memory_source_size_kib)" = 65536 ]
	eval "$(function_body "$init_file" memory_capacity_available |
		sed "s@/proc/mounts@$test_tmp/mounts@g;s@/proc/meminfo@$test_tmp/meminfo@g")"
	eval "$(function_body "$init_file" querylog_tmp_ready)"
	printf 'tmpfs /tmp tmpfs rw 0 0\n' >"$test_tmp/mounts"
	printf 'MemAvailable: 1048576 kB\n' >"$test_tmp/meminfo"
	MEMORY_MIN_TMP_RESERVE_KIB=16384 MEMORY_MIN_SYSTEM_RESERVE_KIB=32768
	df() { printf 'Filesystem ...\ntmpfs 1048576 0 %s 0%% /tmp\n' "$tmp_space"; }
	log_error() { :; }
	tmp_space=32768
	if memory_capacity_available; then exit 1; fi
	tmp_space=98304
	memory_capacity_available
	tmp_space=32767
	if memory_capacity_available copied; then exit 1; fi
	tmp_space=32768
	memory_capacity_available copied
)
(
	eval "$state_body"
	MEMORY_RUNTIME_DIR="$test_tmp"
	MEMORY_STATE_FILE="${test_tmp}/state"
	SCAN_COUNT=0
	LAYOUT_COUNT=0
	IDENTITY_OK=1
	MEMORY_MOUNTS_SUSPENDED=0
	memory_runtime_dir_valid() { return 0; }
	memory_private_state_file() { [ -f "$1" ]; }
	validate_managed_work_dir_namespace() { [ "$1" = /etc/AdGuardHome ]; }
	memory_backing_identity() {
		MEMORY_IDENTITY_DEVICE=10
		MEMORY_IDENTITY_INODE=20
	}
	memory_active_tree_valid() { SCAN_COUNT=$((SCAN_COUNT + 1)); }
	memory_active_layout_valid() { LAYOUT_COUNT=$((LAYOUT_COUNT + 1)); }
	memory_binding_identities_match() {
		[ "$*" = '/etc/AdGuardHome 11 21 12 22' ] && [ "$IDENTITY_OK" = 1 ]
	}
	memory_suspended_identities_match() { memory_binding_identities_match "$@"; }
	valid_record() {
		printf '%s\n' version=4 persistent_work_dir=/etc/AdGuardHome \
			backing_device=10 backing_inode=20 persistent_data_device=11 \
			persistent_data_inode=21 memory_data_device=12 memory_data_inode=22
	}
	expect_invalid() {
		local rc=0
		memory_state_load light || rc=$?
		[ "$rc" = 2 ] && [ "$MEMORY_STATE_VALIDATED" = 0 ] || {
			printf 'malformed RAM state was accepted\n' >&2
			exit 1
		}
	}
	valid_record >"$MEMORY_STATE_FILE"
	memory_state_load light
	[ "$SCAN_COUNT:$LAYOUT_COUNT:$MEMORY_STATE_VALIDATED" = 0:1:1 ]
	[ "$MEMORY_STATE_PERSISTENT_WORK_DIR:$MEMORY_STATE_BACKING_DEVICE:$MEMORY_STATE_BACKING_INODE" = \
		/etc/AdGuardHome:10:20 ]
	memory_state_load
	[ "$SCAN_COUNT:$LAYOUT_COUNT" = 1:1 ]
	MEMORY_MOUNTS_SUSPENDED=1
	memory_state_load light
	IDENTITY_OK=0
	expect_invalid
	IDENTITY_OK=1
	MEMORY_MOUNTS_SUSPENDED=0
	for extra in version=4 memory_data_inode=22 unknown=1; do
		valid_record >"$MEMORY_STATE_FILE"
		printf '%s\n' "$extra" >>"$MEMORY_STATE_FILE"
		expect_invalid
	done
	# Unknown unterminated tails cannot bypass the key allowlist.
	valid_record >"$MEMORY_STATE_FILE"
	printf unknown=1 >>"$MEMORY_STATE_FILE"
	expect_invalid
	for pattern in 's/version=4/version=3/' 's/backing_device=10/backing_device=bad/' \
		's/backing_inode=20/backing_inode=99/' '/persistent_work_dir=/d' \
		'/memory_data_inode=/d' 's/persistent_work_dir=.*/persistent_work_dir=\/tmp\/foreign/'; do
		valid_record | sed "$pattern" >"$MEMORY_STATE_FILE"
		expect_invalid
	done
) || {
	printf 'single-read RAM state validation or scan selection failed\n' >&2
	exit 1
}

printf 'ok - lightweight RAM monitoring, single-read state and guarded copy\n'

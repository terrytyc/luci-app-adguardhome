#!/bin/sh
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_copy_live_data_locked)"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
MEMORY_ACTIVE=1
MEMORY_WORK_DIR="$temporary/ram"
MEMORY_BACKING_WORK_DIR="$temporary/backing"
MEMORY_BACKING_DATA_MOUNT="$temporary/disk"
ADGUARD_UID=853 ADGUARD_GID=853
mkdir -p "$MEMORY_WORK_DIR/data/nested dir/empty" "$MEMORY_BACKING_WORK_DIR" \
	"$MEMORY_BACKING_DATA_MOUNT" "$temporary/bin"
source="$MEMORY_WORK_DIR/data"
target="$MEMORY_BACKING_DATA_MOUNT"
printf 'same\n' >"$source/unchanged"
printf 'new!\n' >"$source/changed"
printf 'old!\n' >"$target/changed"
touch -r "$target/changed" "$source/changed"
cp -p "$source/unchanged" "$target/unchanged"
printf 'keep\n' >"$target/disk-only"
printf 'hidden\n' >"$source/.hidden"
newline_name="$(printf 'nested dir/new\nfile')"
printf 'nested\n' >"$source/$newline_name"

# Run the real file traversal and copy, isolating only mount/process checks.
memory_state_load() {
	MEMORY_STATE_PERSISTENT_WORK_DIR="$MEMORY_BACKING_WORK_DIR"
	MEMORY_STATE_BACKING_DEVICE=1 MEMORY_STATE_BACKING_INODE=2
}
memory_backing_identity() { MEMORY_IDENTITY_DEVICE=1 MEMORY_IDENTITY_INODE=2; }
memory_bindings_valid() { :; }
uid853_mounted_tree_is_writable() { :; }
official_pid() { printf '123\n'; }
official_running() { return 1; }
adguard_uid_process_exists() { return 1; }
log_error() { :; }
run_bounded() {
	shift 2
	[ "$1:$2:$3:$4:$5" = '/sbin/start-stop-daemon:-S:-c:853:853:-n' ] || return 1
	operation="$6"
	shift 6
	[ "$1" = -x ] || return 1
	executable="$2"
	shift 3
	if [ "$operation" = AGHMemorySave ]; then
		[ "${FAIL_TRANSFER:-0}" != 1 ] || return 1
		[ "$executable" = /usr/bin/rsync ] || return 1
		LC_ALL=C "$executable" --stats "$@" >"$temporary/stats"
	else
		"$executable" "$@"
	fi
}
stat_value() { sed -n "s/^$1: *//p" "$temporary/stats" | tr -cd 0-9; }
memory_copy_live_data_locked
[ "$(stat_value 'Number of regular files transferred')" = 3 ]
[ "$(cat "$target/changed")" = 'new!' ]
[ "$(cat "$target/.hidden")" = hidden ]
[ "$(cat "$target/$newline_name")" = nested ]
[ -d "$target/nested dir/empty" ]
[ "$(cat "$target/disk-only")" = keep ]

# Repeated live and stopped copies must not transfer identical files.
memory_copy_live_data_locked
[ "$(stat_value 'Number of regular files transferred')" = 0 ]
memory_copy_live_data_locked 0
[ "$(stat_value 'Literal data')" = 0 ]

# A small edit in a large file must reuse existing blocks and the same inode.
dd if=/dev/urandom of="$source/large" bs=1048576 count=8 2>/dev/null
cp -p "$source/large" "$target/large"
inode="$(ls -i "$target/large" | awk '{print $1}')"
dd if=/dev/zero of="$source/large" bs=4096 count=1 seek=1024 conv=notrunc 2>/dev/null
touch -r "$target/large" "$source/large"
memory_copy_live_data_locked
cmp "$source/large" "$target/large"
[ "$(ls -i "$target/large" | awk '{print $1}')" = "$inode" ]
[ "$(stat_value 'Matched data')" -gt 7340032 ]
[ "$(stat_value 'Literal data')" -lt 65536 ]
printf 'block delta: literal=%s matched=%s bytes\n' "$(stat_value 'Literal data')" "$(stat_value 'Matched data')"

# Appends and truncations must both converge, including after a failed attempt.
printf 'appended\n' >>"$source/large"
FAIL_TRANSFER=1
if memory_copy_live_data_locked; then exit 1; fi
FAIL_TRANSFER=0
memory_copy_live_data_locked
cmp "$source/large" "$target/large"
[ "$(stat_value 'Literal data')" -lt 65536 ]
printf 'truncated\n' >"$source/large"
memory_copy_live_data_locked 0
cmp "$source/large" "$target/large"

# Only the core numeric download naming convention is excluded, at one level.
mkdir -p "$source/filters/.999.txt123" "$source/other"
for name in .123.txt456 .123abc.txt456 .123.txt456abc .123.txt .txt456 123.txt .hidden; do
	printf 'rule\n' >"$source/filters/$name"
done
printf 'child\n' >"$source/filters/.999.txt123/child"
printf 'other\n' >"$source/other/.123.txt456"
memory_copy_live_data_locked
[ ! -e "$target/filters/.123.txt456" ]
for name in .123abc.txt456 .123.txt456abc .123.txt .txt456 123.txt .hidden .999.txt123/child; do
	cmp "$source/filters/$name" "$target/filters/$name"
done
cmp "$source/other/.123.txt456" "$target/other/.123.txt456"

# Old rules survive live write-back and failed stopped copies; only a completed
# stopped copy collects unreferenced numeric .old files and old download copies.
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_prune_stopped_data_locked)"
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_copy_stopped_data_locked)"
memory_durability_barrier() { :; }
memory_quarantine_stopped_conflicts_locked() { return 1; }
printf 'filters:\n  - id: 200\n    url: https://example.org/rules\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
for name in 100.txt.old 200.txt.old 300.txt.old custom.txt.old; do
	printf 'old\n' >"$source/filters/$name"
done
printf 'current\n' >"$source/filters/300.txt"
cp "$source/filters/.123.txt456" "$target/filters/.123.txt456"
memory_copy_live_data_locked
[ -f "$source/filters/100.txt.old" ] && [ -f "$target/filters/100.txt.old" ]
FAIL_TRANSFER=1
if memory_copy_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/100.txt.old" ] && [ -f "$target/filters/100.txt.old" ]
FAIL_TRANSFER=0
official_running() { return 0; }
if memory_prune_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/100.txt.old" ]
official_running() { return 1; }
memory_copy_stopped_data_locked
[ ! -e "$source/filters/100.txt.old" ] && [ ! -e "$target/filters/100.txt.old" ]
[ ! -e "$target/filters/.123.txt456" ] && [ -f "$source/filters/.123.txt456" ]
for name in 200.txt.old 300.txt.old custom.txt.old .123abc.txt456 .123.txt456abc; do
	cmp "$source/filters/$name" "$target/filters/$name"
done
# Escaped/encoded YAML references and missing configuration fail closed.
printf 'old\n' >"$source/filters/400.txt.old"
printf 'url: "\\x34\\x30\\x30.txt.old"\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
memory_copy_stopped_data_locked
[ -f "$source/filters/400.txt.old" ] && [ -f "$target/filters/400.txt.old" ]
rm "$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
memory_copy_stopped_data_locked
[ -f "$source/filters/400.txt.old" ] && [ -f "$target/filters/400.txt.old" ]

# Type conflicts fail without deleting disk data or nesting the wrong file.
mkdir "$target/conflict"
printf 'new\n' >"$source/conflict"
if memory_copy_live_data_locked; then exit 1; fi
[ -d "$target/conflict" ]
[ ! -e "$target/conflict/conflict" ]
printf 'ok - block-level RAM write-back reuses data and preserves failure boundaries\n'

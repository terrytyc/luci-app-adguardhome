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
	shift 6
	[ "$1" = -x ] || return 1
	executable="$2"
	shift 3
	"$executable" "$@"
}
export COPY_CALLS="$temporary/copies" COMPARE_FAILURE="$temporary/compare-failure"
cat >"$temporary/bin/cp" <<'SH'
#!/bin/sh
printf x >>"$COPY_CALLS"
exec /bin/cp "$@"
SH
cat >"$temporary/bin/cmp" <<'SH'
#!/bin/sh
[ ! -e "$COMPARE_FAILURE" ] || exit 2
exec /usr/bin/cmp "$@"
SH
chmod +x "$temporary/bin/cp" "$temporary/bin/cmp"
PATH="$temporary/bin:$PATH"
export PATH
: >"$COPY_CALLS"
memory_copy_live_data_locked
[ "$(cat "$COPY_CALLS")" = xxx ]
[ "$(cat "$target/changed")" = 'new!' ]
[ "$(cat "$target/.hidden")" = hidden ]
[ "$(cat "$target/$newline_name")" = nested ]
[ -d "$target/nested dir/empty" ]
[ "$(cat "$target/disk-only")" = keep ]

# Repeated live and stopped copies must not write identical files.
: >"$COPY_CALLS"
memory_copy_live_data_locked
memory_copy_live_data_locked 0
[ ! -s "$COPY_CALLS" ]

# Comparison errors are not treated as differences or successful write-back.
: >"$COMPARE_FAILURE"
if memory_copy_live_data_locked; then exit 1; fi
[ ! -s "$COPY_CALLS" ]
rm "$COMPARE_FAILURE"

# Type conflicts fail without putting a file inside the wrong directory.
mkdir "$target/conflict"
printf 'new\n' >"$source/conflict"
if memory_copy_live_data_locked; then exit 1; fi
[ -d "$target/conflict" ]
[ ! -e "$target/conflict/conflict" ]
printf 'ok - incremental RAM write-back skips identical bytes and preserves failure boundaries\n'

#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="$script_dir/../root/etc/init.d/AdGuardHome"
test_tmp="$(mktemp -d)"
trap 'rm -rf "$test_tmp"' EXIT
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
for name in memory_bindings_valid memory_binding_identities_match; do
	eval "$(function_body "$init_file" "$name")"
done

disk="$test_tmp/AdGuardHome"
target="$disk/data"
MEMORY_WORK_DIR="$test_tmp/work"
MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
MEMORY_STATE_VALIDATED=1
MEMORY_STATE_PERSISTENT_WORK_DIR="$disk"
mount_fixture="$test_tmp/mountinfo"
calls="$test_tmp/calls"
mkdir -p "$target" "$MEMORY_DATA_DIR" "$test_tmp/unrelated"

# Substitute the mountinfo input, retaining the combined awk predicate.
# Real directories and stat identities ensure a replacement is detected.
awk() {
	[ "$#" = 6 ] && [ "$6" = /proc/self/mountinfo ] || return 1
	printf 'awk\n' >>"$calls"
	command awk "$1" "$2" "$3" "$4" "$5" "$mount_fixture"
}
validate_managed_work_dir_namespace() { [ "$1" = "$disk" ]; }
memory_backing_identity() {
	printf 'identity\n' >>"$calls"
	MEMORY_IDENTITY_DEVICE="$(stat -c %d "$1")" &&
		MEMORY_IDENTITY_INODE="$(stat -c %i "$1")"
}
MEMORY_STATE_PERSISTENT_DATA_DEVICE="$(stat -c %d "$target")"
MEMORY_STATE_PERSISTENT_DATA_INODE="$(stat -c %i "$target")"
MEMORY_STATE_MEMORY_DATA_DEVICE="$(stat -c %d "$MEMORY_DATA_DIR")"
MEMORY_STATE_MEMORY_DATA_INODE="$(stat -c %i "$MEMORY_DATA_DIR")"

mount_record() {
	printf '%s 1 8:1 / %s rw - ext4 /dev/fixture rw\n' "$1" "$2"
}
valid_mounts() {
	# The persistent parent may itself be a managed external filesystem.
	mount_record 1 / >"$mount_fixture"
	mount_record 2 "$disk" >>"$mount_fixture"
}
expect_layout() {
	local expected="$1" actual=0
	: >"$calls"
	memory_bindings_valid "$disk" || actual=$?
	[ "$actual" = "$expected" ]
	[ "$(grep -c '^awk$' "$calls")" = 1 ]
	if [ "$expected" = 0 ]; then
		[ "$(cat "$calls")" = "$(printf 'awk\nidentity\nidentity')" ]
	else
		[ "$(cat "$calls")" = awk ]
	fi
}
reject_binding() {
	if memory_bindings_valid "$disk"; then
		printf 'memory binding accepted %s\n' "$1" >&2
		exit 1
	fi
}

valid_mounts
expect_layout 0
mount_record 3 "$target-sibling" >>"$mount_fixture"
mount_record 4 '/unrelated\040directory' >>"$mount_fixture"
mount_record 5 "$MEMORY_WORK_DIR-sibling" >>"$mount_fixture"
expect_layout 0

# Each invocation takes a fresh snapshot, including before state creation.
for root in "$target" "$MEMORY_WORK_DIR" "$MEMORY_DATA_DIR"; do
	for path in "$root" "$root/child" "$root/escaped\040child"; do
		valid_mounts
		mount_record 6 "$path" >>"$mount_fixture"
		expect_layout 1
	done
done
: >"$mount_fixture"
expect_layout 1
valid_mounts
MEMORY_STATE_VALIDATED=0
: >"$calls"
memory_bindings_valid "$disk"
[ "$(cat "$calls")" = awk ]
mount_record 7 "$target" >>"$mount_fixture"
expect_layout 1
MEMORY_STATE_VALIDATED=1

valid_mounts
if memory_bindings_valid relative; then
	printf 'binding validator accepted a relative work directory\n' >&2
	exit 1
fi
MEMORY_STATE_PERSISTENT_WORK_DIR="$test_tmp/unrelated"
reject_binding 'a record for a different work directory'
MEMORY_STATE_PERSISTENT_WORK_DIR="$disk"
for path in "$target" "$MEMORY_DATA_DIR"; do
	mv "$path" "$path.original"
	reject_binding 'a missing data directory'
	ln -s "$path.original" "$path"
	reject_binding 'a symlink targeting the recorded inode'
	rm "$path"
	mkdir "$path"
	reject_binding 'a replacement directory with another inode'
	rmdir "$path"
	mv "$path.original" "$path"
	expect_layout 0
done

# Even without a state record the write-back source cannot equal its target.
MEMORY_STATE_VALIDATED=0
MEMORY_DATA_DIR="$target"
reject_binding 'the persistent directory as its own RAM source'

printf 'ok - independent directories, fresh one-pass mount checks and v5 identity guards\n'

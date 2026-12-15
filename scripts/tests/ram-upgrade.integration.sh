#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run the packaged upgrade adapter with real bind mounts and the target ash,
# mount and umount. No previous release or network access is required.
set -Eeuo pipefail
package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../luci-app-adguardhome" && pwd -P)
runtime=${TARGET_ROOT:-${ADGUARDHOME_TEST_UCI_ROOT:-${SDK:-/root/sdk-x86-64}/staging_dir/target-x86_64_musl/root-x86}}
root=$(mktemp -d /tmp/adguardhome-ram-upgrade.XXXXXX)
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{bin,lib,proc,dev,tmp,etc/AdGuardHome}
cp -P "$runtime/lib"/*.so* "$root/lib/"
cp "${STATIC_BUSYBOX:-$(command -v busybox)}" "$root/bin/busybox-static"
chroot "$root" /bin/busybox-static --install -s /bin
rm -f "$root/bin/busybox"
cp "$runtime/bin/busybox" "$root/bin/busybox"
for applet in sh mount umount; do ln -sf busybox "$root/bin/$applet"; done
mknod "$root/dev/null" c 1 3
mknod "$root/dev/urandom" c 1 9
{
	printf 'PKG_NAME:=luci-app-adguardhome\ninclude %s/scripts/*.mk\n' "$package"
	awk '/^define / { copying=1 } copying { print } /^endef$/ { copying=0 }' "$package/Makefile"
	printf '$(info $(Package/$(PKG_NAME)/preinst))\nall:; @:\n'
} | make -s --no-print-directory -f - | sed -n '
	/^entry_metadata()/,/^bounded_private_file()/ { /^bounded_private_file()/!p; }
	/^ram_paths_compatible()/,/^AGH_UPGRADE_STOP$/ { /^AGH_UPGRADE_STOP$/!p; }
' >"$root/adapter"

awk '
	/^memory_(state_load|active_layout_valid|active_tree_valid|bindings_valid|binding_identities_match|release_legacy_aliases|deactivate_locked|remove_active_tree|stop_error|private_state_file|runtime_dir_valid)\(\)/ { copying=1 }
	copying { print }
	/^[})]$/ { copying=0 }
' "$package/root/etc/init.d/AdGuardHome" >"$root/v5"

cat >"$root/run" <<'TEST'
#!/bin/sh
set -eu
export PATH=/bin
holder=$1 fault=$2
PKG_UPGRADE=1 MEMORY_ACTIVE=1 MEMORY_STATE_VALIDATED=1 service_enabled=1 memory_requested=1
MEMORY_RUNTIME_DIR=/tmp/luci-app-adguardhome-memory
MEMORY_WORK_DIR=$MEMORY_RUNTIME_DIR/work
MEMORY_DATA_DIR=$MEMORY_WORK_DIR/data
MEMORY_BACKING_DATA_MOUNT=$MEMORY_RUNTIME_DIR/backing-data
MEMORY_STATE_FILE=$MEMORY_RUNTIME_DIR/state
persistent_work_dir=/etc/AdGuardHome
MEMORY_STATE_PERSISTENT_WORK_DIR=$persistent_work_dir
MEMORY_BACKING_WORK_DIR=$persistent_work_dir
disk=$persistent_work_dir/data
park=$MEMORY_RUNTIME_DIR/legacy-overlay
agh_receipt=/tmp/receipt
mkdir -p "$MEMORY_DATA_DIR" "$MEMORY_BACKING_DATA_MOUNT"
printf 'statistics:\n  dir_path: ""\n' >"$persistent_work_dir/AdGuardHome.yaml"
chmod 0700 "$MEMORY_BACKING_DATA_MOUNT"
chmod 0710 "$MEMORY_RUNTIME_DIR"
chown 0:853 "$MEMORY_RUNTIME_DIR"
chmod 0700 "$MEMORY_WORK_DIR" "$MEMORY_DATA_DIR"
chown 853:853 "$MEMORY_WORK_DIR" "$MEMORY_DATA_DIR"
echo ram >"$MEMORY_DATA_DIR/sentinel"
echo disk >"$disk/sentinel"
# Model the v4 coordinator's proof of the original inodes. The script under
# test must also check mount topology, not merely the inode currently visible.
read_settings() { return 0; }
official_running() { return 1; }
adguard_uid_process_exists() { return 1; }
log_error() { echo "$*" >/tmp/recovery-error; }
memory_runtime_dir_valid() { [ -d "$MEMORY_RUNTIME_DIR" ]; }
memory_private_state_file() { root_private_file "$1"; }
memory_backing_identity() {
	MEMORY_IDENTITY_DEVICE=$(stat -c %d "$1")
	MEMORY_IDENTITY_INODE=$(stat -c %i "$1")
}
memory_suspended_identities_match() {
	[ "$(stat -c '%d:%i' "$1/data")" = "$2:$3" ] &&
		[ "$(stat -c '%d:%i' "$MEMORY_DATA_DIR")" = "$4:$5" ]
}
path_is_exact_mountpoint() { awk -v p="$1" '$5 == p { n++ } END { exit n != 1 }' /proc/self/mountinfo; }
tree_has_no_nested_mounts() { awk -v p="$1/" 'index($5,p) == 1 { exit 1 }' /proc/self/mountinfo; }
tree_is_mount_free() { ! path_is_exact_mountpoint "$1" && tree_has_no_nested_mounts "$1"; }
memory_bindings_valid() {
	[ "$disk" -ef "$MEMORY_DATA_DIR" ] && path_is_exact_mountpoint "$disk" &&
		path_is_exact_mountpoint "$MEMORY_BACKING_DATA_MOUNT" &&
		[ "$(stat -c '%d:%i' "$MEMORY_BACKING_DATA_MOUNT")" = "$MEMORY_STATE_PERSISTENT_DATA_DEVICE:$MEMORY_STATE_PERSISTENT_DATA_INODE" ]
}
memory_copy_stopped_data_locked() {
	[ "$fault" != write ] && cp "$MEMORY_DATA_DIR/sentinel" "$MEMORY_BACKING_DATA_MOUNT/sentinel"
}
memory_restore_data_bindings_after_suspend_failure() {
	if ! path_is_exact_mountpoint "$MEMORY_BACKING_DATA_MOUNT"; then
		mkdir -p "$MEMORY_BACKING_DATA_MOUNT" && mount -o bind "$disk" "$MEMORY_BACKING_DATA_MOUNT" || return 1
	fi
	mount -o bind "$MEMORY_DATA_DIR" "$disk"
}
MEMORY_STATE_BACKING_DEVICE=$(stat -c %d "$persistent_work_dir")
MEMORY_STATE_BACKING_INODE=$(stat -c %i "$persistent_work_dir")
MEMORY_STATE_PERSISTENT_DATA_DEVICE=$(stat -c %d "$disk")
MEMORY_STATE_PERSISTENT_DATA_INODE=$(stat -c %i "$disk")
MEMORY_STATE_MEMORY_DATA_DEVICE=$(stat -c %d "$MEMORY_DATA_DIR")
MEMORY_STATE_MEMORY_DATA_INODE=$(stat -c %i "$MEMORY_DATA_DIR")
cat >"$MEMORY_STATE_FILE" <<EOF
version=4
persistent_work_dir=$persistent_work_dir
backing_device=$MEMORY_STATE_BACKING_DEVICE
backing_inode=$MEMORY_STATE_BACKING_INODE
persistent_data_device=$MEMORY_STATE_PERSISTENT_DATA_DEVICE
persistent_data_inode=$MEMORY_STATE_PERSISTENT_DATA_INODE
memory_data_device=$MEMORY_STATE_MEMORY_DATA_DEVICE
memory_data_inode=$MEMORY_STATE_MEMORY_DATA_INODE
EOF
cp "$MEMORY_STATE_FILE" /tmp/original
chmod 0600 "$MEMORY_STATE_FILE"
mount -o bind "$disk" "$MEMORY_BACKING_DATA_MOUNT"
if [ "$fault" = replacement ]; then
	mv "$disk" "$persistent_work_dir/original"
	mkdir "$disk"
	echo replacement >"$disk/sentinel"
fi
mount -o bind "$MEMORY_DATA_DIR" "$disk"
memory_bindings_valid
. /adapter
case "$holder" in cwd|both) cd "$disk" ;; esac
case "$holder" in fd|both) exec 9<"$MEMORY_BACKING_DATA_MOUNT" ;; esac
if [ "$fault" = retry ]; then
	# APK has replaced the coordinator without migrating the stopped v4
	# generation. A failed repair must leave the receipt absent.
	. /v5
	ADGUARD_UID=853 ADGUARD_GID=853 MAX_MEMORY_STATE_LENGTH=4096
	uid853_tree_is_plain() { return 0; }
	validate_managed_work_dir_namespace() { return 0; }
	validate_work_dir_mount_dependency() { return 0; }
	run_locked() ( "$@" )
	if memory_state_load full; then exit 1; fi
	official_running() { return 0; }
	if run_locked agh_retry_v4_locked; then exit 1; fi
	official_running() { return 2; }
	if run_locked agh_retry_v4_locked; then exit 1; fi
	official_running() { return 1; }
	sed 's/^persistent_data_inode=.*/persistent_data_inode=0/' /tmp/original >"$MEMORY_STATE_FILE"
	if run_locked agh_retry_v4_locked; then exit 1; fi
	cat /tmp/original >"$MEMORY_STATE_FILE"
	[ ! -e "$agh_receipt" ] && [ "$disk" -ef "$MEMORY_DATA_DIR" ] || exit 1
	memory_copy_stopped_data_locked() { cp "$MEMORY_DATA_DIR/sentinel" "$disk/sentinel"; }
	read_settings() { memory_state_load light; }
	. /adapter
	[ ! -e "$agh_receipt" ] && [ "$(cat "$disk/sentinel")" = disk ] || exit 1
	memory_state_load full
	fault=none
	echo "ok - v5 retry validates v4, withholds receipt until real checkpoint ($holder)"
fi
if [ "$fault" = publish ]; then mv() { : >/tmp/publish-attempt; return 1; }; fi
if [ "$fault" = none ]; then
	memory_deactivate_locked
	cmp -s "$MEMORY_STATE_FILE" "$agh_receipt"
	sed '1cversion=5' /tmp/original | cmp -s - "$MEMORY_STATE_FILE"
	tree_is_mount_free "$disk"
	[ "$(cat "$disk/sentinel")" = ram ]
	case "$holder" in cwd|both) [ . -ef "$park" ] && path_is_exact_mountpoint "$park" || exit 1 ;; *) [ ! -e "$park" ] ;; esac
	case "$holder" in fd|both) [ /proc/self/fd/9 -ef "$disk" ] && path_is_exact_mountpoint "$MEMORY_BACKING_DATA_MOUNT" || exit 1 ;; *) [ ! -e "$MEMORY_BACKING_DATA_MOUNT" ] ;; esac
else
	if memory_deactivate_locked; then exit 1; fi
	cmp -s /tmp/original "$MEMORY_STATE_FILE"
	[ "$(cat "$MEMORY_DATA_DIR/sentinel")" = ram ]
	if [ "$fault" = replacement ]; then
		[ -s /tmp/recovery-error ]
		tree_is_mount_free "$disk"
		[ "$(cat "$disk/sentinel")" = replacement ]
	else
		[ ! -e /tmp/recovery-error ]
		memory_bindings_valid
		[ ! -e "$park" ]
		[ "$fault" != publish ] || [ -e /tmp/publish-attempt ]
	fi
fi
# A v5 stop must checkpoint even when an old shell still holds one of the
# aliases. Once the holder exits, the same stop must be able to finish.
if [ "$fault" = none ]; then
	. /v5
	memory_copy_stopped_data_locked() { cp "$MEMORY_DATA_DIR/sentinel" "$disk/sentinel"; }
	uid853_tree_is_plain() { return 0; }
	validate_managed_work_dir_namespace() { return 0; }
	validate_work_dir_mount_dependency() { return 0; }
	querylog_recover_stopped() { return 0; }
	sync_official_uci() { return 0; }
	persistent_config_file=$persistent_work_dir/AdGuardHome.yaml
	ADGUARD_UID=853 ADGUARD_GID=853 MAX_MEMORY_STATE_LENGTH=4096
	memory_state_load full
	# Re-run pre-upgrade against an already migrated v5 generation with
	# a conflicting YAML. No original stop or process sweep is safe.
	guard_rc=0
	printf 'statistics:\n  <<: {dir_path: /etc/AdGuardHome/data}\n' >"$persistent_config_file"
	( . /adapter ) || guard_rc=$?
	[ "$guard_rc" = 126 ] || exit 1
	: >"$persistent_config_file"
	echo after-upgrade >"$MEMORY_DATA_DIR/sentinel"
	if [ "$holder" != none ]; then
		if memory_deactivate_locked 2>/tmp/stop-error; then exit 1; fi
		grep -Fq 'old v4 directory still in use' /tmp/stop-error
		[ "$(cat "$disk/sentinel")" = after-upgrade ]
		cmp -s "$MEMORY_STATE_FILE" "$agh_receipt"
		memory_state_load full
		cd /
		exec 9<&-
	fi
	memory_deactivate_locked
	[ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$disk/sentinel")" = after-upgrade ]
fi
for partial in "$MEMORY_RUNTIME_DIR"/.state.*; do
	[ ! -e "$partial" ] || exit 1
done
echo "ok - v4 RAM migration holder=$holder fault=$fault"
TEST

# A fresh mount namespace per case also isolates the deliberately busy FDs.
scenario() {
	timeout 15s unshare --mount --fork --kill-child bash -ec '
		mount --make-rprivate /
		mount --bind "$1" "$1"
		mount -t proc proc "$1/proc"
		mount -t tmpfs tmpfs "$1/tmp"
		mount -t tmpfs tmpfs "$1/etc/AdGuardHome"
		mkdir "$1/etc/AdGuardHome/data"
		exec chroot "$1" /bin/sh /run "$2" "$3"
	' test "$root" "$1" "$2"
}
for holder in none cwd fd both; do
	scenario "$holder" none
	scenario "$holder" publish
	scenario "$holder" retry
done
scenario both write
scenario none replacement

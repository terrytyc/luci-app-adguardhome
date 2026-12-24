#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run the 4.x stop/checkpoint/resume protocol in an isolated mount namespace.
# The production layout and byte comparisons run under the target ucode.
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
chmod 0755 "$root"
mkdir -p "$root"/{sbin,usr/bin,usr/lib/ucode}
cp -P "$runtime/usr/lib"/*.so* "$root/usr/lib/"
cp "$runtime/usr/lib/ucode/fs.so" "$root/usr/lib/ucode/"
cp "$runtime/usr/bin/ucode" "$root/usr/bin/"
ln -s /bin/busybox "$root/sbin/start-stop-daemon"
cp "$package/root/usr/share/luci-app-adguardhome/ram-runtime.uc" "$root/ram-runtime.uc"
printf 'root:x:0:0:root:/root:/bin/sh\nadguardhome:x:853:853:AdGuard Home:/:/bin/false\n' > "$root/etc/passwd"
printf 'root:x:0:\nadguardhome:x:853:\n' > "$root/etc/group"
. "$package/tests/lib/function-body.sh"
init_source "$package/root/etc/init.d/AdGuardHome" >"$root/init.expanded"
for fn in entry_metadata root_private_file root_private_directory memory_state_load \
	memory_bindings_valid memory_runtime_dir_valid memory_private_state_file \
	memory_paths_verified ram_paths_compatible stop_wrapper_locked memory_resume_checkpoint; do
	function_body "$root/init.expanded" "$fn" >>"$root/checkpoint"
done
cat >"$root/service" <<'SH'
#!/bin/sh
[ "$1" = stop ] && [ ! -e /tmp/fail-stop ] && touch /tmp/stopped
SH
chmod 0755 "$root/service"

cat >"$root/run" <<'TEST'
#!/bin/sh
set -eu
export PATH=/bin:/sbin:/usr/bin
. /checkpoint
holder=$1 fault=$2
AGH_PLUGIN_UPGRADE=1 MEMORY_ACTIVE=1 service_enabled=1 memory_requested=1
OFFICIAL_SERVICE=/service RAM_RUNTIME_HELPER=/ram-runtime.uc
ADGUARD_UID=853 ADGUARD_GID=853 MAX_MEMORY_STATE_LENGTH=4096
MEMORY_RUNTIME_DIR=/tmp/luci-app-adguardhome-memory
MEMORY_WORK_DIR=$MEMORY_RUNTIME_DIR/work
MEMORY_DATA_DIR=$MEMORY_WORK_DIR/data
MEMORY_STATE_FILE=$MEMORY_RUNTIME_DIR/state
persistent_work_dir=/etc/AdGuardHome
MEMORY_BACKING_WORK_DIR=$persistent_work_dir
disk=$persistent_work_dir/data
YAML_JOB_RUNTIME_DIR=/tmp/gate
checkpoint=$YAML_JOB_RUNTIME_DIR/ram-checkpoint
proof=$YAML_JOB_RUNTIME_DIR/ram-resume
gate=$YAML_JOB_RUNTIME_DIR/removing
umask 077
mkdir -p "$MEMORY_DATA_DIR" "$disk" "$YAML_JOB_RUNTIME_DIR"
touch "$gate"
printf 'statistics:\n  dir_path: ""\n' >"$persistent_work_dir/AdGuardHome.yaml"
echo ram >"$MEMORY_DATA_DIR/sentinel"
echo disk >"$disk/sentinel"
chmod 0710 "$MEMORY_RUNTIME_DIR"
chown 0:853 "$MEMORY_RUNTIME_DIR"
chown -R 853:853 "$MEMORY_WORK_DIR" "$disk"
cat >"$MEMORY_STATE_FILE" <<EOF
version=5
persistent_work_dir=$persistent_work_dir
backing_device=$(stat -c %d "$persistent_work_dir")
backing_inode=$(stat -c %i "$persistent_work_dir")
persistent_data_device=$(stat -c %d "$disk")
persistent_data_inode=$(stat -c %i "$disk")
memory_data_device=$(stat -c %d "$MEMORY_DATA_DIR")
memory_data_inode=$(stat -c %i "$MEMORY_DATA_DIR")
EOF
cp "$MEMORY_STATE_FILE" /tmp/original

# Other coordinator subsystems are covered by package-lifecycle. Provide
# deterministic failure points around the real stop and resume decisions.
querylog_prepare_stop() { return 0; }
querylog_recover_stopped() { return 0; }
querylog_tmp_ready() { return 0; }
validate_work_dir() { [ "$1" = "$persistent_work_dir" ]; }
validate_work_dir_mount_dependency() { [ "$fault" != missing-volume ]; }
load_settings() { memory_state_load light || return 1; }
memory_restart_space() {
	[ "$1" = upgrade ] || return 1
	[ "$fault" != shortfall ] || return 3
}
clear_recorded_integration_locked() { touch /tmp/dns-touched; [ "$fault" != dns ]; }
memory_verify_running_mount() { [ "$fault" != foreign-mount ]; }
wait_for_core_stopped() { [ -f /tmp/stopped ]; }
official_stopped() { [ -f /tmp/stopped ] && [ ! -e /tmp/restarted ]; }
adguard_uid_process_exists() { [ -e /tmp/writer ]; }
run_bounded() { shift 2; "$@"; }
log_error() { printf '%s\n' "$*" >/tmp/error; }
memory_copy_stopped_data_locked() {
	official_stopped && ! adguard_uid_process_exists && [ "$fault" != write ] || return 1
	echo copy >>/tmp/writes
	cp -p "$MEMORY_DATA_DIR/sentinel" "$disk/sentinel" || return 1
	case "$fault" in
		late-writer) touch /tmp/writer ;;
		restarted) touch /tmp/restarted ;;
		replaced) mv "$disk" "$disk.old"; mkdir "$disk"; echo replacement >"$disk/sentinel" ;;
		overlay) mount -o bind "$disk" "$disk" ;;
	esac
}

memory_state_load light
case "$holder" in cwd|both) cd "$MEMORY_DATA_DIR" ;; esac
case "$holder" in fd|both) exec 9<"$disk" ;; esac
case "$fault" in
	writer) touch /tmp/writer ;;
	stop) touch /tmp/fail-stop ;;
	invalid-gate) echo invalid >"$gate" ;;
	publish) ln -s /tmp/never-write "$checkpoint" ;;
	disk-path) printf 'statistics:\n  dir_path: /etc/AdGuardHome/data\n' >"$persistent_work_dir/AdGuardHome.yaml" ;;
	legacy) sed -i 's/version=5/version=4/' "$MEMORY_STATE_FILE" ;;
esac
case "$fault" in
	shortfall|dns|foreign-mount|writer|stop|invalid-gate|disk-path|legacy|write|late-writer|restarted|replaced|overlay|publish)
		if stop_wrapper_locked 0; then echo "unsafe checkpoint: $fault"; exit 1; fi
		if [ "$fault" = shortfall ]; then [ ! -e /tmp/stopped ] && [ ! -e /tmp/dns-touched ] || exit 1; fi
		[ ! -e "$checkpoint" ] && [ ! -e /tmp/never-write ] || exit 1
		case "$fault" in
			shortfall|dns|foreign-mount|writer|stop|invalid-gate|disk-path|legacy|write)
				[ ! -e /tmp/writes ] && [ "$(cat "$disk/sentinel")" = disk ] || exit 1 ;;
			replaced) [ "$(cat "$disk/sentinel")" = replacement ] || exit 1 ;;
			*) [ "$(cat /tmp/writes)" = copy ] || exit 1 ;;
		esac
		;;
	*)
		stop_wrapper_locked 0
		root_private_file "$checkpoint"
		cmp -s "$MEMORY_STATE_FILE" "$checkpoint"
		cmp -s "$disk/sentinel" "$MEMORY_DATA_DIR/sentinel"
		mv "$checkpoint" "$proof"
		case "$fault" in
			resume-gate) rm "$gate" ;;
			stale-proof) echo stale >>"$proof" ;;
			public-proof) chmod 0644 "$proof" ;;
			resume-writer) touch /tmp/writer ;;
			resume-running) touch /tmp/restarted ;;
			resume-overlay) mount -o bind "$MEMORY_DATA_DIR" "$MEMORY_DATA_DIR" ;;
			edit) echo bad >"$disk/sentinel" ;;
			extra) touch "$disk/extra" ;;
			link) ln "$disk/sentinel" /etc/AdGuardHome/alias ;;
			missing-volume|none) ;;
			*) exit 1 ;;
		esac
		if [ "$fault" = none ]; then
			memory_resume_checkpoint
			[ ! -e "$proof" ]
			if memory_resume_checkpoint; then echo 'proof was reused'; exit 1; fi
			case "$holder" in cwd|both) [ . -ef "$MEMORY_DATA_DIR" ] || exit 1 ;; esac
			case "$holder" in fd|both) [ /proc/self/fd/9 -ef "$disk" ] || exit 1 ;; esac
		elif memory_resume_checkpoint; then
			echo "unsafe resume: $fault"; exit 1
		fi
		[ "$(cat /tmp/writes)" = copy ] || exit 1
		;;
esac
[ "$fault" = legacy ] || cmp -s /tmp/original "$MEMORY_STATE_FILE"
[ "$(cat "$MEMORY_DATA_DIR/sentinel")" = ram ]
echo "ok - RAM generation handoff holder=$holder fault=$fault"
TEST

scenario() {
	local backing
	backing=$(mktemp -d "$root/storage.XXXXXX")
	chmod 0755 "$backing"
	timeout 15s unshare --mount --fork --kill-child bash -ec '
		mount --make-rprivate /
		mount --bind "$1" "$1"
		mount -t proc proc "$1/proc"
		mount -t tmpfs tmpfs "$1/tmp"
		mount --bind "$4" "$1/etc/AdGuardHome"
		exec chroot "$1" /bin/sh /run "$2" "$3"
	' test "$root" "$1" "$2" "$backing"
}
for holder in none cwd fd both; do
	scenario "$holder" none
	scenario "$holder" publish
done
for fault in shortfall dns foreign-mount writer stop invalid-gate disk-path legacy write late-writer \
	restarted replaced overlay resume-gate stale-proof public-proof resume-writer \
	resume-running resume-overlay edit extra link missing-volume; do
	scenario both "$fault"
done

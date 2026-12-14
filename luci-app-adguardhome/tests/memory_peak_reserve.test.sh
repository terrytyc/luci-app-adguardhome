#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="$here/../root/etc/init.d/AdGuardHome"
. "$here/lib/function-body.sh"
root="$(mktemp -d /tmp/agh-memory-peak.XXXXXX)"
trap 'rm -rf -- "$root"' EXIT
for fn in entry_metadata root_private_file root_private_directory \
	memory_verify_running_mount memory_prepare_or_fallback_locked; do
	eval "$(function_body "$init_file" "$fn")"
done
for fn in memory_record_core_peak memory_capacity_available; do
	eval "$(function_body "$init_file" "$fn" | sed "s@/proc/@$root/proc/@g")"
done
NORMALIZER_RUNTIME_DIR=$root/private
MEMORY_RUNTIME_DIR=$root/ram
MEMORY_STATE_FILE=$MEMORY_RUNTIME_DIR/state
MEMORY_MIN_TMP_RESERVE_KIB=16384
MEMORY_MIN_SYSTEM_RESERVE_KIB=32768
MEMORY_ACTIVE=1
peak_file=$NORMALIZER_RUNTIME_DIR/core-peak-kib
mkdir -m 0700 "$NORMALIZER_RUNTIME_DIR" "$root/proc" "$root/proc/123"
printf 'tmpfs /tmp tmpfs rw 0 0\n' >"$root/proc/mounts"
printf 'VmRSS:\t12345 kB\nVmHWM:\t 106824 kB\n' >"$root/proc/123/status"
official_pid() { echo 123; }
official_core_pids() { OFFICIAL_SOCKET_PIDS=" 123"; }
official_memory_data_mount_visible() { return "${test_visibility:-0}"; }
querylog_tmp_ready() { :; }
log_error() { :; }
memory_source_size_kib() { echo 27920; }
df() { printf 'Filesystem ...\ntmpfs 1048576 0 900000 0%% /tmp\n'; }
available() { printf 'MemAvailable: %s kB\n' "$1" >"$root/proc/meminfo"; }

# A write-back probe, a vanished writer and a rejected identity must not
# train the reserve. A verified stop captures VmHWM, not its current RSS.
memory_verify_running_mount 123
if test_visibility=1 memory_verify_running_mount 123 stop; then exit 1; fi
[ ! -e "$peak_file" ]
available 60688
memory_capacity_available
memory_verify_running_mount 123 stop
root_private_file "$peak_file"
[ "$(cat "$peak_file")" = 106824 ]
available 142935
if memory_capacity_available; then exit 1; fi
available 142936
memory_capacity_available
available 115015
if memory_capacity_available copied; then exit 1; fi
available 115016
memory_capacity_available copied

# Low memory while tmpfs still has ample room must select the safe local
# fallback and preserve the user's original RAM request for a later retry.
service_enabled=1 memory_requested=1 MEMORY_ACTIVE=0
persistent_work_dir=$root/disk
persistent_config_file=$persistent_work_dir/AdGuardHome.yaml
memory_prepare_runtime_locked() { memory_capacity_available; }
memory_discard_incomplete_runtime_locked() { :; }
tree_is_mount_free() { :; }
validate_work_dir_mount_dependency() { :; }
available 120000
memory_prepare_or_fallback_locked
[ "$MEMORY_ACTIVE:$memory_requested" = 0:1 ]
[ "$work_dir" = "$persistent_work_dir" ] && [ "$config_file" = "$persistent_config_file" ]

# The last verified core replaces the old sample. Corrupt, non-private or
# linked hints cannot relax the floor, force a huge reserve or redirect IO.
MEMORY_ACTIVE=1
printf 'VmHWM: 4096 kB\n' >"$root/proc/123/status"
memory_verify_running_mount 123 stop
[ "$(cat "$peak_file")" = 4096 ]
available 60687
if memory_capacity_available; then exit 1; fi
available 60688
for bad in 0 012345678 1234567890 99999999999999999999 -1 'x+200000'; do
	printf '%s\n' "$bad" >"$peak_file"
	memory_capacity_available
done
printf '106824\n' >"$peak_file"
chmod 0644 "$peak_file"
memory_capacity_available
mv "$peak_file" "$root/other"
ln -s "$root/other" "$peak_file"
memory_verify_running_mount 123 stop
memory_capacity_available
[ "$(cat "$root/other")" = 106824 ]
echo 'ok - authenticated prior core peak, pre/post RAM checks and safe low-memory fallback'

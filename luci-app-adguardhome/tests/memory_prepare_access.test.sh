#!/bin/sh
# rc.common does not enable nounset; real YAML helpers accept omitted arguments.
set -e

# Exercise real uid permissions, rsync and bind mounts without changing the host's
# mount namespace. These are test-host tools, never runtime dependencies.
if [ "${ADGUARDHOME_TEST_PRIVATE_MOUNTS:-0}" != 1 ]; then
	if [ "$(id -u)" != 0 ] || ! command -v unshare >/dev/null 2>&1 ||
	   [ ! -x /usr/bin/setpriv ] ||
	   ! command -v busybox >/dev/null 2>&1 || ! unshare -m -- true 2>/dev/null; then
		printf 'skip - real RAM preparation needs root, unshare, setpriv and BusyBox\n'
		exit 0
	fi
	exec unshare -m -- env ADGUARDHOME_TEST_PRIVATE_MOUNTS=1 busybox ash "$0" "$@"
fi
/bin/mount --make-rprivate /

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
test_tmp="$(mktemp -d /tmp/agh-memory-access.XXXXXX)"
cleanup() {
	local target
	for target in "$test_tmp"/*/AdGuardHome*/data "$test_tmp"/*/ram/backing-data; do
		path_is_exact_mountpoint "$target" && /bin/umount "$target" || true
	done
	# Never recurse through a mount if an assertion or unmount failed.
	tree_is_mount_free "$test_tmp" && rm -rf "$test_tmp"
}
trap cleanup EXIT HUP INT TERM
awk -v helper_dir="$script_dir/../scripts" \
	-f "$script_dir/../scripts/expand-helpers.awk" \
	"$script_dir/../root/etc/init.d/AdGuardHome" >"$test_tmp/init"
# shellcheck disable=SC1090
. "$test_tmp/init"
chmod 0755 "$test_tmp"
if [ -n "${UCODE:-}" ]; then
	# The SDK may be in /root. Make only the target interpreter, libraries
	# and planner reachable for the production unprivileged walk.
	runtime="$test_tmp/ucode-runtime"
	mkdir -m 0755 "$runtime" "$runtime/modules"
	cp -a "$ADGUARDHOME_TEST_UCI_ROOT/lib" "$runtime/lib"
	cp -P "$ADGUARDHOME_TEST_UCI_ROOT"/usr/lib/*.so* "$runtime/lib/"
	cp "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode/fs.so" "$runtime/modules/"
	mkdir -m 0755 "$runtime/modules/luci"
	cp "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode/luci/core.so" "$runtime/modules/luci/"
	cp "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode/digest.so" "$runtime/modules/"
	cp "$UCODE" "$runtime/ucode"
	cp "$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" "$runtime/guard.uc"
	cp "$script_dir/../root/usr/share/luci-app-adguardhome/ram-runtime.uc" "$runtime/ram-runtime.uc"
	RAM_RUNTIME_HELPER="$runtime/ram-runtime.uc"
	chmod 0755 "$runtime/lib" "$runtime/ucode"
	chmod 0644 "$runtime/"*.uc
else
	. "$script_dir/lib/memory-plan.sh"
fi

# The host may not have an adguardhome passwd entry or ash as /bin/sh. Preserve
# the production command and numeric credentials while adapting just that
# launcher; all scans, copies, chmods and mounts below execute for real.
run_bounded() {
	local executable operation=""
	shift 2
	if [ "$1" = /usr/bin/ucode ]; then
		[ -n "${UCODE:-}" ] || return 125
		shift
		"$runtime/lib/ld-musl-x86_64.so.1" --library-path "$runtime/lib" \
			"$runtime/ucode" -L "$runtime/modules" "$@"
		return
	fi
	if [ "$1" = /sbin/start-stop-daemon ]; then
		shift
		while [ "$1" != -x ]; do
			[ "$1" != -n ] || operation="$2"
			shift
		done
		executable="$2"
		shift 3
		if [ "$operation" = AGHDataAccess ]; then
			[ "$executable:$1:$2" = "/usr/bin/ucode:$RAM_RUNTIME_HELPER:writable" ] || return 1
			printf '%s\n' "$3" >>"$test_tmp/access"
			[ "${TEST_FAIL_SCAN:-0}" != 1 ] || [ "$3" != "$persistent_work_dir/data" ] || return 1
			[ "${TEST_FAIL_ACCESS:-0}" != 1 ] || [ "$3" != "$MEMORY_WORK_DIR" ] || return 1
			if [ -n "${UCODE:-}" ]; then
				shift
				set -- --library-path "$runtime/lib" "$runtime/ucode" -L "$runtime/modules" \
					"$runtime/ram-runtime.uc" "$@"
				executable="$runtime/lib/ld-musl-x86_64.so.1"
			else
				# No SDK in --light. Simulate the uid/owner/mode/link checks.
				executable=/usr/bin/find
				set -- "$3" -xdev \( ! -uid "$ADGUARD_UID" -o ! -gid "$ADGUARD_GID" -o \
					! \( -type f -perm -0600 -links 1 -o -type d -perm -0700 \) \) -exec false {} +
			fi
		fi
		if [ "$operation" = AGHDataScan ]; then
			printf '%s\n' "$4" >>"$test_tmp/scans"
			[ "${TEST_FAIL_RETIRE:-0}" != 1 ] || [ "$4" != "$MEMORY_WORK_DIR" ] || return 125
		fi
		if [ "$operation" = AGHDataPlan ]; then
			if [ "$executable" = /usr/bin/ucode ]; then
				printf '%s\n' "$5" >>"$test_tmp/scans"
				shift
				set -- --library-path "$runtime/lib" "$runtime/ucode" -L "$runtime/modules" \
					"$runtime/guard.uc" "$@"
				executable="$runtime/lib/ld-musl-x86_64.so.1"
			else
				printf '%s\n' "$4" >>"$test_tmp/scans"
			fi
		fi
		[ "$operation" != AGHMemoryCopy ] || [ "${TEST_FAIL_COPY:-0}" != 1 ] || return 1
		[ "$operation" != AGHMemorySave ] || [ "${TEST_FAIL_COPY:-0}" != 1 ] || return 1
		[ "$operation" != AGHDataPrune ] || [ "${TEST_FAIL_PRUNE:-0}" != 1 ] || return 1
		if [ "$executable" = /bin/sh ]; then
			set -- busybox ash "$@"
		else
			set -- "$executable" "$@"
		fi
		/usr/bin/setpriv --reuid="$ADGUARD_UID" --regid="$ADGUARD_GID" --clear-groups "$@"
	elif [ "$1" = /bin/sh ]; then
		shift
		busybox ash "$@"
	else
		"$@"
	fi
}
validate_managed_work_dir_namespace() {
	case "$1" in "$test_tmp"/*/AdGuardHome|"$test_tmp"/*/AdGuardHome-*) return 0 ;; esac
	return 1
}
official_running() { return 1; }
adguard_uid_process_exists() { return 1; }
memory_capacity_available() { [ "${1:-}" != copied ] || [ "${TEST_CAPACITY_DROP:-0}" != 1 ]; }
querylog_before_writeback() { [ "${TEST_FAIL_CAPACITY:-0}" = 0 ]; }
memory_durability_barrier() { return 0; }
clear_recorded_integration_locked() { return 0; }
sync_official_uci() { load_active_tls_access; }
log_error() { :; }

set_fixture() {
	local scenario="$1"
	mkdir -m 0755 "$test_tmp/$scenario"
	persistent_work_dir="$test_tmp/$scenario/AdGuardHome"
	persistent_config_file="$persistent_work_dir/AdGuardHome.yaml"
	mkdir -m 0700 "$persistent_work_dir"
	printf 'dns:\n  port: 53335\n' >"$persistent_config_file"
	chmod 0600 "$persistent_config_file"
	MEMORY_RUNTIME_DIR="$test_tmp/$scenario/ram"
	MEMORY_WORK_DIR="$MEMORY_RUNTIME_DIR/work"
	MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	MEMORY_STATE_FILE="$MEMORY_RUNTIME_DIR/state"
	MEMORY_ACTIVE=0
	MEMORY_BACKING_WORK_DIR=""
	MEMORY_STATE_VALIDATED=0
	memory_requested=1
	TEST_FAIL_COPY=0
	TEST_FAIL_PRUNE=0
	TEST_FAIL_SCAN=0
	TEST_FAIL_ACCESS=0
	: >"$test_tmp/scans"
	: >"$test_tmp/access"
}
assert_private_owner() {
	local metadata mode links owner group remainder
	metadata="$(LC_ALL=C ls -ldn "$1")"
	read -r mode links owner group remainder <<-EOF
	$metadata
	EOF
	[ "$mode:$owner:$group" = "drwx------:$2:$3" ]
}
seed_data() {
	mkdir -m 0700 "$persistent_work_dir/data"
	printf 'saved data\n' >"$persistent_work_dir/data/saved"
	printf 'quoted name\n' >"$persistent_work_dir/data/$(printf 'line\nbreak')"
	chown -R "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir/data"
}
assert_prepared() {
	[ "$MEMORY_ACTIVE:$MEMORY_BACKING_WORK_DIR" = "1:$persistent_work_dir" ]
	[ "$config_file" = "$persistent_config_file" ]
	[ ! -e "$MEMORY_WORK_DIR/AdGuardHome.yaml" ]
	[ "$(cat "$persistent_config_file")" = "$(printf 'dns:\n  port: 53335\n')" ]
	memory_bindings_valid "$persistent_work_dir"
	[ ! "$persistent_work_dir/data" -ef "$MEMORY_DATA_DIR" ]
	tree_is_mount_free "$persistent_work_dir/data"
	tree_is_mount_free "$MEMORY_RUNTIME_DIR"
	grep -qx version=5 "$MEMORY_STATE_FILE"
	assert_private_owner "$persistent_work_dir" "$1" "$2"
}
remove_prepared() {
	# Simulate only the official init's normal directory/YAML ownership handoff. The
	# subsequent stopped direct writeback and bind cleanup are production code.
	chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir" "$persistent_config_file"
	memory_deactivate_locked
	[ "$MEMORY_ACTIVE" = 0 ] && [ ! -e "$MEMORY_RUNTIME_DIR" ]
}

for scenario in empty existing service-owned; do
	set_fixture "$scenario"
	[ "$scenario" = empty ] || seed_data
	owner=0
	group=0
	if [ "$scenario" = service-owned ]; then
		owner="$ADGUARD_UID"
		group="$ADGUARD_GID"
		chown "$owner:$group" "$persistent_work_dir"
	fi
	memory_prepare_runtime_locked
	assert_prepared "$owner" "$group"
	expected_scans=1
	[ "$scenario" != empty ] || expected_scans=0
	[ ! -s "$test_tmp/scans" ]
	[ "$(wc -l <"$test_tmp/access")" -eq "$((1 + expected_scans))" ]
	[ "$scenario" = empty ] || [ "$(cat "$MEMORY_DATA_DIR/saved")" = 'saved data' ]
	remove_prepared
done

# A failed --check-config or early launcher failure leaves the new workdir
# owned by root. No official chown has happened. The real uid 853 walkers
# must still checkpoint and stop, without opening up the parent permanently.
(
	set_fixture no-launch
	seed_data
	memory_prepare_runtime_locked
	assert_prepared 0 0
	printf 'RAM update\n' >"$MEMORY_DATA_DIR/saved"
	TEST_FAIL_COPY=1
	if memory_copy_stopped_data_locked; then exit 1; fi
	assert_prepared 0 0
	[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
	TEST_FAIL_COPY=0
	memory_durability_barrier() {
		[ ! -L /proc/self/fd/182 ] &&
			[ "$(stat -c '%a:%u:%g' "$persistent_work_dir")" = 710:0:853 ] &&
			[ "$(stat -c '%a:%u:%g' "$persistent_config_file")" = 600:0:0 ]
	}
	memory_copy_stopped_data_locked
	assert_prepared 0 0
	[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
	# A failed group reset must fail the stop, but traversal is still
	# revoked and the active RAM copy is retained for a later retry.
	(
		chown() { [ "$1" != 0:0 ] && command chown "$@"; }
		if memory_deactivate_locked; then exit 1; fi
		assert_private_owner "$persistent_work_dir" 0 853
		[ -f "$MEMORY_STATE_FILE" ] && [ -f "$MEMORY_DATA_DIR/saved" ]
	)
	chown 0:0 "$persistent_work_dir"
	# Changing the workdir name during the copy must restore the held
	# directory and leave the replacement untouched.
	memory_durability_barrier() {
		mv "$persistent_work_dir" "$persistent_work_dir.old" &&
			mkdir -m 0755 "$persistent_work_dir"
	}
	if memory_deactivate_locked; then exit 1; fi
	assert_private_owner "$persistent_work_dir.old" 0 0
	[ "$(stat -c '%a:%u:%g' "$persistent_work_dir")" = 755:0:0 ]
	[ -f "$MEMORY_STATE_FILE" ] && [ -f "$MEMORY_DATA_DIR/saved" ] || exit 1
	rmdir "$persistent_work_dir"
	mv "$persistent_work_dir.old" "$persistent_work_dir"
	memory_durability_barrier() { return 0; }
	# No temporary permission change for an unrelated directory, a
	# non-dedicated tree or another process under the core account.
	(
		chown() { echo attempted >>"$test_tmp/unexpected-owner"; return 1; }
		mkdir -m 0700 "$persistent_work_dir.other"
		if MEMORY_BACKING_WORK_DIR="$persistent_work_dir.other" memory_copy_stopped_data_locked; then exit 1; fi
		: >"$persistent_work_dir/unrelated"
		if memory_copy_stopped_data_locked; then exit 1; fi
		rm "$persistent_work_dir/unrelated"
		adguard_uid_process_exists() { return 0; }
		if memory_copy_stopped_data_locked; then exit 1; fi
		[ ! -e "$test_tmp/unexpected-owner" ]
	)
	memory_deactivate_locked
	assert_private_owner "$persistent_work_dir" 0 0
	[ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
)

# The disk data must be safe for a future in-place update before RAM is exposed.
# Exercise actual service credentials, including a linked backup outside data.
# A bad source must never contaminate the backing tree. Correcting only the
# source must be enough for a clean subsequent stop.
set_fixture source_permissions
seed_data
memory_prepare_runtime_locked
chown 853:853 "$persistent_work_dir"
mkdir -m 0700 "$MEMORY_DATA_DIR/userfilters"
rule="$MEMORY_DATA_DIR/userfilters/manual.txt"
printf 'rule\n' >"$rule"
chown -R 853:853 "$MEMORY_DATA_DIR/userfilters"
chmod 0444 "$rule"
if memory_copy_live_data_locked 0; then exit 1; fi
[ ! -e "$persistent_work_dir/data/userfilters/manual.txt" ]
chmod 0644 "$rule"
remove_prepared
[ "$(cat "$persistent_work_dir/data/userfilters/manual.txt")" = rule ]

for scenario in readonly readonly-leaf readonly-child foreign hardlink hardlink-out pressure; do
	set_fixture "$scenario"
	seed_data
	case "$scenario" in
		readonly) chmod 0555 "$persistent_work_dir/data" ;;
		readonly-leaf) chmod 0444 "$persistent_work_dir/data/saved" ;;
		readonly-child)
			mkdir -m 0555 "$persistent_work_dir/data/nested"
			chown 853:853 "$persistent_work_dir/data/nested" ;;
		foreign) chown 0:0 "$persistent_work_dir/data/saved" ;;
		hardlink) ln "$persistent_work_dir/data/saved" "$persistent_work_dir/data/sibling" ;;
		hardlink-out) ln "$persistent_work_dir/data/saved" "$test_tmp/disk-backup" ;;
		pressure) TEST_CAPACITY_DROP=1 ;;
	esac
	if memory_prepare_runtime_locked; then
		printf 'RAM preparation accepted unsafe backing data: %s\n' "$scenario" >&2
		exit 1
	fi
	TEST_CAPACITY_DROP=0
	[ "$MEMORY_ACTIVE" = 0 ]
	[ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
	! path_is_exact_mountpoint "$persistent_work_dir/data" || exit 1
done
set_fixture accessible
seed_data
chmod 0755 "$persistent_work_dir/data"
memory_prepare_runtime_locked
assert_prepared 0 0
[ "$(stat -c %a "$persistent_work_dir/data")" = 755 ]
chown 853:853 "$persistent_work_dir"
printf 'new data\n' >"$MEMORY_DATA_DIR/saved"
if [ -n "${UCODE:-}" ]; then
	# A foreign file is writable by the service, but cannot be adopted.
	# A hard link can also name data outside the authenticated RAM tree.
	for unsafe in foreign-owner foreign-group hardlink; do
		case "$unsafe" in
			foreign-owner) chown 0:853 "$MEMORY_DATA_DIR/saved" ;;
			foreign-group) chown 853:0 "$MEMORY_DATA_DIR/saved" ;;
			hardlink) ln "$MEMORY_DATA_DIR/saved" "$test_tmp/ram-link" ;;
		esac
		chmod 0666 "$MEMORY_DATA_DIR/saved"
		if memory_copy_stopped_data_locked 2>/dev/null; then exit 1; fi
		[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
		rm -f "$test_tmp/ram-link"
		chown 853:853 "$MEMORY_DATA_DIR/saved"
		chmod 0600 "$MEMORY_DATA_DIR/saved"
	done
	# Same-device mounts are invisible to st_dev. Refuse them in all three
	# scan modes, including before the official recursive ownership change.
	disk="$persistent_work_dir/data"
	mkdir "$disk/nested" "$test_tmp/bind-source"
	chown 853:853 "$disk/nested" "$test_tmp/bind-source"
	/bin/mount --bind "$test_tmp/bind-source" "$disk/nested"
	if uid853_data_tree_is_writable "$disk" || memory_source_size_kib >/dev/null ||
	   official_work_tree_safe "$persistent_work_dir"; then exit 1; fi
	/bin/umount "$disk/nested"
	uid853_data_tree_is_writable "$disk"
	memory_source_size_kib >/dev/null
	official_work_tree_safe "$persistent_work_dir"
fi
ln "$persistent_work_dir/data/saved" "$persistent_work_dir/data/linked-backup"
if memory_copy_stopped_data_locked; then exit 1; fi
[ "$(cat "$persistent_work_dir/data/linked-backup")" = 'saved data' ]
rm "$persistent_work_dir/data/linked-backup"
# The lowered conflict walker must be able to populate the quarantine,
# resolve both type changes, and leave no quarantined files after success.
mkdir "$persistent_work_dir/data/to-file" "$MEMORY_DATA_DIR/to-dir"
printf 'replacement\n' >"$MEMORY_DATA_DIR/to-file"
printf 'old\n' >"$persistent_work_dir/data/to-dir"
chown 853:853 "$persistent_work_dir/data"/to-* "$MEMORY_DATA_DIR"/to-*
remove_prepared
[ "$(cat "$persistent_work_dir/data/saved")" = 'new data' ]
[ "$(cat "$persistent_work_dir/data/to-file")" = replacement ]
[ -d "$persistent_work_dir/data/to-dir" ]
[ -z "$(find "$persistent_work_dir/data" -name '.luci-writeback.*' -print)" ]

# The complete stopped copy/prune chain scans the unchanged RAM source once.
# Mount/state checks still bracket deletion, and failed writes retain active RAM.
(
	. "$script_dir/lib/function-body.sh"
	for name in memory_state_load memory_bindings_valid memory_backing_identity; do
		eval "$(function_body "$test_tmp/init" "$name" | sed "1s/^$name/original_$name/")"
	done
	memory_state_load() {
		printf '%s\n' "${1:-full}" >>"$test_tmp/state-calls"
		original_memory_state_load "$@"
	}
	memory_bindings_valid() {
		printf '%s\n' "$1" >>"$test_tmp/binding-calls"
		original_memory_bindings_valid "$@"
	}
	memory_backing_identity() {
		printf '%s\n' "$1" >>"$test_tmp/identity-calls"
		original_memory_backing_identity "$@"
	}
	set_fixture stopped-writeback
	seed_data
	memory_prepare_runtime_locked
	chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir"
	printf 'RAM update\n' >"$MEMORY_DATA_DIR/saved"
	printf 'stale data\n' >"$persistent_work_dir/data/stale"
	chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir/data/stale"
	: >"$test_tmp/scans"
	: >"$test_tmp/state-calls"
	: >"$test_tmp/binding-calls"
	: >"$test_tmp/identity-calls"
	memory_copy_stopped_data_locked
	[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
	[ ! -e "$persistent_work_dir/data/stale" ]
	[ "$(wc -l <"$test_tmp/scans")" = 1 ]
	[ "$(cat "$test_tmp/state-calls")" = "$(printf 'light\nlight\nlight')" ]
	[ "$(wc -l <"$test_tmp/binding-calls")" = 5 ]
	[ "$(wc -l <"$test_tmp/identity-calls")" = 14 ]
	remove_prepared

	for failure in capacity copy prune sync; do
		set_fixture "writeback-$failure-failure"
		seed_data
		memory_prepare_runtime_locked
		chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir"
		printf 'RAM update\n' >"$MEMORY_DATA_DIR/saved"
		printf 'keep on failure\n' >"$persistent_work_dir/data/stale"
		chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_work_dir/data/stale"
		case "$failure" in
			capacity) TEST_FAIL_CAPACITY=1 ;;
			copy) TEST_FAIL_COPY=1 ;;
			prune) TEST_FAIL_PRUNE=1 ;;
			sync) memory_durability_barrier() { return 1; } ;;
		esac
		if memory_deactivate_locked; then
			printf 'RAM was removed after a failed %s\n' "$failure" >&2
			exit 1
		fi
		[ "$MEMORY_ACTIVE" = 1 ] && [ -f "$MEMORY_STATE_FILE" ]
		[ ! "$persistent_work_dir/data" -ef "$MEMORY_DATA_DIR" ]
		[ "$(cat "$MEMORY_DATA_DIR/saved")" = 'RAM update' ]
		if [ "$failure" = sync ]; then
			# Pruning already succeeded but the durability barrier failed.
			[ ! -e "$persistent_work_dir/data/stale" ]
			memory_bindings_valid "$persistent_work_dir"
			memory_durability_barrier() { return 0; }
		else
			[ "$(cat "$persistent_work_dir/data/stale")" = 'keep on failure' ]
		fi
		TEST_FAIL_CAPACITY=0 TEST_FAIL_COPY=0 TEST_FAIL_PRUNE=0
		remove_prepared
		[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
	done
)

# A CWD on disk and an FD in RAM do not pin mounts. A normal final copy
# preserves both updated data and the original persistent directory inode.
(
	set_fixture held
	seed_data
	memory_prepare_runtime_locked
	cd "$persistent_work_dir/data"
	exec 173<"$MEMORY_DATA_DIR"
	printf 'kept\n' >"$MEMORY_DATA_DIR/saved"
	[ "$(cat saved)" = 'saved data' ]
	remove_prepared
	[ . -ef "$persistent_work_dir/data" ] && [ "$(cat saved)" = kept ]
	exec 173<&-
)
# Reject replacement of either directory, nested mounts (even on the same
# filesystem), foreign aliases, and state records from a previous layout.
(
	set_fixture replaced
	seed_data
	memory_prepare_runtime_locked
	chown 853:853 "$persistent_work_dir"
	for dir in "$MEMORY_DATA_DIR" "$persistent_work_dir/data"; do
		mv "$dir" "$dir.old"
		mkdir -m 0700 "$dir"
		printf 'untouched\n' >"$dir/value"
		chown -R 853:853 "$dir"
		if memory_copy_stopped_data_locked; then exit 1; fi
		[ "$(cat "$dir/value")" = untouched ]
		rm "$dir/value"; rmdir "$dir"; mv "$dir.old" "$dir"
		/bin/mount -o bind "$dir" "$dir"
		if memory_state_load light; then exit 1; fi
		/bin/umount "$dir"
		memory_state_load light
	done
	sed -i 's/version=5/version=4/' "$MEMORY_STATE_FILE"
	if memory_state_load light; then exit 1; fi
	sed -i 's/version=4/version=5/' "$MEMORY_STATE_FILE"
	memory_state_load light
	mkdir -m 0700 "$MEMORY_RUNTIME_DIR/backing-data" "$test_tmp/other"
	/bin/mount -o bind "$test_tmp/other" "$MEMORY_RUNTIME_DIR/backing-data"
	if memory_deactivate_locked; then exit 1; fi
	path_is_exact_mountpoint "$MEMORY_RUNTIME_DIR/backing-data"
	/bin/umount "$MEMORY_RUNTIME_DIR/backing-data"
	/bin/mount -o bind "$persistent_work_dir/data" "$MEMORY_RUNTIME_DIR/backing-data"
	exec 173<"$MEMORY_RUNTIME_DIR/backing-data"
	printf "late RAM update\n" >"$MEMORY_DATA_DIR/saved"
	if memory_deactivate_locked 2>/dev/null; then exit 1; fi
	[ -f "$MEMORY_STATE_FILE" ] && [ "$(cat "$persistent_work_dir/data/saved")" = "late RAM update" ]
	exec 173<&-
	remove_prepared
)

# A final scan can fail after the copied data and official paths are durable.
# A new wrapper invocation must authenticate the retired state and finish
# without replaying an outdated RAM copy. Missing binds alone never suffice.
(
	set_fixture retired
	seed_data
	memory_prepare_runtime_locked
	chown 853:853 "$persistent_work_dir"
	printf 'RAM update\n' >"$MEMORY_DATA_DIR/saved"
	TEST_FAIL_RETIRE=1
	if memory_deactivate_locked; then exit 1; fi
	[ -f "$MEMORY_STATE_FILE.retired" ] && [ ! -e "$MEMORY_STATE_FILE" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
	[ "$(cat "$MEMORY_DATA_DIR/saved")" = 'RAM update' ]
	MEMORY_STATE_VALIDATED=0 MEMORY_ACTIVE=0 TEST_FAIL_RETIRE=0
	# A foreign mount, even a bind of the same inode, and a replaced data
	# directory are both unsafe. Neither can authorize retirement.
	/bin/mount -o bind "$persistent_work_dir/data" "$persistent_work_dir/data"
	if memory_discard_incomplete_runtime_locked "$persistent_work_dir"; then exit 1; fi
	path_is_exact_mountpoint "$persistent_work_dir/data"
	/bin/umount "$persistent_work_dir/data"
	mv "$persistent_work_dir/data" "$persistent_work_dir/old-data"
	mkdir "$persistent_work_dir/data"
	if memory_discard_incomplete_runtime_locked "$persistent_work_dir"; then exit 1; fi
	[ -f "$MEMORY_DATA_DIR/saved" ] && [ -f "$MEMORY_STATE_FILE.retired" ]
	rmdir "$persistent_work_dir/data"
	mv "$persistent_work_dir/old-data" "$persistent_work_dir/data"
	printf 'new disk state\n' >"$persistent_work_dir/data/saved"
	memory_discard_incomplete_runtime_locked "$persistent_work_dir"
	[ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'new disk state' ]
)

# Failed copies restore the original parent access and remove only unpublished
# RAM preparation. They leave the persistent data and YAML intact.
set_fixture copy-failure
seed_data
TEST_FAIL_COPY=1
if memory_prepare_runtime_locked; then
	printf 'a failed copy was published as active RAM\n' >&2
	exit 1
fi
assert_private_owner "$persistent_work_dir" 0 0
[ "$MEMORY_ACTIVE" = 0 ] && [ ! -e "$MEMORY_RUNTIME_DIR" ]
[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]

# The final activation scan remains mandatory. Copy/scan/access failures must
# leave the source intact, restore its parent permissions and remove partial RAM.
for failure in scan access; do
	set_fixture "$failure-failure"
	seed_data
	case "$failure" in
		scan) TEST_FAIL_SCAN=1 ;;
		access) TEST_FAIL_ACCESS=1 ;;
	esac
	if memory_prepare_runtime_locked; then
		printf 'RAM preparation accepted a failed %s\n' "$failure" >&2
		exit 1
	fi
	assert_private_owner "$persistent_work_dir" 0 0
	[ "$MEMORY_ACTIVE" = 0 ] && [ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
	! path_is_exact_mountpoint "$persistent_work_dir/data" || exit 1
done

# A foreign runtime parent must not become cleanup-eligible just because the
# permission handoff now covers the complete preparation.
set_fixture foreign-runtime
mkdir -m 0755 "$MEMORY_RUNTIME_DIR"
printf 'keep\n' >"$MEMORY_RUNTIME_DIR/foreign"
if memory_prepare_runtime_locked; then exit 1; fi
assert_private_owner "$persistent_work_dir" 0 0
[ "$(cat "$MEMORY_RUNTIME_DIR/foreign")" = keep ]

# Move an active generation to a new root-private workdir: preserve/write back
# the old RAM data, detach it, then prepare the independent new data tree.
set_fixture transition
seed_data
memory_prepare_runtime_locked
old_work_dir="$persistent_work_dir"
chown "$ADGUARD_UID:$ADGUARD_GID" "$old_work_dir"
/usr/bin/setpriv --reuid="$ADGUARD_UID" --regid="$ADGUARD_GID" --clear-groups \
	busybox ash -c 'printf "RAM update\n" >"$1/saved"' sh "$MEMORY_DATA_DIR"
persistent_work_dir="$test_tmp/transition/AdGuardHome-new"
persistent_config_file="$persistent_work_dir/AdGuardHome.yaml"
mkdir -m 0700 "$persistent_work_dir"
printf 'dns:\n  port: 53335\n' >"$persistent_config_file"
chmod 0600 "$persistent_config_file"
chown "$ADGUARD_UID:$ADGUARD_GID" "$persistent_config_file"
memory_reconcile_requested_storage_locked
# Preparing the new YAML must precede the real TLS snapshot during deactivation
# without rewriting restored metadata.
[ "$(stat -c '%a:%u:%g' "$persistent_config_file")" = '600:853:853' ]
[ "$(cat "$old_work_dir/data/saved")" = 'RAM update' ]
! path_is_exact_mountpoint "$old_work_dir/data" || exit 1
memory_prepare_runtime_locked
assert_prepared 0 0
[ ! -e "$MEMORY_DATA_DIR/saved" ]
remove_prepared

# A safe persistent directory does not need a prior UCI or RAM-state anchor.
validate_managed_work_dir_namespace "$persistent_work_dir"
validate_managed_work_dir_namespace "$old_work_dir"
mkdir -m 0700 "$test_tmp/transition/AdGuardHome-unowned"
validate_managed_work_dir_namespace "$test_tmp/transition/AdGuardHome-unowned"

printf 'ok - real RAM preparation access, failure cleanup and workdir transition\n'

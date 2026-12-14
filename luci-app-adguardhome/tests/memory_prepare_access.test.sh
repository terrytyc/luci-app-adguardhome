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
	"$script_dir/../root/etc/init.d/AdGuardHome" |
	sed 's@/bin/mount -o bind@test_mount -o bind@g' >"$test_tmp/init"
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
	cp "$UCODE" "$runtime/ucode"
	cp "$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" "$runtime/guard.uc"
	chmod 0755 "$runtime/lib" "$runtime/ucode"
	chmod 0644 "$runtime/guard.uc"
else
	. "$script_dir/lib/memory-plan.sh"
fi

# Only the bind syscall boundary is intercepted for failure injection; normal
# calls still create real mounts inside this test's private namespace.
test_mount() {
	printf '%s\n' "$4" >>"$test_tmp/mounts"
	[ "${TEST_FAIL_MOUNT:-}" != "$4" ] || return 1
	/bin/mount "$@"
}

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
		if [ "$operation" = AGHDataScan ]; then
			printf '%s\n' "$4" >>"$test_tmp/scans"
			[ "${TEST_FAIL_RETIRE:-0}" != 1 ] || [ "$4" != "$MEMORY_WORK_DIR" ] || return 125
			[ "${TEST_FAIL_SCAN:-0}" != 1 ] || [ "$4" != "$MEMORY_DATA_DIR" ] || return 1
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
memory_restore_official_persistent_paths() { return 0; }
sync_official_uci() { load_active_tls_access; }
log_error() { :; }

set_fixture() {
	local scenario="$1"
	mkdir -m 0755 "$test_tmp/$scenario"
	persistent_work_dir="$test_tmp/$scenario/AdGuardHome"
	persistent_config_file="$persistent_work_dir/AdGuardHome.yaml"
	mkdir -m 0700 "$persistent_work_dir"
	printf 'dns: { port: 53335 }\n' >"$persistent_config_file"
	chmod 0600 "$persistent_config_file"
	MEMORY_RUNTIME_DIR="$test_tmp/$scenario/ram"
	MEMORY_WORK_DIR="$MEMORY_RUNTIME_DIR/work"
	MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	MEMORY_BACKING_DATA_MOUNT="$MEMORY_RUNTIME_DIR/backing-data"
	MEMORY_STATE_FILE="$MEMORY_RUNTIME_DIR/state"
	MEMORY_ACTIVE=0
	MEMORY_BACKING_WORK_DIR=""
	MEMORY_STATE_VALIDATED=0
	MEMORY_MOUNTS_SUSPENDED=0
	memory_requested=1
	TEST_FAIL_COPY=0
	TEST_FAIL_PRUNE=0
	TEST_FAIL_SCAN=0
	TEST_FAIL_MOUNT=""
	: >"$test_tmp/scans"
	: >"$test_tmp/mounts"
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
	[ "$(cat "$persistent_config_file")" = 'dns: { port: 53335 }' ]
	memory_bindings_valid "$persistent_work_dir"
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
	expected_scans=2
	[ "$scenario" != empty ] || expected_scans=1
	[ "$(wc -l <"$test_tmp/scans")" -eq "$expected_scans" ]
	[ "$(grep -Fxc "$MEMORY_DATA_DIR" "$test_tmp/scans")" = 1 ]
	[ "$scenario" = empty ] || [ "$(cat "$MEMORY_DATA_DIR/saved")" = 'saved data' ]
	remove_prepared
done

# The alias must be safe for a future in-place update before RAM is exposed.
# Exercise actual service credentials, including a linked backup outside data.
# A bad source must never contaminate the backing tree. Correcting only the
# source must be enough for a clean subsequent stop.
set_fixture source_permissions
seed_data
memory_prepare_runtime_locked
mkdir -m 0700 "$MEMORY_DATA_DIR/userfilters"
rule="$MEMORY_DATA_DIR/userfilters/manual.txt"
printf 'rule\n' >"$rule"
chown -R 853:853 "$MEMORY_DATA_DIR/userfilters"
chmod 0444 "$rule"
if memory_copy_live_data_locked 0; then exit 1; fi
[ ! -e "$MEMORY_BACKING_DATA_MOUNT/userfilters/manual.txt" ]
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
[ "$(stat -c %a "$MEMORY_BACKING_DATA_MOUNT")" = 755 ]
chown 853:853 "$persistent_work_dir"
printf 'new data\n' >"$MEMORY_DATA_DIR/saved"
ln "$MEMORY_BACKING_DATA_MOUNT/saved" "$MEMORY_BACKING_DATA_MOUNT/linked-backup"
if memory_copy_stopped_data_locked; then exit 1; fi
[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/linked-backup")" = 'saved data' ]
rm "$MEMORY_BACKING_DATA_MOUNT/linked-backup"
# The lowered conflict walker must be able to populate the quarantine,
# resolve both type changes, and leave no quarantined files after success.
mkdir "$MEMORY_BACKING_DATA_MOUNT/to-file" "$MEMORY_DATA_DIR/to-dir"
printf 'replacement\n' >"$MEMORY_DATA_DIR/to-file"
printf 'old\n' >"$MEMORY_BACKING_DATA_MOUNT/to-dir"
chown 853:853 "$MEMORY_BACKING_DATA_MOUNT"/to-* "$MEMORY_DATA_DIR"/to-*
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
	printf 'stale data\n' >"$MEMORY_BACKING_DATA_MOUNT/stale"
	chown "$ADGUARD_UID:$ADGUARD_GID" "$MEMORY_BACKING_DATA_MOUNT/stale"
	: >"$test_tmp/scans"
	: >"$test_tmp/state-calls"
	: >"$test_tmp/binding-calls"
	: >"$test_tmp/identity-calls"
	memory_copy_stopped_data_locked
	[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/saved")" = 'RAM update' ]
	[ ! -e "$MEMORY_BACKING_DATA_MOUNT/stale" ]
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
		printf 'keep on failure\n' >"$MEMORY_BACKING_DATA_MOUNT/stale"
		chown "$ADGUARD_UID:$ADGUARD_GID" "$MEMORY_BACKING_DATA_MOUNT/stale"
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
		[ "$persistent_work_dir/data" -ef "$MEMORY_DATA_DIR" ]
		[ "$(cat "$MEMORY_DATA_DIR/saved")" = 'RAM update' ]
		if [ "$failure" = sync ]; then
			# Pruning already succeeded but the durability barrier failed.
			[ ! -e "$MEMORY_BACKING_DATA_MOUNT/stale" ]
			memory_bindings_valid "$persistent_work_dir"
			memory_durability_barrier() { return 0; }
		else
			[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/stale")" = 'keep on failure' ]
		fi
		TEST_FAIL_CAPACITY=0 TEST_FAIL_COPY=0 TEST_FAIL_PRUNE=0
		remove_prepared
		[ "$(cat "$persistent_work_dir/data/saved")" = 'RAM update' ]
	done
)

# Exercise real EBUSY from a held directory descriptor. Only the waiting
# period is simulated. Both mounts must exist throughout each pause, and
# the final copy runs after the visible RAM mount has been detached.
for side in overlay backing; do
	for policy in transient persistent writer late failed-final; do (
		set_fixture "busy-$side-$policy"
		seed_data
		memory_prepare_runtime_locked
		chown 853:853 "$persistent_work_dir" "$persistent_config_file"
		printf 'new RAM data\n' >"$MEMORY_DATA_DIR/saved"
		held="$persistent_work_dir/data"
		[ "$side" = overlay ] || held="$MEMORY_BACKING_DATA_MOUNT"
		exec 173<"$held"
		: >"$test_tmp/waits"
		: >"$test_tmp/syncs"
		memory_durability_barrier() { printf 'sync\n' >>"$test_tmp/syncs"; }
		sleep() {
			memory_bindings_valid "$persistent_work_dir" || exit 1
			printf '%s\n' "$1" >>"$test_tmp/waits"
			[ "$policy" = persistent ] || exec 173<&-
			if [ "$policy" = late ] || [ "$policy" = failed-final ]; then
				printf 'end RAM data\n' >"$persistent_work_dir/data/saved"
				[ "$policy" != failed-final ] || TEST_FAIL_COPY=1
			fi
			# A writer may appear while an unrelated reader lets go.
			if [ "$policy" = writer ]; then adguard_uid_process_exists() { return 0; }; fi
		}
		rc=0
		memory_deactivate_locked 2>"$test_tmp/diagnostic" || rc=$?
		if [ "$policy" = failed-final ]; then
			[ "$rc" = 1 ] && [ "$MEMORY_ACTIVE" = 1 ] || exit 1
			memory_state_load light
			[ "$(cat "$persistent_work_dir/data/saved")" = 'end RAM data' ]
			[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/saved")" = 'new RAM data' ]
			TEST_FAIL_COPY=0
			remove_prepared
		elif [ "$policy" != transient ] && [ "$policy" != late ]; then
			[ "$rc" = 1 ] && [ "$MEMORY_ACTIVE" = 1 ] || exit 1
			if [ "$policy" = writer ]; then
				[ "$(cat "$test_tmp/waits")" = 1 ]
				grep -Fq 'unsafe to retry' "$test_tmp/diagnostic"
				adguard_uid_process_exists() { return 1; }
			else
				[ "$(cat "$test_tmp/waits")" = "$(printf '1\n2\n4')" ]
				grep -Fq "$side mount busy after retries" "$test_tmp/diagnostic"
				if [ -n "${UCODE:-}" ]; then
					grep -Eq 'pid=[0-9]+ fd=173' "$test_tmp/diagnostic" || {
						cat "$test_tmp/diagnostic" >&2
						exit 1
					}
					if grep -Fq "$held" "$test_tmp/diagnostic"; then exit 1; fi
				fi
				exec 173<&-
			fi
			[ -f "$MEMORY_STATE_FILE" ] && [ ! -e "$MEMORY_STATE_FILE.retired" ] || exit 1
			memory_state_load light
			cmp "$MEMORY_DATA_DIR/saved" "$MEMORY_BACKING_DATA_MOUNT/saved"
			remove_prepared
		else
			[ "$rc" = 0 ] && [ "$(cat "$test_tmp/waits")" = 1 ] || exit 1
			[ "$(cat "$test_tmp/syncs")" = "$(printf 'sync\nsync')" ]
			[ ! -e "$MEMORY_RUNTIME_DIR" ]
		fi
		expected='new RAM data'
		if [ "$policy" = late ] || [ "$policy" = failed-final ]; then expected='end RAM data'; fi
		[ "$(cat "$persistent_work_dir/data/saved")" = "$expected" ]
	); done
done

# A private alias left before publication can only be removed if it still
# refers to this workdir's disk data. A mount at the expected name is not
# proof of ownership, even if both directories have the same permissions.
(
	set_fixture unpublished-foreign-alias
	seed_data
	memory_create_runtime_parent
	mkdir -m 0700 "$MEMORY_BACKING_DATA_MOUNT" "$persistent_work_dir/other"
	printf 'unrelated\n' >"$persistent_work_dir/other/value"
	chown -R 853:853 "$persistent_work_dir/other"
	/bin/mount -o bind "$persistent_work_dir/other" "$MEMORY_BACKING_DATA_MOUNT"
	if memory_discard_incomplete_runtime_locked "$persistent_work_dir"; then
		printf 'unpublished cleanup accepted a foreign backing mount\n' >&2
		exit 1
	fi
	path_is_exact_mountpoint "$MEMORY_BACKING_DATA_MOUNT"
	[ "$MEMORY_BACKING_DATA_MOUNT" -ef "$persistent_work_dir/other" ]
	[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/value")" = unrelated ]
	/bin/umount "$MEMORY_BACKING_DATA_MOUNT"
	/bin/mount -o bind "$persistent_work_dir/data" "$MEMORY_BACKING_DATA_MOUNT"
	memory_discard_incomplete_runtime_locked "$persistent_work_dir"
	[ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
)

# During rollback the alias may still be authentic, while the exposed disk
# directory has been replaced. Never cover that replacement with the RAM bind.
(
	set_fixture restore-replaced-target
	seed_data
	memory_prepare_runtime_locked
	/bin/umount "$persistent_work_dir/data"
	mv "$persistent_work_dir/data" "$persistent_work_dir/original"
	mkdir -m 0700 "$persistent_work_dir/data"
	printf 'replacement\n' >"$persistent_work_dir/data/saved"
	chown -R 853:853 "$persistent_work_dir/data"
	if memory_restore_data_bindings_after_suspend_failure "$persistent_work_dir"; then
		printf 'rollback covered a replacement disk directory\n' >&2
		exit 1
	fi
	tree_is_mount_free "$persistent_work_dir/data"
	path_is_exact_mountpoint "$MEMORY_BACKING_DATA_MOUNT"
	[ "$MEMORY_BACKING_DATA_MOUNT" -ef "$persistent_work_dir/original" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = replacement ]
	[ "$(cat "$MEMORY_BACKING_DATA_MOUNT/saved")" = 'saved data' ]
	mv "$persistent_work_dir/data" "$persistent_work_dir/replacement"
	mv "$persistent_work_dir/original" "$persistent_work_dir/data"
	memory_restore_data_bindings_after_suspend_failure "$persistent_work_dir"
	memory_state_load light
	remove_prepared
	[ "$(cat "$persistent_work_dir/replacement/saved")" = replacement ]
)

# If official path restoration cannot allocate scratch space, restore the
# original pair without depending on a fresh scan or rewriting the record.
(
	set_fixture restore-failed
	seed_data
	memory_prepare_runtime_locked
	chown 853:853 "$persistent_work_dir"
	state_inode="$(stat -c %i "$MEMORY_STATE_FILE")"
	memory_restore_official_persistent_paths() {
		run_bounded() { return 125; }
		return 1
	}
	if memory_deactivate_locked; then exit 1; fi
	[ "$(stat -c %i "$MEMORY_STATE_FILE")" = "$state_inode" ]
	[ "$MEMORY_MOUNTS_SUSPENDED" = 0 ]
	memory_state_load light
	memory_bindings_valid "$persistent_work_dir"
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
	MEMORY_MOUNTS_SUSPENDED=0 MEMORY_STATE_VALIDATED=0 MEMORY_ACTIVE=0 TEST_FAIL_RETIRE=0
	mv "$MEMORY_STATE_FILE.retired" "$MEMORY_STATE_FILE"
	memory_discard_incomplete_runtime_locked "$persistent_work_dir"
	rc=0; memory_state_load light || rc=$?
	[ "$rc" = 2 ]
	mv "$MEMORY_STATE_FILE" "$MEMORY_STATE_FILE.retired"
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

# The final activation scan remains mandatory. Copy/scan/mount failures must
# leave the source intact, restore its parent permissions and remove partial RAM.
for failure in scan backing-mount overlay-mount; do
	set_fixture "$failure-failure"
	seed_data
	case "$failure" in
		scan) TEST_FAIL_SCAN=1 ;;
		backing-mount) TEST_FAIL_MOUNT="$MEMORY_BACKING_DATA_MOUNT" ;;
		overlay-mount) TEST_FAIL_MOUNT="$persistent_work_dir/data" ;;
	esac
	if memory_prepare_runtime_locked; then
		printf 'RAM preparation accepted a failed %s\n' "$failure" >&2
		exit 1
	fi
	assert_private_owner "$persistent_work_dir" 0 0
	[ "$MEMORY_ACTIVE" = 0 ] && [ ! -e "$MEMORY_RUNTIME_DIR" ]
	[ "$(cat "$persistent_work_dir/data/saved")" = 'saved data' ]
	! path_is_exact_mountpoint "$persistent_work_dir/data" || exit 1
	[ "$failure" != scan ] || [ ! -s "$test_tmp/mounts" ]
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
printf 'dns: { port: 53335 }\n' >"$persistent_config_file"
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

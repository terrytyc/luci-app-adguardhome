#!/bin/sh
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
for name in official_stopped memory_copy_live_data_locked memory_walk_data memory_verify_running_mount \
	ram_paths_compatible memory_paths_verified \
	memory_collect_old_rules; do
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" "$name")"
done
. "$script_dir/lib/memory-plan.sh"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
MEMORY_ACTIVE=1
MEMORY_RUNTIME_DIR="$temporary"
MEMORY_WORK_DIR="$temporary/ram"
MEMORY_BACKING_WORK_DIR="$temporary/backing"
ADGUARD_UID=853 ADGUARD_GID=853
source="$MEMORY_WORK_DIR/data"
target="$MEMORY_BACKING_WORK_DIR/data"
mkdir -p "$source/nested dir/empty" "$target" "$temporary/bin"
printf 'statistics:\n  dir_path: ""\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
printf 'same\n' >"$source/unchanged"
printf 'new!\n' >"$source/changed"
printf 'old!\n' >"$target/changed"
touch -r "$target/changed" "$source/changed"
cp -p "$source/unchanged" "$target/unchanged"
printf 'keep\n' >"$target/disk-only"
printf 'hidden\n' >"$source/.hidden"
newline_name="$(printf 'nested dir/new\nfile')"
printf 'nested\n' >"$source/$newline_name"

# Run the real file traversal and copy, isolating directory/process checks.
memory_state_load() {
	MEMORY_STATE_PERSISTENT_WORK_DIR="$MEMORY_BACKING_WORK_DIR"
	MEMORY_STATE_BACKING_DEVICE=1 MEMORY_STATE_BACKING_INODE=2
}
memory_backing_identity() { MEMORY_IDENTITY_DEVICE=1 MEMORY_IDENTITY_INODE=2; }
memory_bindings_valid() { :; }
memory_runtime_dir_valid() { :; }
tree_is_mount_free() { :; }
official_core_pids() { [ "$1" = 123 ] && OFFICIAL_SOCKET_PIDS=123; }
querylog_tmp_ready() { :; }
official_memory_data_mount_visible() { [ "${WRONG_MOUNT:-0}" = 0 ] || return 2; }
querylog_before_writeback() {
	[ "$1:$2" = "$source:$target" ] || return 1
	[ -n "$3" ] || return 1
	printf '%s\n' "$3" >"$temporary/last-plan"
	QUERYLOG_SKIP_RELATIVE="${TEST_SKIP_LOG:-}"
	QUERYLOG_SKIP_CURRENT="${TEST_SKIP_CURRENT:-0}"
	[ "${TEST_LOG_FAILURE:-0}" = 0 ]
}
uid853_data_tree_is_writable() { [ "$1" = "$MEMORY_BACKING_WORK_DIR/data" ]; }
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
		case " $* " in *" --fsync "*) ;; *) return 1 ;; esac
		case " $* " in *" --inplace "*|*" --append"*) return 1 ;; esac
		printf '%s\n' "$@" >"$temporary/last-rsync"
		if grep -Fqx -- '--exclude-from=-' "$temporary/last-rsync"; then
			cat >"$temporary/excludes"
		else
			: >"$temporary/excludes"
		fi
		if [ "${REPLACE_CONFIG:-0}" = 1 ]; then
			printf 'filters:\n  - id: 100\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
		fi
		[ "${FAIL_TRANSFER:-0}" != 1 ] || return 1
		[ "$executable" = /usr/bin/rsync ] || return 1
		LC_ALL=C "$executable" --stats "$@" <"$temporary/excludes" >"$temporary/stats"
	elif [ "$operation" = AGHDataPlan ] && [ "$executable" = /usr/bin/ucode ]; then
		[ "$1" = /usr/share/luci-app-adguardhome/querylog.uc ] || return 1
		shift
		planner "$@"
	elif [ "$executable" = /bin/sh ]; then
		busybox ash "$@"
	else
		"$executable" "$@"
	fi
}
stat_value() { sed -n "s/^$1: *//p" "$temporary/stats" | tr -cd 0-9; }

# Test the actual command boundaries. Failed find and any failed xargs
# batch must propagate, including the first batch when later ones succeed.
(
	batch="$temporary/batch"
	counts="$temporary/counts"
	mkdir "$batch"
	memory_walk_data AGHMemoryCheck "$batch" "$counts" 'exit 1' -mindepth 1
	if memory_walk_data AGHMemoryCheck "$batch/missing" "$counts" ':' 2>/dev/null; then
		exit 1
	fi
	i=0
	while [ "$i" -lt 300 ]; do
		: >"$batch/item $i"
		i=$((i + 1))
	done
	# shellcheck disable=SC2016
	memory_walk_data AGHMemoryCheck "$batch" "$counts" '
		counts="$2"; shift 2
		printf "%s\n" "$#" >>"$counts"
	' -mindepth 1
	awk '$1 > 128 { exit 1 } { n += $1 } END { if (NR < 3 || NR >= 300 || n != 300) exit 1 }' "$counts"
	for fail in 1 "$(wc -l <"$counts")"; do
		printf '%s\n' "$fail" >"$counts"
		# shellcheck disable=SC2016
		if memory_walk_data AGHMemoryCheck "$batch" "$counts" '
			read -r fail <"$2"
			current=$(wc -l <"$2")
			printf "batch\n" >>"$2"
			[ "$current" -ne "$fail" ]
		' -mindepth 1; then exit 1; fi
	done
)

(
	official_pid() { return 2; }
	if memory_copy_live_data_locked; then exit 1; else [ "$?" = 1 ]; fi
	official_pid() { return 1; }
	if memory_copy_live_data_locked; then exit 1; else [ "$?" = 2 ]; fi
)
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

# A timer may not remember an unchecked rotation after skipping its copy.
(
	scheduled_previous=0
	memory_writeback_plan() { echo '0 .|1,2,3|'; }
	[ "$(memory_copy_live_data_locked)" = 1,2,3 ]
	TEST_SKIP_LOG=.
	[ -z "$(memory_copy_live_data_locked)" ]
)

# Retry sparse comparisons once. Live omissions must reach rsync on this
# transfer only, including manual copies without any scheduled cache.
(
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" querylog_before_writeback)"
	phases="$temporary/phases"
	memory_writeback_plan() {
		printf '%s\n' "$3" >>"$phases"
		case "$3" in
			verify) echo '0 .' ;;
			verify-online) echo '0 .||stable.db' ;;
			*) echo 'sparse 6144 .' ;;
		esac
	}
	querylog_guard() {
		[ "$1" = save ] || return 1
		if [ "$4" = 'sparse 6144 .' ] || [ "${repeat:-0}" = 1 ]; then echo verify-sparse; fi
	}
	memory_copy_live_data_locked 0
	[ "$(cat "$phases")" = "$(printf 'stopped\nverify')" ]
	: >"$phases"
	memory_copy_live_data_locked
	[ "$(cat "$phases")" = "$(printf 'online\nverify-online')" ]
	grep -Fqx -- '--exclude-from=-' "$temporary/last-rsync"
	[ "$(cat "$temporary/excludes")" = /stable.db ]
	: >"$phases"
	repeat=1
	if memory_copy_live_data_locked; then exit 1; fi
	[ "$(cat "$phases")" = "$(printf 'online\nverify-online')" ]
	: >"$phases"
	if memory_copy_live_data_locked 0; then exit 1; fi
	[ "$(cat "$phases")" = "$(printf 'stopped\nverify')" ]
	: >"$phases"
	official_running() { [ -s "$phases" ]; }
	if memory_copy_live_data_locked 0; then exit 1; fi
	[ "$(cat "$phases")" = stopped ]
)

# A small edit still uses block deltas, but the previous complete file must
# remain readable by its original inode while the replacement is staged.
dd if=/dev/urandom of="$source/large" bs=1048576 count=8 2>/dev/null
cp -p "$source/large" "$target/large"
inode="$(ls -i "$target/large" | awk '{print $1}')"
before="$(sha256sum <"$target/large")"
exec 8<"$target/large"
dd if=/dev/zero of="$source/large" bs=4096 count=1 seek=1024 conv=notrunc 2>/dev/null
touch -r "$target/large" "$source/large"
memory_copy_live_data_locked
cmp "$source/large" "$target/large"
[ "$(ls -i "$target/large" | awk '{print $1}')" != "$inode" ]
[ "$(sha256sum <&8)" = "$before" ]
exec 8<&-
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

# A newly created hole must stay sparse on the same supporting volume.
# Keep checking bytes if this host filesystem represents holes as zeros.
printf x | dd of="$source/hole.db" bs=1 seek=8388608 2>/dev/null
memory_copy_live_data_locked
cmp "$source/hole.db" "$target/hole.db"
if [ "$(du -k "$source/hole.db" | cut -f1)" -lt 128 ]; then
	[ "$(du -k "$target/hole.db" | cut -f1)" -lt 128 ]
fi
printf old | dd of="$target/hole.db" bs=1 seek=1048576 conv=notrunc 2>/dev/null
touch -r "$source/hole.db" "$target/hole.db"
memory_copy_live_data_locked
cmp "$source/hole.db" "$target/hole.db"
rm "$source/hole.db" "$target/hole.db"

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

# Only one replacement overlaps the previous inode at a time. New entries
# need separate space even if unrelated data will eventually be pruned.
if [ -n "${UCODE:-}" ]; then
	memory_copy_live_data_locked
	read -r pending check reserve _ <"$temporary/last-plan"
	[ "$pending:$check" = inodes=1:sparse ] && [ "$reserve" -gt 0 ]
	dd if=/dev/zero of="$source/new.db" bs=1024 count=128 2>/dev/null
	memory_copy_live_data_locked
	read -r pending check growth _ <"$temporary/last-plan"
	[ "$pending:$check" = inodes=2:sparse ] && [ "$growth" -eq $((reserve + 128)) ]
fi
(
	# A partial or failed scan must never authorize an offline quarantine.
	memory_writeback_plan() { return 1; }
	rc=0
	memory_copy_live_data_locked 0 || rc=$?
	[ "$rc" = 1 ]
	memory_writeback_plan() { printf 'conflict\n'; return 1; }
	rc=0
	memory_copy_live_data_locked 0 || rc=$?
	[ "$rc" = 1 ]
)

# A low-space decision affects only the exact managed path, and only for
# this copy. A refused check must never reach rsync.
for dir in . other; do
	printf 'current\n' >"$source/$dir/querylog.json"
	printf 'rotated\n' >"$source/$dir/querylog.json.1"
done
TEST_LOG_FAILURE=1
if memory_copy_live_data_locked; then exit 1; fi
[ ! -e "$target/querylog.json" ]
TEST_LOG_FAILURE=0 TEST_SKIP_LOG=. TEST_SKIP_CURRENT=1
memory_copy_live_data_locked
[ ! -e "$target/querylog.json" ]
[ ! -e "$target/querylog.json.1" ]
cmp "$source/other/querylog.json.1" "$target/other/querylog.json.1"
TEST_SKIP_LOG=other TEST_SKIP_CURRENT=0
printf 'update\n' >>"$source/other/querylog.json"
printf 'update\n' >>"$source/other/querylog.json.1"
memory_copy_live_data_locked
cmp "$source/querylog.json.1" "$target/querylog.json.1"
cmp "$source/other/querylog.json" "$target/other/querylog.json"
[ "$(cat "$target/other/querylog.json.1")" = rotated ]
TEST_SKIP_LOG=""

# A live jail mismatch blocks both this transfer and later stopped copies,
# even after the supervisor disappears. A new healthy generation can copy.
WRONG_MOUNT=1
if memory_copy_live_data_locked; then exit 1; fi
[ -f "$MEMORY_RUNTIME_DIR/mount-mismatch" ]
WRONG_MOUNT=0
if memory_copy_live_data_locked 0; then exit 1; fi
[ "$(cat "$target/other/querylog.json.1")" = rotated ]
rm "$MEMORY_RUNTIME_DIR/mount-mismatch"
(
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" querylog_before_writeback)"
	querylog_guard() { [ "$1" = save ] && echo 'nested dir 1'; }
	printf 'current\n' >"$source/nested dir/querylog.json"
	printf 'rotated\n' >"$source/nested dir/querylog.json.1"
	printf 'ordinary\n' >"$source/nested dir/stats.db"
	memory_copy_live_data_locked 0
	[ ! -e "$target/nested dir/querylog.json.1" ]
	cmp "$source/nested dir/querylog.json" "$target/nested dir/querylog.json"
	cmp "$source/nested dir/stats.db" "$target/nested dir/stats.db"
	querylog_guard() { [ "$1" = save ] && echo 'nested dir 3'; }
	memory_copy_live_data_locked
	cmp "$source/nested dir/querylog.json.1" "$target/nested dir/querylog.json.1"
	grep -Fqx -- '--exclude=/nested dir/querylog.json' "$temporary/last-rsync"
	if grep -Fqx -- '--exclude=/nested dir/querylog.json.1' "$temporary/last-rsync"; then exit 1; fi
)
(
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" stop_wrapper_locked)"
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" querylog_release_slot)"
	load_settings() { :; }
	clear_recorded_integration_locked() { :; }
	official_running() { return 0; }
	wait_for_core_stopped() { :; }
	memory_deactivate_locked() { :; }
	OFFICIAL_SERVICE=stop_probe
	NORMALIZER_RUNTIME_DIR="$temporary"
	: >"$temporary/querylog-runtime"
	querylog_bind_runtime() { printf '%s\n' "$1:$2:$3" >"$temporary/stop-binding"; }
	stop_probe() { : >"$temporary/stop-called"; }
	WRONG_MOUNT=1
	if stop_wrapper_locked 0; then exit 1; fi
	[ ! -e "$temporary/stop-called" ]
	[ ! -e "$temporary/stop-binding" ]
	[ -e "$MEMORY_RUNTIME_DIR/mount-mismatch" ]
	rm "$MEMORY_RUNTIME_DIR/mount-mismatch"
	WRONG_MOUNT=0
	stop_wrapper_locked 0
	[ -e "$temporary/stop-called" ]
	[ "$(cat "$temporary/stop-binding")" = ':stop:123' ]
)
memory_copy_live_data_locked
cmp "$source/other/querylog.json.1" "$target/other/querylog.json.1"

(
	# An append with a changed prefix must repair both. Even if the file
	# shrinks back to its original length the delta may not skip it.
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" querylog_before_writeback)"
	querylog_guard() { [ "$1" = save ]; }
	name='nested dir/querylog.json'
	dd if=/dev/urandom of="$source/$name" bs=65536 count=32 2>/dev/null
	cp -p "$source/$name" "$target/$name"
	printf 'changed' | dd of="$source/$name" conv=notrunc 2>/dev/null
	printf 'append' >>"$source/$name"
	before="$(sha256sum "$target/$name")"
	FAIL_TRANSFER=1
	if memory_copy_live_data_locked; then exit 1; fi
	[ "$(sha256sum "$target/$name")" = "$before" ]
	FAIL_TRANSFER=0
	memory_copy_live_data_locked
	! grep -Fqx -- "--exclude=/$name" "$temporary/last-rsync"
	cmp "$source/$name" "$target/$name"
	[ "$(stat_value 'Literal data')" -lt 65536 ]
	printf 'another' | dd of="$source/$name" conv=notrunc 2>/dev/null
	touch -r "$target/$name" "$source/$name"
	memory_copy_live_data_locked
	cmp "$source/$name" "$target/$name"
)

# Old rules survive live write-back and failed stopped copies; only a completed
# stopped copy collects unreferenced numeric .old files and old download copies.
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_prune_stopped_data_locked)"
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_copy_stopped_data_locked)"
eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" memory_save_stopped_data_locked)"
memory_durability_barrier() { :; }
memory_quarantine_stopped_conflicts_locked() { return 1; }
# A warm restart may move byte comparisons before stop, but never infer
# equality from size and mtime. Exercise the real planner and rsync stdin.
if [ -n "${ADGUARDHOME_TEST_UCI_ROOT:-}" ] && [ "$(id -u)" = 0 ]; then (
	for name in memory_writeback_plan memory_restart_space; do
		eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" "$name")"
	done
	planner() {
		"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
			-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" \
			"$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" "$@"
	}
	MEMORY_WORK_DIR="$temporary/hot" MEMORY_BACKING_WORK_DIR="$temporary/disk"
	persistent_work_dir="$MEMORY_BACKING_WORK_DIR" MEMORY_DATA_DIR="$MEMORY_WORK_DIR/data"
	source="$MEMORY_DATA_DIR" target="$persistent_work_dir/data"
	mkdir -p "$source/filters" "$target/filters"
	printf 'querylog:\n  dir_path: ""\nfilters: []\n' >"$persistent_work_dir/AdGuardHome.yaml"
	for name in querylog.json.1 querylog.json stats.db filters/1.txt diff.txt edited.txt replaced.txt; do
		dd if=/dev/zero of="$source/$name" bs=65536 count=16 2>/dev/null
		cp -p "$source/$name" "$target/$name"
	done
	printf x | dd of="$source/diff.txt" bs=1 seek=1048575 conv=notrunc 2>/dev/null
	touch -r "$target/diff.txt" "$source/diff.txt"
	printf 'obsolete\n' >"$source/filters/20.txt.old"
	chown -R 853:853 "$source" "$target"
	sleep 2
	DNS_HANDOFF=allow service_enabled=1 memory_requested=1 MEMORY_STATE_VALIDATED=1
	OFFICIAL_CONFIG=aghmanager
	root_private_directory() { return 1; }
	querylog_writer_current() { return 0; }
	querylog_load_binding() { AGH_QUERYLOG_BINDING="$(planner bind "$persistent_work_dir")"; }
	uci_config_revision() { echo revision; }
	uci_revision_matches() { return 0; }
	memory_restart_space upgrade
	[ -z "$RAM_RESTART_PAIRS" ]
	AGH_CORE_TRANSACTION=1 memory_restart_space
	[ -z "$RAM_RESTART_PAIRS" ]
	AGH_PLUGIN_UPGRADE=1 memory_restart_space
	[ -z "$RAM_RESTART_PAIRS" ]
	requested_memory=0 memory_restart_space
	[ -z "$RAM_RESTART_PAIRS" ]
	requested_work_dir=/new-path memory_restart_space
	[ -z "$RAM_RESTART_PAIRS" ]
	(
		memory_writeback_plan() {
			[ "$3" = preview ] && [ -z "${4:-}" ]
		}
		memory_restart_space
		[ -z "$RAM_RESTART_PAIRS" ]
	)
	memory_restart_space
	[ -n "$RAM_RESTART_PAIRS" ]
	# Expired or mismatched data-root identities force a full comparison
	# even when the individual file stamps would still match.
	for invalid in "restart:1,1,${RAM_RESTART_PAIRS#*,*,}" \
			"$(printf '%s' "$RAM_RESTART_PAIRS" | cut -d, -f1,2),0,${RAM_RESTART_PAIRS#*,*,*,}"; do
		plan="$(memory_writeback_plan "$source" "$target" stopped "$invalid")"
		case "$plan" in *'|'*) exit 1 ;; esac
	done
	printf y | dd of="$source/edited.txt" conv=notrunc 2>/dev/null
	touch -r "$target/edited.txt" "$source/edited.txt"
	cp -p "$target/replaced.txt" "$target/new"
	mv "$target/new" "$target/replaced.txt"
	memory_copy_stopped_data_locked restart
	[ -z "$RAM_RESTART_PAIRS" ]
	[ "$(sort "$temporary/excludes")" = "$(printf '/filters/1.txt\n/filters/20.txt.old\n/querylog.json.1')" ]
	cmp "$source/diff.txt" "$target/diff.txt"
	cmp "$source/edited.txt" "$target/edited.txt"
	memory_restart_space
	[ -n "$RAM_RESTART_PAIRS" ]
	memory_copy_stopped_data_locked
	[ ! -s "$temporary/excludes" ]
	echo 'ok - one-time restart checks, actual byte equality and changed files'
) fi
printf 'filters:\n  - id: 200\n    url: https://example.org/rules\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
# No YAML parser or prune pipeline is needed for paired backups. A previous
# plan that now disagrees must still prevent retiring the RAM generation.
(
	export OLD_RULE_TOOLS="$temporary/old-rule-tools"
	run_bounded() {
		[ "$8" = AGHOldRules ] && [ "${10}" = /bin/sh ] || return 1
		shift 12
		body="$1"
		shift
		# Shell functions also catch applets built directly into ash.
		busybox ash -c '
			dd() { echo dd >>"$OLD_RULE_TOOLS"; return 1; }
			awk() { echo awk >>"$OLD_RULE_TOOLS"; return 1; }
			xargs() { echo xargs >>"$OLD_RULE_TOOLS"; return 1; }
		'"$body" "$@"
	}
	printf 'paired\n' >"$source/filters/123.txt.old"
	ids="$(memory_collect_old_rules "$source" "$MEMORY_BACKING_WORK_DIR" plan)"
	[ -z "$ids" ]
	memory_collect_old_rules "$source" "$MEMORY_BACKING_WORK_DIR" prune
	if memory_collect_old_rules "$source" "$MEMORY_BACKING_WORK_DIR" prune 123; then exit 1; fi
	[ -f "$source/filters/123.txt.old" ] && [ ! -s "$OLD_RULE_TOOLS" ] || {
		echo 'paired backups triggered a YAML scan or unsafe pruning' >&2
		exit 1
	}
	rm "$source/filters/123.txt.old"
)
for name in 100.txt.old 200.txt.old 300.txt.old custom.txt.old; do
	printf 'old\n' >"$source/filters/$name"
done
printf 'current\n' >"$source/filters/300.txt"
cp "$source/filters/.123.txt456" "$target/filters/.123.txt456"
memory_copy_live_data_locked
[ -f "$source/filters/100.txt.old" ] && [ -f "$target/filters/100.txt.old" ]
[ ! -s "$temporary/excludes" ]
printf 'ordinary\n' >"$source/filters/100 101.txt.old"
printf 'second\n' >"$source/filters/101.txt.old"
printf 'will be needed\n' >"$source/filters/100.txt.old"
FAIL_TRANSFER=1
if memory_copy_stopped_data_locked; then exit 1; fi
grep -Fqx -- '/filters/100.txt.old' "$temporary/excludes"
grep -Fqx -- '/filters/101.txt.old' "$temporary/excludes"
[ -f "$source/filters/100.txt.old" ] && [ -f "$target/filters/100.txt.old" ]
FAIL_TRANSFER=0
# If an external edit references an omitted backup during rsync, do not
# prune it or authorize the caller to discard the RAM copy.
REPLACE_CONFIG=1
if memory_copy_stopped_data_locked; then exit 1; fi
REPLACE_CONFIG=0
[ "$(cat "$source/filters/100.txt.old")" = 'will be needed' ]
[ "$(cat "$target/filters/100.txt.old")" = old ]
[ ! -e "$target/filters/101.txt.old" ]
cmp "$source/filters/100 101.txt.old" "$target/filters/100 101.txt.old"
printf 'filters:\n  - id: 200\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
official_running() { return 0; }
if memory_prune_stopped_data_locked; then exit 1; fi
# A failed service lookup is also insufficient proof that no writer remains.
official_running() { return 2; }
if memory_prune_stopped_data_locked || memory_copy_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/100.txt.old" ]
official_running() { return 1; }
memory_copy_stopped_data_locked
[ ! -e "$source/filters/100.txt.old" ] && [ ! -e "$target/filters/100.txt.old" ]
[ ! -e "$target/filters/.123.txt456" ] && [ -f "$source/filters/.123.txt456" ]
for name in 200.txt.old 300.txt.old custom.txt.old .123abc.txt456 .123.txt456abc; do
	cmp "$source/filters/$name" "$target/filters/$name"
done
# A long decimal ID is never rounded. Overflowing the old 256-count or
# 8 KiB threshold must not return to copying the entire obsolete set.
for n in 255 256 257; do
	i=0
	while [ "$i" -lt "$n" ]; do
		printf 'old\n' >"$source/filters/9876543210987654321098765432109876543210$i.txt.old"
		i=$((i+1))
	done
	memory_copy_stopped_data_locked
	[ "$(wc -l <"$temporary/excludes")" -eq "$n" ]
	[ -z "$(find "$source/filters" "$target/filters" -name '9876543210*.txt.old' -print)" ]
	cmp "$source/filters/200.txt.old" "$target/filters/200.txt.old"
done
# Escaped/encoded YAML references and missing configuration fail closed.
printf 'old\n' >"$source/filters/400.txt.old"
printf 'url: "\\x34\\x30\\x30.txt.old"\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
if memory_copy_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/400.txt.old" ] && [ ! -e "$target/filters/400.txt.old" ]

# Only decimal list IDs count. Ports, comments, percentages in unrelated
# fields and longer IDs must not protect a deleted short ID.
cat >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml" <<-'EOF'
	dns:
	  port: 1
	user_rules:
	  - "allow 100%!" # id: 1
	filters:
	  - enabled: true
	    url: https://example.org/list%20A
	    id: 10
	whitelist_filters:
	  - id: 123_456  # 1
	    enabled: false
EOF
for id in 1 10 123456; do printf 'old\n' >"$source/filters/$id.txt.old"; done
memory_copy_stopped_data_locked
[ ! -e "$source/filters/1.txt.old" ]
[ ! -e "$target/filters/1.txt.old" ]
for id in 10 123456; do
	cmp "$source/filters/$id.txt.old" "$target/filters/$id.txt.old"
done
for reference in '0x1e240' '*alias' '123456.0'; do
	printf 'filters:\n  - id: %s\n' "$reference" >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
	memory_copy_stopped_data_locked
	[ -f "$source/filters/123456.txt.old" ]
done
printf 'old\n' >"$source/filters/400.txt.old"
printf 'filters:\n  - id: 10\n    url: "\\x34\\x30\\x30.txt.old"\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
printf 'disk\n' >"$target/filters/400.txt.old"
if memory_copy_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/400.txt.old" ]
[ "$(cat "$target/filters/400.txt.old")" = disk ]
rm "$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
if memory_copy_stopped_data_locked; then exit 1; fi
[ -f "$source/filters/400.txt.old" ]
[ "$(cat "$target/filters/400.txt.old")" = disk ]

# The same guard must protect writes before rsync, not just stale-file
# pruning after a stopped checkpoint. Both databases must remain untouched.
printf 'disk-stats\n' >"$target/stats.db"
printf 'ram-stats\n' >"$source/stats.db"
for value in "dir_path: $target" "<<: {dir_path: $target}"; do
	printf 'statistics:\n  %s\n' "$value" >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
	if memory_copy_live_data_locked || memory_copy_stopped_data_locked; then exit 1; fi
	[ "$(cat "$target/stats.db")" = disk-stats ] && [ "$(cat "$source/stats.db")" = ram-stats ]
done
printf 'statistics:\n  dir_path: ""\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"

# Type conflicts fail without deleting disk data or nesting the wrong file.
mkdir "$target/conflict"
printf 'new\n' >"$source/conflict"
if memory_copy_live_data_locked; then exit 1; fi
[ -d "$target/conflict" ]
[ ! -e "$target/conflict/conflict" ]
printf 'ok - block-level RAM write-back reuses data and preserves failure boundaries\n'

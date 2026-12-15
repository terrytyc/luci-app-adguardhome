#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
eval "$(function_body "$init_file" official_stopped)"
load_body="$(function_body "$init_file" load_settings)"
cleanup_body="$(function_body "$init_file" memory_cleanup_locked_command)"
checkpoint_body="$(function_body "$init_file" memory_checkpoint_locked_command)"
copy_body="$(function_body "$init_file" memory_copy_live_data_locked)"
deactivate_body="$(function_body "$init_file" memory_deactivate_locked)"
remove_body="$(function_body "$init_file" memory_remove_active_tree)"
status_body="$(function_body "$init_file" memory_status)"
stopped_body="$(function_body "$init_file" memory_copy_stopped_data_locked)"
eval "$(function_body "$init_file" memory_save_stopped_data_locked)"
quarantine_body="$(function_body "$init_file" memory_quarantine_stopped_conflicts_locked)"
prune_body="$(function_body "$init_file" memory_prune_stopped_data_locked)"
eval "$(function_body "$init_file" memory_walk_data)"
eval "$(function_body "$init_file" memory_collect_old_rules)"
eval "$(function_body "$init_file" ram_paths_compatible)"
eval "$(function_body "$init_file" memory_paths_verified)"

printf '%s\n' "$load_body" | grep -Fq 'Unsafe or incomplete AdGuard Home memory namespace'
printf '%s\n' "$load_body" | grep -Fq 'return 1'
if printf '%s\n' "$load_body" | grep -Fq 'Disk mode remains available'; then
	exit 1
fi
printf '%s\n' "$cleanup_body" | grep -Fq 'load_settings light || return 1'
printf '%s\n' "$status_body" | grep -Fq 'active=invalid'

temporary="$(mktemp -d /tmp/luci-agh-stopped-writeback.XXXXXX)"
trap 'rm -rf "$temporary"' EXIT HUP INT TERM

# Both stopped CLI commands load only identities at entry. The actual copy
# still authenticates both directories before the full source walk or write.
(
	eval "$checkpoint_body"
	eval "$cleanup_body"
	eval "$copy_body"
	eval "$stopped_body"
	eval "$deactivate_body"
	eval "$(function_body "$init_file" memory_stop_error)"
	log_error() { :; }
	events="$temporary/cli-events"
	MEMORY_ACTIVE=1
	MEMORY_WORK_DIR="$temporary/cli-memory"
	MEMORY_BACKING_WORK_DIR="$temporary/cli-backing"
	memory_release_legacy_aliases() { return 0; }
	load_settings() { printf 'load:%s\n' "${1:-full}" >>"$events"; }
	official_running() { return 1; }
	querylog_recover_stopped() { :; }
	memory_state_load() { printf 'state:%s\n' "${1:-full}" >>"$events"; return 1; }
	memory_quarantine_stopped_conflicts_locked() { return 2; }
	memory_prune_stopped_data_locked() { printf 'unexpected prune\n' >>"$events"; }
	memory_bindings_valid() { printf 'unexpected retirement\n' >>"$events"; }
	for action in memory_checkpoint_locked_command memory_cleanup_locked_command; do
		: >"$events"
		if "$action"; then exit 1; fi
		[ "$(cat "$events")" = "$(printf 'load:light\nstate:light')" ]
	done

	# Even after a successful copy and state retirement, cleanup must validate
	# the full RAM tree again before deletion. A failure preserves that tree.
	eval "$remove_body"
	MEMORY_STATE_FILE="$temporary/cli-state"
	MEMORY_RUNTIME_DIR="$temporary/cli-runtime"
	printf 'v5\n' >"$MEMORY_STATE_FILE"
	memory_private_state_file() { [ -f "$1" ]; }
	memory_runtime_dir_valid() { :; }
	tree_is_mount_free() { :; }
	adguard_uid_process_exists() { return 1; }
	mkdir -p "$MEMORY_WORK_DIR/data"
	printf 'keep\n' >"$MEMORY_WORK_DIR/data/value"
	memory_copy_stopped_data_locked() { printf 'copy\n' >>"$events"; }
	memory_bindings_valid() { [ "$1" = "$MEMORY_BACKING_WORK_DIR" ]; }
	memory_state_load() {
		[ "$1" = full ] && [ -f "$temporary/cli-state.retired" ] || return 1
		printf 'full-tree\n' >>"$events"
		return 1
	}
	: >"$events"
	if memory_cleanup_locked_command; then exit 1; fi
	[ "$(cat "$events")" = "$(printf 'load:light\ncopy\nfull-tree')" ]
	[ "$(cat "$MEMORY_WORK_DIR/data/value")" = keep ]
	[ -f "$MEMORY_STATE_FILE.retired" ] && [ ! -e "$MEMORY_STATE_FILE" ]
)

(
	eval "$prune_body"
	MEMORY_WORK_DIR="$temporary/memory"
	MEMORY_BACKING_WORK_DIR="$temporary/backing"
	disk_data="$MEMORY_BACKING_WORK_DIR/data"
	MEMORY_ACTIVE=1
	ADGUARD_UID=853
	ADGUARD_GID=853
	mkdir -p "$MEMORY_WORK_DIR/data/kept dir" \
		"$disk_data/kept dir" \
		"$disk_data/stale dir/nested"
	printf 'new\n' >"$MEMORY_WORK_DIR/data/kept dir/value"
	printf 'new\n' >"$disk_data/kept dir/value"
	printf 'old\n' >"$disk_data/stale dir/nested/value"
	stale_newline="$(printf 'stale\nname')"
	printf 'old\n' >"$disk_data/$stale_newline"

	official_running() { return 1; }
	adguard_uid_process_exists() { return 1; }
	memory_state_load() {
		MEMORY_STATE_PERSISTENT_WORK_DIR="$MEMORY_BACKING_WORK_DIR"
		return 0
	}
	memory_bindings_valid() { return 0; }
	uid853_data_tree_is_writable() { [ "$1" = "$disk_data" ]; }
	log_error() { :; }
	run_bounded() {
		shift 2
		[ "$1" = /sbin/start-stop-daemon ] || return 1
		shift
		executable=""
		while [ "$#" -gt 0 ]; do
			case "$1" in
				-x) executable="$2"; shift 2 ;;
				--) shift; break ;;
				*) shift ;;
			esac
		done
		[ "$executable" = /bin/sh ] || return 1
		busybox ash "$@"
	}

	printf 'statistics:\n  <<: {dir_path: %s}\n' "$disk_data" >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
	if memory_prune_stopped_data_locked; then exit 1; fi
	[ -f "$disk_data/stale dir/nested/value" ] && [ -f "$disk_data/$stale_newline" ]
	printf 'statistics:\n  dir_path: ""\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"
	memory_prune_stopped_data_locked
	[ -f "$disk_data/kept dir/value" ]
	[ ! -e "$disk_data/stale dir" ]
	[ ! -e "$disk_data/$stale_newline" ]

	# Old download remnants and ordinary stale files share bounded batches.
	# An error from the final batch must still prevent a successful stop.
	mkdir -p "$temporary/bin" "$disk_data/filters" "$MEMORY_WORK_DIR/data/filters"
	export PRUNE_EVENTS="$temporary/prune-events"
	cat >"$temporary/bin/rm" <<'SH'
#!/bin/sh
echo "$#" >>"$PRUNE_EVENTS"
[ "${PRUNE_FAIL:-0}" = 0 ] || exit 1
exec /bin/rm "$@"
SH
	chmod +x "$temporary/bin/rm"
	PATH="$temporary/bin:$PATH"
	i=0
	while [ "$i" -lt 300 ]; do
		: >"$disk_data/filters/.$i.txt123"
		: >"$MEMORY_WORK_DIR/data/filters/.$i.txt123"
		: >"$disk_data/filters/obsolete $i"
		i=$((i+1))
	done
	: >"$disk_data/filters/.123.txt456-alt"
	: >"$MEMORY_WORK_DIR/data/filters/.123.txt456-alt"
	memory_prune_stopped_data_locked
	[ "$(find "$disk_data/filters" -type f | wc -l)" = 1 ]
	[ -f "$disk_data/filters/.123.txt456-alt" ]
	[ -f "$MEMORY_WORK_DIR/data/filters/.123.txt123" ]
	awk '$1 > 129 { exit 1 } END { if (!NR || NR > 16) exit 1 }' "$PRUNE_EVENTS"
	: >"$disk_data/failure"
	export PRUNE_FAIL=1
	if memory_prune_stopped_data_locked; then exit 1; fi
	[ -f "$disk_data/failure" ]
)

(
	eval "$stopped_body"
	events="$temporary/events"
	memory_copy_live_data_locked() { printf 'copy\n' >>"$events"; return 1; }
	memory_quarantine_stopped_conflicts_locked() { printf 'quarantine\n' >>"$events"; return 2; }
	memory_prune_stopped_data_locked() { printf 'prune\n' >>"$events"; }
	memory_durability_barrier() { :; }
	if memory_copy_stopped_data_locked; then
		printf 'failed stopped copy unexpectedly pruned data\n' >&2
		exit 1
	fi
	[ "$(cat "$events")" = copy ]
	: >"$events"
	memory_copy_live_data_locked() { printf 'copy\n' >>"$events"; }
	memory_copy_stopped_data_locked
	[ "$(cat "$events")" = "$(printf 'copy\nprune')" ]
)

# BusyBox cp rejects both file-to-directory and directory-to-file changes.
# The stopped path quarantines those old entries, retries, then removes the
# quarantine together with every other stale persistent entry.
(
	eval "$quarantine_body"
	eval "$prune_body"
	eval "$stopped_body"
	MEMORY_WORK_DIR="$temporary/conflict-memory"
	MEMORY_BACKING_WORK_DIR="$temporary/conflict-backing"
	disk_data="$MEMORY_BACKING_WORK_DIR/data"
	MEMORY_ACTIVE=1
	ADGUARD_UID=853
	ADGUARD_GID=853
	mkdir -p "$MEMORY_WORK_DIR/data/to-dir" \
		"$disk_data/to-file" \
		"$disk_data/stale"
	printf 'source file\n' >"$MEMORY_WORK_DIR/data/to-file"
	printf 'source child\n' >"$MEMORY_WORK_DIR/data/to-dir/child"
	printf 'old child\n' >"$disk_data/to-file/child"
	printf 'old file\n' >"$disk_data/to-dir"
	printf 'stale\n' >"$disk_data/stale/value"
	printf 'statistics:\n  dir_path: ""\n' >"$MEMORY_BACKING_WORK_DIR/AdGuardHome.yaml"

	official_running() { return 1; }
	adguard_uid_process_exists() { return 1; }
	memory_state_load() {
		MEMORY_STATE_PERSISTENT_WORK_DIR="$MEMORY_BACKING_WORK_DIR"
		return 0
	}
	memory_bindings_valid() { return 0; }
	uid853_data_tree_is_writable() { [ "$1" = "$disk_data" ]; }
	log_error() { :; }
	chown() { :; }
	chmod() { :; }
	run_bounded() {
		shift 2
		if [ "$1" != /sbin/start-stop-daemon ]; then
			"$@"
			return
		fi
		shift
		executable=""
		while [ "$#" -gt 0 ]; do
			case "$1" in
				-x) executable="$2"; shift 2 ;;
				--) shift; break ;;
				*) shift ;;
			esac
		done
		[ "$executable" = /bin/sh ] || return 1
		busybox ash "$@"
	}
	memory_copy_live_data_locked() {
		busybox cp -pR "$MEMORY_WORK_DIR/data/." "$disk_data/" 2>/dev/null || return 3
	}
	memory_durability_barrier() { :; }

	memory_copy_stopped_data_locked
	[ -f "$disk_data/to-file" ]
	[ "$(cat "$disk_data/to-file")" = 'source file' ]
	[ -d "$disk_data/to-dir" ]
	[ "$(cat "$disk_data/to-dir/child")" = 'source child' ]
	[ ! -e "$disk_data/stale" ]
	[ -z "$(find "$disk_data" -maxdepth 1 -name '.luci-writeback.*' -print)" ]
)

printf 'ok - stopped RAM write-back prunes only after a successful copy\n'

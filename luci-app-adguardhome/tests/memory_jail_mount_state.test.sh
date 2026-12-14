#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"

if grep -Fq 'MANAGED_DATA_JAIL_OPTION=' "$init_file" ||
   grep -Fq 'set "${PLUGIN_CONFIG}.${PLUGIN_SECTION}.managed_data_jail_mount=' "$init_file"; then
	printf 'RAM jail access still writes a duplicate managed_data_jail_mount marker\n' >&2
	exit 1
fi

# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
eval "$(sed -n '/^OFFICIAL_CONFIG=/p; /^OFFICIAL_SECTION=/p' "$init_file")"
for helper in line_list_contains collect_memory_data_jail_mount memory_data_jail_count \
	sync_memory_data_jail_access_persistent; do
	eval "$(function_body "$init_file" "$helper")"
done

TEST_RW=""
TEST_COMMITS=0
TEST_LOADS=0
TEST_RESTORE_ON_COMMIT=0
TEST_FAIL_COMMIT=0

config_load() {
	TEST_LOADS=$((TEST_LOADS + 1))
	TEST_LOADED_RW="$TEST_RW"
}
config_list_foreach() {
	local section="$1" option="$2" callback="$3" value
	[ "$section:$option" = "${OFFICIAL_SECTION}:jail_mount_rw" ] || return 1
	while IFS= read -r value; do
		[ -n "$value" ] || continue
		"$callback" "$value"
	done <<-EOF
	${TEST_LOADED_RW}
	EOF
}

uci() {
	[ "${1:-}" != -q ] || shift
	local command="${1:-}" argument="${2:-}" value target rebuilt
	case "$command:$argument" in
		del_list:${OFFICIAL_CONFIG}.${OFFICIAL_SECTION}.jail_mount_rw=*)
			target="${argument#*=}"
			rebuilt=""
			while IFS= read -r value; do
				[ -n "$value" ] || continue
				[ "$value" != "$target" ] || continue
				if [ -n "$rebuilt" ]; then
					rebuilt="${rebuilt}
${value}"
				else
					rebuilt="$value"
				fi
			done <<-EOF
			${TEST_RW}
			EOF
			# libuci's del_list command succeeds even when the option or exact
			# value is absent.  The production code must inspect the list before
			# treating this return status as evidence of a change.
			TEST_RW="$rebuilt"
			;;
		commit:${OFFICIAL_CONFIG})
			TEST_COMMITS=$((TEST_COMMITS + 1))
			[ "$TEST_FAIL_COMMIT" = 0 ] || return 1
			[ "$TEST_RESTORE_ON_COMMIT" = 0 ] || TEST_RW="${other}
${path_a}"
			;;
		*) return 1 ;;
	esac
}

assert_rw() {
	[ "$TEST_RW" = "$1" ] || {
		printf 'unexpected jail_mount_rw list:\n%s\nexpected:\n%s\n' "$TEST_RW" "$1" >&2
		exit 1
	}
}

other='/mnt/user-owned/cache'
path_a='/etc/AdGuardHome/data'
path_b='/mnt/storage/AdGuardHome/data'
path_old='/srv/old/AdGuardHome/data'

# Disk mode removes only the derived child mount.
MEMORY_ACTIVE=0
MEMORY_BACKING_WORK_DIR=""
previous_work_dir=/etc/AdGuardHome
persistent_work_dir=/etc/AdGuardHome
TEST_RW="${other}
${path_a}"
TEST_COMMITS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 1 ]

# A second disk-mode synchronization must not infer a change merely because
# libuci del_list would return success while the unrelated RW list still exists.
TEST_COMMITS=0
TEST_LOADS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 0 ] || {
	printf 'an unchanged disk-mode RW mount list was committed again\n' >&2
	exit 1
}
[ "$TEST_LOADS" = 1 ] || {
	printf 'unchanged disk mode reloaded the same candidate more than once\n' >&2
	exit 1
}

# RAM mode uses the official work directory jail rule. It must never add
# an extra child mount, even on the first start or after reapplying settings.
MEMORY_ACTIVE=1
MEMORY_BACKING_WORK_DIR=/etc/AdGuardHome
previous_work_dir=/etc/AdGuardHome
persistent_work_dir=/etc/AdGuardHome
TEST_RW="$other"
TEST_COMMITS=0
TEST_LOADS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 0 ]
[ "$TEST_LOADS" = 1 ]
TEST_LOADS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 0 ] || {
	printf 'RAM mode changed an unrelated mount list\n' >&2
	exit 1
}
[ "$TEST_LOADS" = 1 ] || {
	printf 'unchanged RAM mode reloaded an already validated mount count\n' >&2
	exit 1
}

# A transition removes derived child mounts at both A and B in one commit.
MEMORY_ACTIVE=1
MEMORY_BACKING_WORK_DIR=/mnt/storage/AdGuardHome
previous_work_dir=/etc/AdGuardHome
persistent_work_dir=/mnt/storage/AdGuardHome
TEST_RW="${other}
${path_a}
${path_b}"
TEST_COMMITS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 1 ]

# Disabling RAM removes B but preserves an unrelated data mount.
MEMORY_ACTIVE=0
MEMORY_BACKING_WORK_DIR=""
previous_work_dir=/mnt/storage/AdGuardHome
persistent_work_dir=/mnt/storage/AdGuardHome
TEST_RW="${path_old}
${other}
${path_b}"
TEST_COMMITS=0
sync_memory_data_jail_access_persistent
assert_rw "${path_old}
${other}"
[ "$TEST_COMMITS" = 1 ]

# Repeated nonadjacent candidates, including a trailing slash, are checked once.
MEMORY_ACTIVE=0
MEMORY_BACKING_WORK_DIR=/etc/AdGuardHome/
previous_work_dir=/etc/AdGuardHome
persistent_work_dir=/mnt/storage/AdGuardHome
TEST_RW="$other"
TEST_COMMITS=0
TEST_LOADS=0
sync_memory_data_jail_access_persistent
assert_rw "$other"
[ "$TEST_COMMITS" = 0 ]
[ "$TEST_LOADS" = 2 ]

# Native libuci del_list removes every exact duplicate, preserving neighbors.
MEMORY_ACTIVE=1
MEMORY_BACKING_WORK_DIR=/etc/AdGuardHome
previous_work_dir=/etc/AdGuardHome
persistent_work_dir=/etc/AdGuardHome
TEST_RW="${other}
${path_a}
${path_a}
${path_a}-sibling"
TEST_COMMITS=0
sync_memory_data_jail_access_persistent
assert_rw "${other}
${path_a}-sibling"
[ "$TEST_COMMITS" = 1 ]

# A successful commit is insufficient when a legacy mount remains.
TEST_RW="${other}
${path_a}"
TEST_RESTORE_ON_COMMIT=1
TEST_COMMITS=0
TEST_LOADS=0
if sync_memory_data_jail_access_persistent; then
	printf 'a legacy child jail mount survived a successful migration\n' >&2
	exit 1
fi
[ "$TEST_COMMITS" = 1 ]
[ "$TEST_LOADS" = 2 ]
TEST_RESTORE_ON_COMMIT=0
TEST_FAIL_COMMIT=1
if sync_memory_data_jail_access_persistent; then
	printf 'failed UCI commit was accepted\n' >&2
	exit 1
fi

# Exercise the installed wrapper with only the two platform imports replaced.
# Like the official script, the service consumes validated variables locally.
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
wrapper="$script_dir/../root/usr/share/luci-app-adguardhome/ram-service.sh"
sed 's@^initscript=/etc/init.d/adguardhome$@initscript="$fixture/official"@;
	s@\. /lib/functions/procd.sh@. "$fixture/procd.sh"@' "$wrapper" >"$fixture/wrapper"
cat >"$fixture/procd.sh" <<'EOF'
uci_validate_section() {
	[ "$fault" != invalid ] || return 1
	user=adguardhome
	group=adguardhome
	work_dir=/mnt/storage/AdGuardHome
	config_file="$work_dir/AdGuardHome.yaml"
	case "$fault" in
		user) user=root ;;
		group) group=root ;;
		config) config=legacy ;;
		workdir) workdir=legacy ;;
		directory) work_dir=/unexpected ;;
		yaml) config_file=/unexpected/AdGuardHome.yaml ;;
	esac
	return 0
}
EOF
cat >"$fixture/official" <<'EOF'
start() {
	local config="" workdir="" config_file="" work_dir="" user="" group=""
	if [ "$fault" != skipped ]; then
		uci_validate_section adguardhome adguardhome "$section" || return 1
	fi
	service_triggers || return 1
	printf '%s\n' "$config_file" "$work_dir" "$user:$group"
}
EOF
run_wrapper() (
	local fault="$1" action=start_ram section=config
	[ "$fault" != section ] || section=unexpected
	[ "$fault" != action ] || action=reload
	# shellcheck disable=SC1091
	. "$fixture/wrapper"
	start_ram /mnt/storage/AdGuardHome/AdGuardHome.yaml
)
[ "$(run_wrapper normal)" = '/mnt/storage/AdGuardHome/AdGuardHome.yaml
/tmp/luci-app-adguardhome-memory/work
adguardhome:adguardhome' ]
for fault in action section skipped invalid user group config workdir directory yaml; do
	if run_wrapper "$fault"; then
		printf 'RAM wrapper accepted invalid service input: %s\n' "$fault" >&2
		exit 1
	fi
done

printf 'ok - v4 jail migration and isolated official RAM service validation\n'

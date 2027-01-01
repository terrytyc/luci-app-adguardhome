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

# Run the shared worker with isolated UCI/procd and private paths.
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/work" "$fixture/ram"
echo 'fixture' >"$fixture/work/AdGuardHome.yaml"
echo 'binary' >"$fixture/core"
chmod 0755 "$fixture/core"
wrapper="$script_dir/../root/usr/share/luci-app-adguardhome/core-service.sh"
printf '%s\n' '[ "$1" = trusted ] && [ "$fault" != untrusted ]' >"$fixture/manager"
: >"$fixture/switch.lock"
sed -e "s|/usr/libexec/agh-manager/AdGuardHome|$fixture/core|g" \
	-e "s|/tmp/luci-app-adguardhome-memory/work|$fixture/ram|g" \
	-e "s|/usr/share/luci-app-adguardhome/core-manager.sh|$fixture/manager|g" \
	-e "s|/var/run/luci-app-adguardhome-core/switch.lock|$fixture/switch.lock|g" \
	-e "s|/etc/luci-app-adguardhome-core/transaction|$fixture/transaction|g" \
	"$wrapper" >"$fixture/wrapper"
run_wrapper() (
	local fault="$1" action="$2"
	export fault
	. "$fixture/wrapper"
	start() { start_service; }
	config_load() { [ "$1" = aghmanager ]; }
	uci_validate_section() {
		[ "$1:$2:$3" = aghmanager:adguardhome:config ] || return 1
		user=adguardhome group=adguardhome enabled=1
		work_dir="$fixture/work" config_file="$fixture/work/AdGuardHome.yaml"
		gc=40 maxprocs=2 memlimit=33554432 verbose=1
		case "$fault" in
			invalid) return 1 ;;
			disabled) enabled=0 ;;
			user) user=root ;;
			group) group=root ;;
			directory) work_dir=/unexpected ;;
			yaml) config_file=/unexpected/AdGuardHome.yaml ;;
		esac
	}
	id() {
		[ "$fault" != uid ] || { echo 0; return; }
		case "$1" in -u|-g) echo 853 ;; -gn) echo adguardhome ;; esac
	}
	find() { [ "$fault" != find ] && [ "$1" = "$fixture/work" ] && command find "$@"; }
	xargs() {
		cat >/dev/null
		[ "$fault" != chown ] && [ "$*" = '-0 -r chown -h 853:853' ]
	}
	config_list_foreach() { echo "list:$*"; }
	procd_open_instance() { echo "instance:$*"; }
	procd_set_param() { echo "option:$*"; }
	procd_append_param() { echo "append:$*"; }
	procd_add_jail() { echo "jail:$*"; }
	procd_add_jail_mount() { echo "ro:$*"; }
	procd_add_jail_mount_rw() { echo "rw:$*"; }
	procd_close_instance() { echo done; }
	"$action" "$fixture/work/AdGuardHome.yaml"
)
for action in start_disk start_ram; do
	work="$fixture/work"
	[ "$action" != start_ram ] || work="$fixture/ram"
	run_wrapper normal "$action" >"$fixture/instance"
	for line in 'instance:adguardhome' 'option:user adguardhome' 'option:group adguardhome' \
		'option:no_new_privs 1' 'option:respawn' 'jail:aghmanager log procfs' \
		'option:capabilities /etc/capabilities/aghmanager.json' \
		'append:env GOGC=40' 'append:env GOMAXPROCS=2' 'append:env GOMEMLIMIT=33554432' \
		"option:command $fixture/core --config $fixture/work/AdGuardHome.yaml --work-dir $work --logfile syslog --no-check-update" \
		'append:command --verbose' "rw:$fixture/work" "rw:$work" 'ro:/etc/hosts /etc/ssl/certs' \
		'list:config jail_mount procd_add_jail_mount' 'list:config jail_mount_rw procd_add_jail_mount_rw' done; do
		grep -Fxq "$line" "$fixture/instance" || exit 1
	done
	for fault in untrusted invalid disabled user group directory yaml uid find chown; do
		if run_wrapper "$fault" "$action"; then exit 1; fi
	done
	: >"$fixture/transaction"
	if run_wrapper normal "$action"; then exit 1; fi
	rm "$fixture/transaction"
	exec 7>>"$fixture/switch.lock"
	flock -xn 7
	if run_wrapper normal "$action" 7>&-; then exit 1; fi
	exec 7>&-
	ln "$fixture/core" "$fixture/other"
	if run_wrapper normal "$action"; then exit 1; fi
	rm "$fixture/other"
done
for action in start restart boot reload enable; do
	if run_wrapper normal "$action"; then exit 1; fi
done
printf 'ok - shared managed service validates identity, limits, jail and both storage modes\n'

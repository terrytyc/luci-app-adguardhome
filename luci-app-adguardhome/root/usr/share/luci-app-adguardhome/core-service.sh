#!/bin/sh /etc/rc.common
# SPDX-License-Identifier: Apache-2.0

# The coordinator holds the integration lock and has checked the work tree,
# the YAML and any RAM generation. Never infer the active mode from UCI.
USE_PROCD=1
EXTRA_COMMANDS="start_disk start_ram"
case "$action" in
	start_disk|start_ram|stop|disable) ;;
	*) exit 1 ;;
esac

start_disk() {
	[ "$#" = 1 ] && [ -n "$1" ] || exit 1
	# The coordinator normally holds a shared lock. Take our own as well
	# so invoking this internal entry point cannot bypass a pending switch.
	if [ "${AGH_CORE_TRANSACTION:-0}" != 1 ]; then
		[ ! -L /proc/self/fd/180 ] || exec 180<&-
		exec 180</var/run/luci-app-adguardhome-core/switch.lock || exit 1
		/usr/bin/flock -s -n 180 &&
			[ ! -e /etc/luci-app-adguardhome-core/transaction ] &&
			[ ! -L /etc/luci-app-adguardhome-core/transaction ] || exit 1
	fi
	expected_config="$1"
	start
}

start_ram() {
	start_disk "$@"
}

repair_ownership() {
	# Even a no-op chown can copy a firmware file into the writable layer.
	# Preserve errors from both the walk and the batched owner changes.
	local -
	set -o pipefail
	find "$1" -xdev -depth ! \( -user 853 -group 853 \) -print0 |
		xargs -0 -r chown -h 853:853
}

start_service() {
	local config_file work_dir user group verbose gc maxprocs memlimit enabled
	local binary=/usr/libexec/agh-manager/AdGuardHome metadata mode links uid gid size rest
	local config_dir

	# rc.common still submits an empty service map after a failed return.
	# Exit before opening any instance if validation fails.
	[ -f "$binary" ] && [ ! -L "$binary" ] && [ -x "$binary" ] || exit 1
	metadata="$(LC_ALL=C ls -ldn "$binary")" || exit 1
	read -r mode links uid gid size rest <<-EOF
	$metadata
	EOF
	[ "$mode:$links:$uid:$gid" = -rwxr-xr-x:1:0:0 ] && [ "$size" -gt 0 ] || exit 1
	/bin/sh /usr/share/luci-app-adguardhome/core-manager.sh trusted || exit 1
	config_load aghmanager || exit 1
	uci_validate_section aghmanager adguardhome config \
		'enabled:bool:0' 'config_file:string' 'work_dir:string' \
		'user:string' 'group:string' 'verbose:bool:0' \
		'gc:uinteger:0' 'maxprocs:uinteger:0' 'memlimit:uinteger:0' \
		'jail_mount:list(string)' 'jail_mount_rw:list(string)' || exit 1
	[ "$enabled" = 1 ] && [ "$user:$group" = adguardhome:adguardhome ] &&
		[ "$(id -u adguardhome)" = 853 ] && [ "$(id -g adguardhome)" = 853 ] &&
		[ "$(id -gn adguardhome)" = adguardhome ] || exit 1
	config_dir="$work_dir"
	[ "$config_file" = "$expected_config" ] &&
		[ "$config_file" = "$config_dir/AdGuardHome.yaml" ] &&
		[ -d "$config_dir" ] && [ ! -L "$config_dir" ] &&
		[ -f "$config_file" ] && [ ! -L "$config_file" ] || exit 1
	[ "$action" != start_ram ] || work_dir=/tmp/luci-app-adguardhome-memory/work
	[ -d "$work_dir" ] && [ ! -L "$work_dir" ] || exit 1
	# The coordinator already checked ownership of every RAM entry as uid 853.
	repair_ownership "$config_dir" || exit 1

	procd_open_instance adguardhome
	procd_set_param command "$binary" --config "$config_file" --work-dir "$work_dir" \
		--logfile syslog --no-check-update
	[ "$verbose" != 1 ] || procd_append_param command --verbose
	[ "$gc" = 0 ] || procd_append_param env GOGC="$gc"
	[ "$maxprocs" = 0 ] || procd_append_param env GOMAXPROCS="$maxprocs"
	[ "$memlimit" = 0 ] || procd_append_param env GOMEMLIMIT="$memlimit"
	procd_set_param stdout 1
	procd_set_param stderr 1
	procd_set_param user adguardhome
	procd_set_param group adguardhome
	procd_set_param capabilities /etc/capabilities/aghmanager.json
	procd_set_param no_new_privs 1
	procd_set_param respawn
	procd_add_jail aghmanager log procfs
	procd_add_jail_mount_rw "$config_dir"
	[ "$config_dir" = "$work_dir" ] || procd_add_jail_mount_rw "$work_dir"
	procd_add_jail_mount /etc/hosts /etc/ssl/certs
	config_list_foreach config jail_mount procd_add_jail_mount
	config_list_foreach config jail_mount_rw procd_add_jail_mount_rw
	procd_close_instance
}

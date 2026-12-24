# SPDX-License-Identifier: Apache-2.0
# Build a small, self-contained procd entry point from the same expanded
# functions as the coordinator. Reject missing or duplicate definitions.
BEGIN {
	n = split(coordinator ? "MONITOR_INTERVAL NORMALIZER_RUNTIME_DIR INTEGRATION_LOCK" : "INTEGRATION_LOCK CORE_BINARY ADGUARD_UID ADGUARD_GID NORMALIZER_RUNTIME_DIR MEMORY_RUNTIME_DIR MEMORY_WORK_DIR MEMORY_DATA_DIR MAX_WORK_DIR_LENGTH MAX_WORK_DIR_COMPONENT_LENGTH", names)
	for (i = 1; i <= n; i++) variables[names[i]] = 1
	common = "log_error entry_metadata root_private_directory monitor_timer_open monitor_wait monitor_terminate "
	n = split(common (coordinator ? "monotonic_seconds querylog_process_identity monitor_writer_hint monitor_dns_wait monitor" : "root_private_file validate_work_dir validate_managed_work_dir_namespace check_work_dir_fstab_mount validate_work_dir_mount_dependency path_contains_symlink pid_is_supervised_descendant official_core_pids querylog_process_identity querylog_writer_current querylog_load_binding querylog_live_record querylog_kill_group querylog_guard querylog_check_running querylog_monitor"), names)
	for (i = 1; i <= n; i++) functions[names[i]] = 1
	print "#!/bin/sh\n# SPDX-License-Identifier: Apache-2.0"
	print ". /lib/functions.sh"
}
/^[A-Z_]+=/ {
	key = substr($0, 1, index($0, "=") - 1)
	if (key in variables) {
		found[key]++
		print
	}
}
/^[a-z_]+\(\) [({]$/ {
	key = substr($1, 1, length($1) - 2)
	if (key in functions) {
		found[key]++
		copying = 1
	}
}
# The installed init still accepts both legacy actions, but the wait loops
# already live in the two procd entry points. Keep one copy of each.
init_out {
	if (/^(monitor_wait|monitor_terminate|monitor_writer_hint|monitor_dns_wait|monitor|querylog_monitor)\(\) \{$/) {
		omit = 1
		if (key == "monitor" || key == "querylog_monitor") {
			script = key == "monitor" ? "monitor" : "querylog-monitor"
			print key "() { exec /bin/sh /usr/share/luci-app-adguardhome/" script ".sh; }" > init_out
		}
	}
	if (!omit) print > init_out
	if (/^}$/) omit = 0
}
copying {
	if (coordinator) sub(/run_locked /, "monitor_dispatch ")
	print
}
/^[})]$/ { copying = 0 }
END {
	for (key in variables) if (found[key] != 1) exit 1
	for (key in functions) if (found[key] != 1) exit 1
	if (copying || omit) exit 1
	if (coordinator) {
		# Keep lifecycle functions in the per-round command substitution.
		# procd.sh acquires FD 1000 on load. Load only once before monitor()
		# closes it, never under the integration lock or on a scheduled tick.
		print "initscript=/etc/init.d/AdGuardHome action=monitor"
		print ". /lib/functions/procd.sh"
		print "monitor_dispatch() {"
		print "  . \"$initscript\""
		print "  run_locked_body \"$@\""
		print "}"
		print "monitor"
	} else print "querylog_monitor"
}

# This is free software, licensed under the Apache License, Version 2.0 .
#

ADGUARDHOME_SOURCE_DIR:=$(dir $(abspath $(lastword $(MAKEFILE_LIST))))
include $(TOPDIR)/rules.mk
include $(ADGUARDHOME_SOURCE_DIR)scripts/run-bounded.mk
include $(ADGUARDHOME_SOURCE_DIR)scripts/private-files.mk
include $(ADGUARDHOME_SOURCE_DIR)scripts/ram-paths.mk

PKG_NAME:=luci-app-adguardhome
PKG_VERSION:=3.8.19
# Keep this explicitly empty. luci.mk defaults an undefined revision to 1.
PKG_RELEASE:=
PKG_PO_VERSION:=$(PKG_VERSION)
PKG_LICENSE:=Apache-2.0 BSD-3-Clause

LUCI_TITLE:=LuCI support for AdGuard Home
LUCI_PKGARCH:=all
# The SDK csstidy drops @container and leaks mobile rules onto wide screens.
LUCI_MINIFY_CSS:=0
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-digest +ucode-mod-uloop +flock +procd-ujail +dnsmasq +firewall4 +adguardhome +rsync
LUCI_EXTRA_DEPENDS:=adguardhome (>=0.107.76-r1)
LUCI_DESCRIPTION:=LuCI integration for the packaged AdGuard Home service
LUCI_MAINTAINER:=terrytyc
LUCI_URL:=https://github.com/terrytyc/luci-app-adguardhome

define AdGuardHome/UciPendingGuard
# This reports first-install preflight failure; only an already-installed
# pre-commit hook can abort APK before extraction and default_postinst.
pending_uci_changes="$$(uci -q changes 2>/dev/null)" || {
	echo "Unable to inspect pending UCI changes; APK may still install files." >&2
	exit 1
}
[ -z "$$pending_uci_changes" ] || {
	echo "Commit or revert pending UCI changes before installing this package." >&2
	echo "APK may still install files after this package script fails." >&2
	exit 1
}
endef

define AdGuardHome/YamlMaintenance
yaml_job_runtime=/var/run/luci-app-adguardhome-yaml
yaml_job_lock="$${yaml_job_runtime}/update.lock"
yaml_maintenance_marker="$${yaml_job_runtime}/removing"
yaml_maintenance_created=0

root_private_empty_file() {
	root_private_file "$$1" 0
}

begin_yaml_maintenance() {
	if [ -e "$$yaml_job_runtime" ] || [ -L "$$yaml_job_runtime" ]; then
		root_private_directory "$$yaml_job_runtime" || return 1
	else
		mkdir -m 0700 "$$yaml_job_runtime" || return 1
		chown 0:0 "$$yaml_job_runtime" && chmod 0700 "$$yaml_job_runtime" || return 1
	fi
	if [ -e "$$yaml_job_lock" ] || [ -L "$$yaml_job_lock" ]; then
		root_private_empty_file "$$yaml_job_lock" || return 1
	else
		(umask 077; set -C; : >"$$yaml_job_lock") 2>/dev/null || return 1
		chown 0:0 "$$yaml_job_lock" && chmod 0600 "$$yaml_job_lock" || return 1
	fi
	[ ! -e /proc/self/fd/191 ] || return 1
	exec 191>>"$$yaml_job_lock" || return 1
	[ /proc/self/fd/191 -ef "$$yaml_job_lock" ] || return 1
	/usr/bin/flock -x -w 300 191 || return 1
	[ /proc/self/fd/191 -ef "$$yaml_job_lock" ] &&
		root_private_empty_file "$$yaml_job_lock" || return 1
	if [ -e "$$yaml_maintenance_marker" ] || [ -L "$$yaml_maintenance_marker" ]; then
		root_private_empty_file "$$yaml_maintenance_marker" || return 1
	else
		(umask 077; set -C; : >"$$yaml_maintenance_marker") 2>/dev/null || return 1
		yaml_maintenance_created=1
		chown 0:0 "$$yaml_maintenance_marker" &&
			chmod 0600 "$$yaml_maintenance_marker" || return 1
		root_private_empty_file "$$yaml_maintenance_marker" || return 1
	fi
}

rollback_yaml_maintenance() {
	[ "$$yaml_maintenance_created" = 1 ] || return 0
	[ -e /proc/self/fd/191 ] && [ /proc/self/fd/191 -ef "$$yaml_job_lock" ] &&
		root_private_empty_file "$$yaml_maintenance_marker" || return 0
	rm -f "$$yaml_maintenance_marker" 2>/dev/null || true
}

finish_yaml_maintenance() {
	[ -e /proc/self/fd/191 ] && [ /proc/self/fd/191 -ef "$$yaml_job_lock" ] &&
		root_private_directory "$$yaml_job_runtime" &&
		root_private_empty_file "$$yaml_job_lock" &&
		root_private_empty_file "$$yaml_maintenance_marker" || return 1
	rm -f "$$yaml_maintenance_marker" || return 1
	[ ! -e "$$yaml_maintenance_marker" ] && [ ! -L "$$yaml_maintenance_marker" ]
}
endef

define Build/Prepare/luci-app-adguardhome
	printf '%s\n' '$(PKG_VERSION)' >$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/version
	# Invalidate cached LuCI views without shipping duplicate scripts.
	cd $(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/adguardhome && \
		$(foreach view,overview log yaml,mv $(view).js $(view)_$(subst .,_,$(PKG_VERSION)).js || exit 1;)
	cd $(PKG_BUILD_DIR)/htdocs/luci-static/resources && \
		$(foreach module,operation bcrypt,mv adguardhome/$(module).js adguardhome/$(module)_$(subst .,_,$(PKG_VERSION)).js || exit 1;)
	sed -i -E 's/adguardhome\.(operation|bcrypt)\b/adguardhome.\1_$(subst .,_,$(PKG_VERSION))/g' \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/adguardhome/*.js
	sed -i -E 's@"adguardhome/(overview|log|yaml)"@"adguardhome/\1_$(subst .,_,$(PKG_VERSION))"@' \
		$(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-adguardhome.json
	mkdir -p $(PKG_BUILD_DIR)/root/etc/AdGuardHome
	cp -p $(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/default.yaml \
		$(PKG_BUILD_DIR)/root/etc/AdGuardHome/AdGuardHome.yaml
	for file in etc/init.d/AdGuardHome etc/uci-defaults/40_luci-AdGuardHome; do \
		awk -v helper_dir="$(ADGUARDHOME_SOURCE_DIR)scripts" \
			-f $(ADGUARDHOME_SOURCE_DIR)scripts/expand-helpers.awk \
			$(PKG_BUILD_DIR)/root/$$$$file >$(PKG_BUILD_DIR)/root/$$$$file.expanded && \
			touch -r $(PKG_BUILD_DIR)/root/$$$$file $(PKG_BUILD_DIR)/root/$$$$file.expanded && \
			mv $(PKG_BUILD_DIR)/root/$$$$file.expanded $(PKG_BUILD_DIR)/root/$$$$file || exit 1; \
	done
	awk -f $(ADGUARDHOME_SOURCE_DIR)scripts/querylog-monitor.awk \
		$(PKG_BUILD_DIR)/root/etc/init.d/AdGuardHome \
		>$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/querylog-monitor.sh
	awk -v coordinator=1 -v init_out=$(PKG_BUILD_DIR)/root/etc/init.d/AdGuardHome.lean \
		-f $(ADGUARDHOME_SOURCE_DIR)scripts/querylog-monitor.awk \
		$(PKG_BUILD_DIR)/root/etc/init.d/AdGuardHome \
		>$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/monitor.sh
	cd $(PKG_BUILD_DIR)/root/etc/init.d && touch -r AdGuardHome AdGuardHome.lean && mv AdGuardHome.lean AdGuardHome
	find $(PKG_BUILD_DIR)/root $(PKG_BUILD_DIR)/htdocs -type d -exec chmod 0755 {} +
	find $(PKG_BUILD_DIR)/root $(PKG_BUILD_DIR)/htdocs -type f -exec chmod 0644 {} +
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/init.d/AdGuardHome
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/uci-defaults/40_luci-AdGuardHome
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/hotplug.d/acme/95-AdGuardHome
	chmod 0755 $(PKG_BUILD_DIR)/root/lib/apk/commit_hooks.d/90-luci-app-adguardhome
	chmod 0700 $(PKG_BUILD_DIR)/root/etc/AdGuardHome
	chmod 0600 $(PKG_BUILD_DIR)/root/etc/AdGuardHome/AdGuardHome.yaml
	chmod 0644 $(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/default.yaml
	cmp -s $(PKG_BUILD_DIR)/root/etc/AdGuardHome/AdGuardHome.yaml \
		$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/default.yaml
endef

define Package/$(PKG_NAME)/conffiles
/etc/AdGuardHome/AdGuardHome.yaml
/root/.luci-app-adguardhome/
endef

# Stop old services and cores before replacing plugin code; retain user data.
define Package/$(PKG_NAME)/preinst
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] || exit 0

$(AdGuardHome/PrivateFiles)

$(AdGuardHome/YamlMaintenance)

trap 'rollback_yaml_maintenance' 0
trap 'exit 1' HUP INT TERM
begin_yaml_maintenance || {
	echo "Unable to quiesce LuCI YAML updates; APK may still install files." >&2
	exit 1
}

# APK continues after a failed preinst. Keep initialization blocked until
# cleanup succeeds, including when an old coordinator cannot write back RAM.
install_marker="$$yaml_job_runtime/install-incomplete"
if [ -e "$$install_marker" ] || [ -L "$$install_marker" ]; then
	root_private_empty_file "$$install_marker" || exit 1
else
	(umask 077; set -C; : >"$$install_marker") || exit 1
fi
trap - 0
checkpoint="$$yaml_job_runtime/ram-checkpoint"
rm -f "$$checkpoint" "$$yaml_job_runtime/ram-resume" "$$yaml_job_runtime/passwall-retired" || exit 1

$(AdGuardHome/UciPendingGuard)

$(AdGuardHome/RunBounded)

adguardhome_inventory() {
	/usr/bin/ucode -e '
		import * as fs from "fs";
		function normalized(name) { return replace(lc(name), /[-_]/g, ""); }
		function basename(path) { return replace(path, /^.*\//, ""); }
		function core(name) { return normalized(name) == "adguardhome"; }
		function known(name) { return core(name) || normalized(name) == "luciappadguardhome"; }
		let pids = {}, ancestors = {}, services = {};
		for (let pid in fs.lsdir("/proc")) {
			if (!match(pid, /^[0-9]+$$/) || +pid <= 1) continue;
			let exe = fs.readlink(`/proc/$${pid}/exe`);
			if (!exe) continue;
			exe = basename(replace(exe, / \(deleted\)$$/, ""));
			let comm = trim(fs.readfile(`/proc/$${pid}/comm`) || "");
			if (core(exe) || (core(comm) && !match(exe, /^(busybox|sh|ash|bash|dash|ucode|lua|python3?|node)$$/)))
				pids[pid] = true;
		}
		if (ARGV[0] == "pids") { print(join(" ", keys(pids))); exit(0); }
		for (let pid in pids) {
			for (let depth = 0; +pid > 1 && !ancestors[pid] && depth < 64; depth++) {
				ancestors[pid] = true;
				let parent = match(fs.readfile(`/proc/$${pid}/status`) || "", /\nPPid:\s+([0-9]+)/);
				pid = parent ? parent[1] : "0";
			}
		}
		for (let name in fs.lsdir("/etc/init.d") || [])
			if (known(name)) services[name] = true;
		let registered = json(fs.stdin.read("all"));
		if (type(registered) != "object") exit(1);
		for (let name, service in registered) {
			if (known(name)) { services[name] = true; continue; }
			let matched = 0, instances = service.instances || {};
			for (let id, instance in instances)
				if (core(basename(instance.command?.[0] || "")) || ancestors["" + instance.pid]) matched++;
			if (!matched) continue;
			if (matched != length(instances)) {
				warn(`AdGuard Home shares service $${name} with unrelated instances; separate it before installing.\n`);
				exit(1);
			}
			services[name] = true;
		}
		for (let name in services) {
			if (!match(name, /^[A-Za-z0-9_.-]+$$/)) {
				warn(`Unsupported AdGuard Home service name: $${name}\n`);
				exit(1);
			}
		}
		print(join(" ", keys(services)));
	' "$$1"
}

stop_adguardhome_processes() {
	local signal pids remaining
	for signal in TERM KILL; do
		pids="$$(adguardhome_inventory pids)" || return 1
		[ -n "$$pids" ] || return 0
		kill "-$$signal" $$pids 2>/dev/null || true
		remaining=10
		[ "$$signal" != KILL ] || remaining=2
		while [ "$$remaining" -gt 0 ]; do
			sleep 1
			pids="$$(adguardhome_inventory pids)" || return 1
			[ -n "$$pids" ] || return 0
			remaining=$$((remaining - 1))
		done
	done
	echo "AdGuard Home processes are still running; installation cleanup is incomplete." >&2
	return 1
}

# Both old coordinator attempts and DNS withdrawal share one monotonic
# deadline. Never restart the 180-second timeout after a blocked write-back.
coordinator_budget() {
	local now rest
	read -r now rest </proc/uptime || return 1
	now="$${now%%.*}"
	case "$$now" in ''|*[!0-9]*) return 1 ;; esac
	[ -n "$$coordinator_start" ] || coordinator_start="$$now"
	coordinator_left=$$((180 - (now - coordinator_start)))
	[ "$$coordinator_left" -gt 0 ] && [ "$$coordinator_left" -le 180 ]
}

withdraw_after_failed_stop() {
	if [ -n "$$1" ]; then
		run_bounded "$$coordinator_left" 5 /bin/sh /etc/rc.common "$$1" do_redirect 0
	else
		run_bounded "$$coordinator_left" 5 /etc/init.d/AdGuardHome do_redirect 0
	fi
}

stop_coordinator() {
	local details rc=0 adapter=""
	ram_handoff=""
	stop_reason=unknown
	coordinator_budget || { stop_reason=timeout; return 1; }
	# pre-upgrade runs BEFORE the new init script is installed. Keep the
	# old service's stop sequence. Supply the fixed timer and a compatible
	# RAM checkpoint inside rc.common for this invocation only. Never edit it.
	if [ -f /etc/rc.common ] && grep -q '^stop_wrapper_locked()' /etc/init.d/AdGuardHome &&
	   { grep -q 'bounded_sleeper=' /etc/init.d/AdGuardHome ||
	     { { [ -s /tmp/etc/passwall/var ] || [ -s /tmp/etc/passwall2/var ]; } &&
	       grep -q '^notify_passwall()' /etc/init.d/AdGuardHome; } ||
	     { [ "$${PKG_UPGRADE:-}" = 1 ] && [ -f /tmp/luci-app-adguardhome-memory/state ]; }; }; then
		stop_reason=adapter
		adapter="$$(mktemp "$$yaml_job_runtime/.upgrade-stop.XXXXXX")" || return 1
		if ! cat >"$$adapter" <<'AGH_UPGRADE_STOP'
agh_receipt="$$initscript.ram"
initscript=/etc/init.d/AdGuardHome
. "$$initscript" || exit 125
$(AdGuardHome/RunBounded)
$(AdGuardHome/RamPaths)

# Record the actual withdrawal under the writer lock. A worker started by
# the old code could outlive APK and ignore a newly saved opt-out.
notify_passwall() {
	[ -n "$$PW_DNS_OLD" ] && [ "$${passwall_sync:-1}" = 1 ] || return 0
	[ -s /tmp/etc/passwall/var ] || [ -s /tmp/etc/passwall2/var ] || return 0
	(umask 077; set -C; printf '%s\n' "$$PW_DNS_OLD" >"$$YAML_JOB_RUNTIME_DIR/passwall-retired")
}

# An installed v4 coordinator still owns two bind mounts. Only use its
# authenticated, stopped generation, and never change its on-disk script.
agh_same_ram() {
	[ "$${MEMORY_STATE_FILE:-}" = /tmp/luci-app-adguardhome-memory/state ] &&
	[ "$${MEMORY_STATE_VALIDATED:-}" = 1 ] && [ "$${MEMORY_ACTIVE:-}" = 1 ] &&
	[ "$${MEMORY_STOP_COMMITTED:-0}" = 0 ] &&
	[ "$${service_enabled:-}" = 1 ] && [ "$${memory_requested:-}" = 1 ] &&
	[ -n "$$persistent_work_dir" ] && [ "$$persistent_work_dir" = "$$MEMORY_BACKING_WORK_DIR" ] &&
	[ "$$persistent_work_dir" = "$$MEMORY_STATE_PERSISTENT_WORK_DIR" ] &&
	[ ! -e "$$MEMORY_STATE_FILE.retired" ] && [ ! -L "$$MEMORY_STATE_FILE.retired" ] &&
	[ ! -e "$$MEMORY_RUNTIME_DIR/mount-mismatch" ] && [ ! -L "$$MEMORY_RUNTIME_DIR/mount-mismatch" ] &&
	IFS= read -r agh_header <"$$MEMORY_STATE_FILE" &&
	case "$$agh_header" in version=4|version=5) return 0 ;; *) return 1 ;; esac
}

agh_mount_matches() {
	[ -d "$$1" ] && [ ! -L "$$1" ] && [ "$$1" -ef "$$2" ] &&
		path_is_exact_mountpoint "$$1" && tree_has_no_nested_mounts "$$1"
}

agh_unmount() {
	local message
	message="$$(LC_ALL=C /bin/umount "$$1" 2>&1)" && return 0
	case "$$message" in
		*"Resource busy"*|*"resource busy"*|*"target is busy"*) return 2 ;;
		*) return 1 ;;
	esac
}

agh_disk_exposed() {
	memory_runtime_dir_valid && tree_is_mount_free "$$target" &&
		tree_is_mount_free "$$MEMORY_WORK_DIR" &&
		memory_backing_identity "$$persistent_work_dir" &&
		[ "$$MEMORY_IDENTITY_DEVICE:$$MEMORY_IDENTITY_INODE" = "$$MEMORY_STATE_BACKING_DEVICE:$$MEMORY_STATE_BACKING_INODE" ] &&
		memory_suspended_identities_match "$$persistent_work_dir" \
			"$$MEMORY_STATE_PERSISTENT_DATA_DEVICE" "$$MEMORY_STATE_PERSISTENT_DATA_INODE" \
			"$$MEMORY_STATE_MEMORY_DATA_DEVICE" "$$MEMORY_STATE_MEMORY_DATA_INODE"
}

# If v5 publication failed, return the original mounts to v4. Never cover a
# changed target, even on old releases whose rollback did not check it.
agh_restore_v4() {
	local current
	IFS= read -r current <"$$MEMORY_STATE_FILE" || return 1
	[ "$$current" = version=4 ] || return 0
	official_stopped && ! adguard_uid_process_exists || return 1
	if ! path_is_exact_mountpoint "$$parked"; then
		if [ "$$created" = 1 ]; then rmdir "$$parked" || return 1; fi
		memory_bindings_valid "$$persistent_work_dir" && return 0
		agh_disk_exposed &&
			memory_restore_data_bindings_after_suspend_failure "$$persistent_work_dir"
		return
	fi
	agh_disk_exposed && agh_mount_matches "$$parked" "$$MEMORY_DATA_DIR" || return 1
	if ! path_is_exact_mountpoint "$$alias"; then
		# The alias was released before the atomic state rename failed.
		if [ -e "$$alias" ] || [ -L "$$alias" ]; then
			root_private_directory "$$alias" && rmdir "$$alias" || return 1
		fi
		mkdir -m 0700 "$$alias" && root_private_directory "$$alias" &&
			/bin/mount -o bind "$$target" "$$alias" || return 1
	fi
	agh_mount_matches "$$alias" "$$target" &&
		/bin/mount -o move "$$parked" "$$target" && rmdir "$$parked" &&
		memory_bindings_valid "$$persistent_work_dir"
}

agh_migrate_v4() (
	local target="$$persistent_work_dir/data" alias="$$MEMORY_BACKING_DATA_MOUNT"
	local parked="$$MEMORY_RUNTIME_DIR/legacy-overlay" stage created=0
	[ "$$MEMORY_RUNTIME_DIR" = /tmp/luci-app-adguardhome-memory ] &&
		[ "$$alias" = "$$MEMORY_RUNTIME_DIR/backing-data" ] &&
		[ "$$MEMORY_DATA_DIR" = "$$MEMORY_RUNTIME_DIR/work/data" ] &&
		[ ! -e "$$parked" ] && [ ! -L "$$parked" ] || exit 1
	# Allocate both private files before disturbing either mount. The first
	# line is the only difference between v4 and v5 state records.
	stage="$$(mktemp "$$MEMORY_RUNTIME_DIR/.state.XXXXXX")" || exit 1
	trap 'rm -f "$$stage"' 0
	trap 'exit 1' HUP INT TERM
	sed '1s/^version=4$$/version=5/' "$$MEMORY_STATE_FILE" >"$$stage" &&
		memory_private_state_file "$$stage" && grep -qx 'version=5' "$$stage" &&
		{ [ "$${agh_retry:-0}" = 1 ] || (umask 077; set -C; cat "$$stage" >"$$agh_receipt"); } &&
		memory_bindings_valid "$$persistent_work_dir" || exit 1
	trap 'agh_restore_v4 || log_error "Could not restore v4 RAM mounts; recovery data retained"; rm -f "$$stage"' 0
	if agh_unmount "$$target"; then
		:
	else
		[ "$$?" = 2 ] || exit 1
		# A shell may still be inside data/. Move its mount away from the
		# persistent path without invalidating any held directory or file.
		memory_bindings_valid "$$persistent_work_dir" || exit 1
		mkdir -m 0700 "$$parked" || exit 1
		created=1
		root_private_directory "$$parked" &&
			/bin/mount -o move "$$target" "$$parked" &&
			agh_mount_matches "$$parked" "$$MEMORY_DATA_DIR" || exit 1
	fi
	agh_disk_exposed && agh_mount_matches "$$alias" "$$target" || exit 1
	if agh_unmount "$$alias"; then
		tree_is_mount_free "$$alias" && root_private_directory "$$alias" &&
			rmdir "$$alias" || exit 1
	else
		[ "$$?" = 2 ] && agh_mount_matches "$$alias" "$$target" || exit 1
	fi
	agh_disk_exposed && official_stopped && ! adguard_uid_process_exists &&
		memory_private_state_file "$$MEMORY_STATE_FILE" &&
		sed '1s/^version=5$$/version=4/' "$$stage" | cmp -s - "$$MEMORY_STATE_FILE" &&
		mv -f "$$stage" "$$MEMORY_STATE_FILE" || exit 1
	trap - 0 HUP INT TERM
)

# APK may install v5 even if the v4 coordinator failed to checkpoint.
# Retry only an intact pair under the same writer lock. Releasing the old
# mounts is NOT a checkpoint. The ordinary v5 stop below must still copy,
# prune, sync and prove the result before the installation gate can open.
agh_retry_v4_locked() {
	local agh_retry=1 persistent_work_dir MEMORY_BACKING_DATA_MOUNT="$$MEMORY_RUNTIME_DIR/backing-data"
	official_stopped && ! adguard_uid_process_exists &&
		[ ! -e "$$MEMORY_STATE_FILE.retired" ] && [ ! -L "$$MEMORY_STATE_FILE.retired" ] &&
		[ ! -e "$$MEMORY_RUNTIME_DIR/mount-mismatch" ] && [ ! -L "$$MEMORY_RUNTIME_DIR/mount-mismatch" ] || return 1
	# run_locked isolates these definitions from all normal v5 operations.
	memory_suspended_identities_match() { memory_binding_identities_match "$$@"; }
	memory_bindings_valid() {
		agh_mount_matches "$$1/data" "$$MEMORY_DATA_DIR" &&
			tree_is_mount_free "$$MEMORY_WORK_DIR" &&
			path_is_exact_mountpoint "$$MEMORY_BACKING_DATA_MOUNT" &&
			tree_has_no_nested_mounts "$$MEMORY_BACKING_DATA_MOUNT" &&
			memory_backing_identity "$$MEMORY_BACKING_DATA_MOUNT" &&
			[ "$$MEMORY_IDENTITY_DEVICE:$$MEMORY_IDENTITY_INODE" = "$$MEMORY_STATE_PERSISTENT_DATA_DEVICE:$$MEMORY_STATE_PERSISTENT_DATA_INODE" ] &&
			memory_backing_identity "$$MEMORY_DATA_DIR" &&
			[ "$$MEMORY_IDENTITY_DEVICE:$$MEMORY_IDENTITY_INODE" = "$$MEMORY_STATE_MEMORY_DATA_DEVICE:$$MEMORY_STATE_MEMORY_DATA_INODE" ]
	}
	agh_validate_v4() {
		local MEMORY_STATE_PERSISTENT_DATA_DEVICE="$$2" MEMORY_STATE_PERSISTENT_DATA_INODE="$$3"
		local MEMORY_STATE_MEMORY_DATA_DEVICE="$$4" MEMORY_STATE_MEMORY_DATA_INODE="$$5"
		validate_work_dir_mount_dependency "$$1" && memory_active_tree_valid "$$1"
	}
	memory_restore_data_bindings_after_suspend_failure() {
		if ! path_is_exact_mountpoint "$$alias"; then
			if [ -e "$$alias" ] || [ -L "$$alias" ]; then
				root_private_directory "$$alias" && rmdir "$$alias" || return 1
			fi
			mkdir -m 0700 "$$alias" && root_private_directory "$$alias" &&
				/bin/mount -o bind "$$target" "$$alias" || return 1
		fi
		agh_mount_matches "$$alias" "$$target" && agh_disk_exposed &&
			/bin/mount -o bind "$$MEMORY_DATA_DIR" "$$target" && memory_bindings_valid "$$1"
	}
	memory_state_load upgrade_v4 || return 1
	persistent_work_dir="$$MEMORY_STATE_PERSISTENT_WORK_DIR"
	agh_migrate_v4
}

# A v5 coordinator from 3.7.0 could have started with a merged YAML
# path pointing at the persistent data tree. Never let its fallback stop
# overwrite or prune that tree, including during a change of workdir.
if type memory_release_legacy_aliases >/dev/null 2>&1 &&
   memory_runtime_dir_valid && memory_private_state_file "$$MEMORY_STATE_FILE" &&
   IFS= read -r agh_header <"$$MEMORY_STATE_FILE" && [ "$$agh_header" = version=5 ]; then
	(memory_state_load light &&
	 ram_paths_compatible "$$MEMORY_STATE_PERSISTENT_WORK_DIR/AdGuardHome.yaml" "$$MEMORY_STATE_PERSISTENT_WORK_DIR") ||
		exit 126
fi

if type memory_release_legacy_aliases >/dev/null 2>&1 &&
   memory_runtime_dir_valid && memory_private_state_file "$$MEMORY_STATE_FILE" &&
   IFS= read -r agh_header <"$$MEMORY_STATE_FILE" && [ "$$agh_header" = version=4 ]; then
	run_locked agh_retry_v4_locked || exit 125
fi

if [ "$${PKG_UPGRADE:-}" = 1 ] && [ -f /tmp/luci-app-adguardhome-memory/state ] &&
   type memory_copy_stopped_data_locked >/dev/null 2>&1 &&
   type memory_bindings_valid >/dev/null 2>&1 &&
   (read_settings light && agh_same_ram &&
    ram_paths_compatible "$$persistent_work_dir/AdGuardHome.yaml" "$$persistent_work_dir"); then
	# Called under the integration lock, after DNS withdrawal and writer
	# shutdown. A zero exit alone is never proof of a completed checkpoint.
	memory_deactivate_locked() {
		local agh_header
		agh_same_ram && official_stopped && ! adguard_uid_process_exists &&
			memory_copy_stopped_data_locked && agh_same_ram &&
			memory_bindings_valid "$$MEMORY_BACKING_WORK_DIR" &&
			official_stopped && ! adguard_uid_process_exists || return 1
		if [ "$$agh_header" = version=4 ]; then
			agh_migrate_v4
		else
			(umask 077; set -C; cat "$$MEMORY_STATE_FILE" >"$$agh_receipt")
		fi
	}
fi
AGH_UPGRADE_STOP
		then
			rm -f "$$adapter"
			return 1
		fi
		stop_reason=unknown
	fi
	# The installed script may predate structured cleanup diagnostics.
	# Drain stderr but keep at most 4 KiB in memory, never echo its contents.
	# Keep the reader in the same timed session. An old helper may exit
	# while one of its descendants still holds the diagnostic pipe open.
	details="$$(run_bounded "$$coordinator_left" 5 /bin/sh -c '
		set -o pipefail
		export LC_ALL=C
		if [ -n "$$2" ]; then
			/bin/sh /etc/rc.common "$$2" stop 2>&1 >/dev/null | { dd bs=512 count=8 2>/dev/null; cat >/dev/null; }
		else
			"$$1" stop 2>&1 >/dev/null | { dd bs=512 count=8 2>/dev/null; cat >/dev/null; }
		fi
	' AGHStop /etc/init.d/AdGuardHome "$$adapter")" || rc=$$?
	# Keep the same adapter for a failed stop. Only the old coordinator
	# can safely withdraw DNS before any supervised processes are deleted.
	if [ "$$rc" != 0 ] && [ "$$rc" != 124 ] && [ "$$rc" != 126 ] &&
	   [ "$$coordinator_retry" = 0 ] && grep -q '^stop_wrapper_locked()' /etc/init.d/AdGuardHome; then
		if grep -q '^clear_recorded_integration_locked()' /etc/init.d/AdGuardHome &&
		   ! { coordinator_budget && withdraw_after_failed_stop "$$adapter" >/dev/null 2>&1; }; then
			[ -z "$$adapter" ] || rm -f "$$adapter" "$$adapter.ram"
			echo "Unable to withdraw DNS takeover; retaining the supervised AdGuard Home service." >&2
			exit 1
		fi
		coordinator_retry=1
	fi
	if [ -n "$$adapter" ]; then
		rm -f "$$adapter" || return 1
		if [ "$$rc" = 0 ] && [ -f "$$adapter.ram" ]; then
			ram_handoff="$$adapter.ram"
			trap 'rm -f "$$ram_handoff"' 0
		else
			rm -f "$$adapter.ram" || return 1
		fi
	fi
	[ "$$rc" != 0 ] || return 0
	case "$$rc:$$details" in
		126:*) stop_reason=paths ;;
		124:*) stop_reason=timeout ;;
		*"mount busy after retries"*) stop_reason=busy ;;
		*umount:*busy*) stop_reason=legacy-busy ;;
		*"AdGuard Home RAM stop:"*) stop_reason=ram ;;
	esac
	return 1
}

cleanup_incomplete() {
	echo "Unable to finish coordinator cleanup; recovery data was kept." >&2
	case "$$stop_reason" in
		paths)
			echo "Cannot verify RAM data ownership. Preserve both data directories and check YAML paths before repair." >&2
			exit 1 ;;
		busy|legacy-busy) echo "RAM mount busy. Leave data directories and close files held there." >&2 ;;
		timeout) echo "AdGuard Home coordinator cleanup timed out." >&2 ;;
		*) echo "Check logread for AdGuard Home stop, write-back, sync and mount errors." >&2 ;;
	esac
	echo "Keep the router running. After resolving the cause, run: apk fix luci-app-adguardhome" >&2
	exit 1
}

program_files="/etc/init.d/AdGuardHome /etc/uci-defaults/40_luci-AdGuardHome /etc/hotplug.d/acme/95-AdGuardHome"
for file in $$program_files; do
	for target in "$$file" "$$file.apk-new"; do
		owner="$$(apk info --who-owns --quiet "$$target" 2>/dev/null)"
		case "$$owner" in
			''|luci-app-adguardhome|luci-app-AdGuardHome) ;;
			*) echo "$$target is owned by $$owner; resolve the package conflict before installing." >&2; exit 1 ;;
		esac
	done
done
# Discover supervision before stopping a core and losing its parent chain.
services="$$(ubus -t 5 -S call service list | adguardhome_inventory services)" || {
	echo "Unable to identify old AdGuard Home services; installation cleanup is incomplete." >&2
	exit 1
}
coordinator_retry=0
coordinator_start=
ram_handoff=
cd / || exit 1
if [ -e /etc/init.d/AdGuardHome ] || [ -L /etc/init.d/AdGuardHome ]; then
	if [ -f /etc/init.d/AdGuardHome ] && [ ! -L /etc/init.d/AdGuardHome ] &&
	   [ -x /etc/init.d/AdGuardHome ]; then
		stop_coordinator || {
			case "$$stop_reason" in timeout|adapter|paths) cleanup_incomplete ;; esac
			echo "AdGuard Home stop incomplete; checking for remaining core processes." >&2
		}
	fi
fi

for service in $$services; do
	service_script="/etc/init.d/$$service"
	if [ -f "$$service_script" ] && [ ! -L "$$service_script" ] && [ -x "$$service_script" ]; then
		[ "$$service" = AdGuardHome ] ||
			run_bounded 180 5 "$$service_script" stop >/dev/null 2>&1 || true
		run_bounded 5 1 "$$service_script" disable >/dev/null 2>&1 || true
	fi
	# Disabling boot links alone does not cancel a live procd respawn.
	ubus -t 5 call service delete "{\"name\":\"$$service\"}" >/dev/null 2>&1 || true
	service_target="$$(readlink -f "$$service_script")"
	[ -n "$$service_target" ] || continue
	for link in /etc/rc.d/[SK][0-9][0-9]*; do
		[ -L "$$link" ] || continue
		[ "$$(readlink -f "$$link")" != "$$service_target" ] || rm -f "$$link" || exit 1
	done
done
stop_adguardhome_processes || exit 1
# procd deletes a service after its last instance exits. A monitor sleeping
# inside ash may need procd's termination timeout before that happens.
remaining=10
while :; do
	cleanup_rc=0
	ubus -t 5 -S call service list | /usr/bin/ucode -e '
	import { stdin } from "fs";
	let registered;
	try { registered = json(stdin.read("all")); } catch (e) { exit(2); }
	if (type(registered) != "object") exit(2);
	for (let name in ARGV) if (registered[name]) exit(1);
	' $$services || cleanup_rc=$$?
	[ "$$cleanup_rc" != 0 ] || break
	[ "$$cleanup_rc" = 1 ] || {
		echo "Unable to inspect old AdGuard Home services; installation cleanup is incomplete." >&2
		exit 1
	}
	[ "$$remaining" -gt 0 ] || {
		echo "Old AdGuard Home services are still registered; installation cleanup is incomplete: $$services" >&2
		exit 1
	}
	sleep 1
	remaining=$$((remaining - 1))
done

# A leftover core under the same uid can make the first stop fail. Retry the
# coordinator now, and never discard a failed RAM write-back or DNS restore.
if [ "$$coordinator_retry" = 1 ]; then
	# Older releases retry neither mount and can fail silently. Give transient
	# readers time to exit without repeatedly copying the whole RAM tree.
	if [ -f /tmp/luci-app-adguardhome-memory/state ]; then
		case "$$stop_reason" in
			busy) cleanup_incomplete ;;
			legacy-busy|unknown)
				coordinator_budget && [ "$$coordinator_left" -gt 3 ] ||
					{ stop_reason=timeout; cleanup_incomplete; }
				echo "Waiting for AdGuard Home RAM data to be released before retrying cleanup." >&2
				sleep 3 || cleanup_incomplete
				;;
		esac
	fi
	stop_coordinator || cleanup_incomplete
fi
ram_state=/tmp/luci-app-adguardhome-memory/state
if [ -e "$$ram_state.retired" ] || [ -L "$$ram_state.retired" ]; then
	cleanup_incomplete
fi
if [ -n "$$ram_handoff" ]; then
	root_private_file "$$ram_handoff" && root_private_file "$$ram_state" &&
		cmp -s "$$ram_handoff" "$$ram_state" || cleanup_incomplete
	# The new defaults script must independently validate and consume it.
	mv "$$ram_handoff" "$$checkpoint" || exit 1
elif [ -e "$$ram_state" ] || [ -L "$$ram_state" ]; then
	echo "AdGuard Home RAM write-back is incomplete; memory data was kept." >&2
	exit 1
fi

# These are executable plugin files, not user configuration. Removing only
# these targets prevents APK from retaining modified old code as .apk-new.
for file in $$program_files; do
	rm -f "$$file" "$$file.apk-new" || exit 1
done
rm -f "$$install_marker" || exit 1
trap - 0 HUP INT TERM
exit 0
endef

define Package/$(PKG_NAME)/postinst
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] || exit 0

$(AdGuardHome/PrivateFiles)

$(AdGuardHome/YamlMaintenance)

begin_yaml_maintenance || {
	echo "Unable to preserve the LuCI YAML maintenance gate." >&2
	exit 1
}

if [ -e /etc/uci-defaults/40_luci-AdGuardHome ] ||
   [ -L /etc/uci-defaults/40_luci-AdGuardHome ]; then
	echo "AdGuard Home initialization failed; installed files were kept for repair." >&2
	exit 1
fi

# default_postinst enables init scripts only on first install. Recreate the
# new coordinator's boot links after clearing the previous service on upgrade.
/etc/init.d/AdGuardHome enable >/dev/null 2>&1 || exit 1
rm -f "$$yaml_job_runtime/ram-resume" || exit 1

rm -f /tmp/luci-indexcache.* || exit 1
if [ -L /tmp/luci-modulecache ] || [ -f /tmp/luci-modulecache ]; then
	rm -f /tmp/luci-modulecache || exit 1
elif [ -d /tmp/luci-modulecache ]; then
	rm -rf /tmp/luci-modulecache/ || exit 1
fi
# Load the updated RPC module without restarting the shared daemon.
[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || exit 1
install_rc=0
/etc/init.d/AdGuardHome install_check >/dev/null || {
	echo "AdGuard Home files were installed, but service verification failed; check the plugin and core logs." >&2
	install_rc=1
}
finish_yaml_maintenance || exit 1
exit "$$install_rc"
endef

define Package/$(PKG_NAME)/prerm
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] || exit 0
case "$$PKG_UPGRADE:$$1" in
	1:*|*:upgrade) exit 0 ;;
esac

$(AdGuardHome/RunBounded)

$(AdGuardHome/PrivateFiles)

runtime_dir=/var/run/luci-app-adguardhome
remove_state="$$runtime_dir/remove-ok"
if [ -e "$$runtime_dir" ] || [ -L "$$runtime_dir" ]; then
	root_private_directory "$$runtime_dir" || exit 1
else
	mkdir -m 0700 "$$runtime_dir" || exit 1
	chown 0:0 "$$runtime_dir" && chmod 0700 "$$runtime_dir" || exit 1
fi
# A previous failed post-deinstall may have left a success marker. Invalidate
# it before this removal can fail, including maintenance or service preflight.
if [ -e "$$remove_state" ] || [ -L "$$remove_state" ]; then
	root_private_file "$$remove_state" && rm -f "$$remove_state" || exit 1
fi

$(AdGuardHome/YamlMaintenance)

# APK continues removal even if pre-deinstall fails. Never restart a service
# whose coordinator files are about to be removed; retain failed-stop state.
trap 'rollback_yaml_maintenance' 0
trap 'exit 1' HUP INT TERM
begin_yaml_maintenance || {
	echo "Unable to quiesce LuCI YAML updates; APK may still remove files." >&2
	exit 1
}

if [ -x /etc/init.d/AdGuardHome ]; then
	run_bounded 180 5 env LUCI_ADGUARDHOME_PRERM_PHASE=bounded /etc/init.d/AdGuardHome stop >/dev/null 2>&1 || exit 1
fi
if [ -x /etc/init.d/adguardhome ]; then
	/etc/init.d/adguardhome disable >/dev/null 2>&1 || exit 1
fi

# Leave the current UCI, YAML and data in place for an explicit reinstall.
(umask 077; printf '1\n' >"$$remove_state") || exit 1
chown 0:0 "$$remove_state" && chmod 0600 "$$remove_state" || exit 1
trap - 0 HUP INT TERM
exit 0
endef

define Package/$(PKG_NAME)/postrm
#!/bin/sh
case "$$PKG_UPGRADE:$$1" in
	1:*|*:upgrade) exit 0 ;;
esac
rm -f "$$IPKG_INSTROOT/lib/upgrade/keep.d/luci-app-adguardhome"
[ -z "$$IPKG_INSTROOT" ] || exit 0

$(AdGuardHome/PrivateFiles)

$(AdGuardHome/YamlMaintenance)

begin_yaml_maintenance || {
	echo "Unable to preserve the LuCI YAML maintenance gate." >&2
	exit 1
}

snapshot_dir=/root/.luci-app-adguardhome
runtime_dir=/var/run/luci-app-adguardhome
remove_state="$$runtime_dir/remove-ok"
root_private_directory "$$runtime_dir" && root_private_file "$$remove_state" &&
	grep -qx '1' "$$remove_state" || {
	echo "The verified AdGuard Home removal state is missing." >&2
	echo "Check DNS and RAM recovery before rebooting. Keep the router running and preserve the data directories." >&2
	exit 1
}
managed_snapshot="$$snapshot_dir/managed-adguardhome.config"
if [ -e "$$managed_snapshot" ] || [ -L "$$managed_snapshot" ]; then
	root_private_directory "$$snapshot_dir" && root_private_file "$$managed_snapshot" || exit 1
	rm -f "$$managed_snapshot" || exit 1
fi
rmdir "$$snapshot_dir" 2>/dev/null || true
for applied_state in "$$runtime_dir/applied-runtime" "$$runtime_dir"/.applied-runtime.?????? "$$runtime_dir/apk-core-before"; do
	[ -e "$$applied_state" ] || [ -L "$$applied_state" ] || continue
	root_private_file "$$applied_state" || exit 1
	rm -f "$$applied_state" || exit 1
done
rm -f "$$remove_state" || exit 1
rmdir "$$runtime_dir" 2>/dev/null || true

rm -f /tmp/luci-indexcache.*
if [ -L /tmp/luci-modulecache ] || [ -f /tmp/luci-modulecache ]; then
	rm -f /tmp/luci-modulecache
elif [ -d /tmp/luci-modulecache ]; then
	rm -rf /tmp/luci-modulecache/
fi
[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || exit 1
finish_yaml_maintenance || exit 1
exit 0
endef

define Package/luci-i18n-adguardhome-zh-cn/preinst
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] || exit 0

$(AdGuardHome/UciPendingGuard)
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# APK has native file replacement metadata; this SDK exposes only its raw
# package arguments here. Do not provide the alias and run unknown removal hooks.
APK_SCRIPTS_luci-app-adguardhome += --info "replaces:luci-app-AdGuardHome"

# call BuildPackage - OpenWrt buildroot signature

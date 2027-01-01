# This is free software, licensed under the Apache License, Version 2.0 .
#

ADGUARDHOME_SOURCE_DIR:=$(dir $(abspath $(lastword $(MAKEFILE_LIST))))
include $(TOPDIR)/rules.mk
include $(ADGUARDHOME_SOURCE_DIR)scripts/run-bounded.mk
include $(ADGUARDHOME_SOURCE_DIR)scripts/private-files.mk

PKG_NAME:=luci-app-adguardhome-manager
LUCI_BASENAME:=adguardhome-manager
PKG_VERSION:=4.0.8
# Keep this explicitly empty. luci.mk defaults an undefined revision to 1.
PKG_RELEASE:=
PKG_PO_VERSION:=$(PKG_VERSION)
PKG_LICENSE:=Apache-2.0 BSD-3-Clause

LUCI_TITLE:=LuCI support for AdGuard Home
LUCI_PKGARCH:=all
# The SDK csstidy drops @container and leaks mobile rules onto wide screens.
LUCI_MINIFY_CSS:=0
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-digest +ucode-mod-uloop +flock +procd-ujail +dnsmasq +firewall4 +rsync +curl +ca-bundle +gpgv2
LUCI_DESCRIPTION:=LuCI management and supervised runtime for AdGuard Home
LUCI_MAINTAINER:=terrytyc
LUCI_URL:=https://github.com/terrytyc/luci-app-adguardhome

# A manual first-install APK only. Never put this variant in the noarch feed.
ifeq ($(AGH_FULL_APK),1)
  LUCI_PKGARCH:=x86_64
  AGH_FULL_REVISION:=-r1
  PKG_LICENSE+= GPL-3.0-only
  LUCI_DESCRIPTION+= (includes the official Linux amd64 core and Chinese translation)
  define AdGuardHome/FullLocale
	mkdir -p $(PKG_BUILD_DIR)/root/usr/lib/lua/luci/i18n
	po2lmo ./po/zh_Hans/AdGuardHome.po $(PKG_BUILD_DIR)/root/usr/lib/lua/luci/i18n/AdGuardHome-full.zh-cn.lmo
  endef

  define AdGuardHome/InstallBundledCore
# The seed operation uses the normal writer lock and verifies the official
# archive. Release the postinst lock first, after all maintenance finished.
exec 191>&-
[ "$$install_rc" = 0 ] || exit "$$install_rc"
# Register the bundled catalogue without changing the active language.
if uci -q get luci.languages >/dev/null && ! uci -q get luci.languages.zh_cn >/dev/null; then
	[ -z "$$(uci -q changes luci || echo error)" ] &&
		uci set 'luci.languages.zh_cn=简体中文 (Simplified Chinese)' && uci commit luci || exit 1
fi
/bin/sh /usr/share/luci-app-adguardhome/core-manager.sh seed \
	/usr/share/luci-app-adguardhome/bootstrap.tar.gz || {
	echo "Bundled core installation failed. Check storage and the AdGuard Home log before retrying." >&2
	exit 1
}
/etc/init.d/AdGuardHome install_check || exit 1
  endef
endif

# luci.mk has no USERID or CONFLICTS inputs. Override just the main package
# metadata so the generated APK creates the service user before uci-defaults.
override define Package/$(PKG_NAME)
  SECTION:=$(LUCI_SECTION)
  CATEGORY:=$(LUCI_CATEGORY)
  SUBMENU:=$(LUCI_SUBMENU)
  TITLE:=$(LUCI_TITLE)
  DEPENDS:=$(LUCI_DEPENDS)
  VERSION:=$(PKG_VERSION)$(AGH_FULL_REVISION)
  PKGARCH:=$(LUCI_PKGARCH)
  URL:=$(LUCI_URL)
  MAINTAINER:=$(LUCI_MAINTAINER)
  USERID:=adguardhome=853:adguardhome=853
  CONFLICTS:=luci-app-adguardhome
endef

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
	$(AdGuardHome/FullLocale)
	printf '%s\n' '$(PKG_VERSION)' >$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/version
	# Invalidate cached LuCI views without shipping duplicate scripts.
	cd $(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/adguardhome && \
		$(foreach view,overview log yaml core,mv $(view).js $(view)_$(subst .,_,$(PKG_VERSION)).js || exit 1;)
	cd $(PKG_BUILD_DIR)/htdocs/luci-static/resources && \
		$(foreach module,operation bcrypt,mv adguardhome/$(module).js adguardhome/$(module)_$(subst .,_,$(PKG_VERSION)).js || exit 1;)
	sed -i -E 's/adguardhome\.(operation|bcrypt)\b/adguardhome.\1_$(subst .,_,$(PKG_VERSION))/g' \
		$(PKG_BUILD_DIR)/htdocs/luci-static/resources/view/adguardhome/*.js
	sed -i -E 's@"adguardhome/(overview|log|yaml|core)"@"adguardhome/\1_$(subst .,_,$(PKG_VERSION))"@' \
		$(PKG_BUILD_DIR)/root/usr/share/luci/menu.d/luci-app-adguardhome.json
	mkdir -p $(PKG_BUILD_DIR)/root/etc/AdGuardHome $(PKG_BUILD_DIR)/root/usr/libexec/agh-manager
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
	# rc.common uses the basename as the procd service name. Keep the worker
	# outside init.d so only the coordinator can be enabled or run at boot.
	cd $(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome && mv core-service.sh aghmanager && chmod 0755 aghmanager
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/uci-defaults/40_luci-AdGuardHome
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/hotplug.d/acme/95-AdGuardHome
	chmod 0755 $(PKG_BUILD_DIR)/root/lib/apk/commit_hooks.d/90-luci-app-adguardhome
	chmod 0700 $(PKG_BUILD_DIR)/root/etc/AdGuardHome
	chmod 0600 $(PKG_BUILD_DIR)/root/etc/AdGuardHome/AdGuardHome.yaml
	chmod 0600 $(PKG_BUILD_DIR)/root/etc/config/aghmanager
	chmod 0644 $(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/default.yaml
	cmp -s $(PKG_BUILD_DIR)/root/etc/AdGuardHome/AdGuardHome.yaml \
		$(PKG_BUILD_DIR)/root/usr/share/luci-app-adguardhome/default.yaml
endef

define Package/$(PKG_NAME)/conffiles
/etc/config/aghmanager
/etc/AdGuardHome/AdGuardHome.yaml
/root/.luci-app-adguardhome/
endef

# Serialize plugin installation with service and core maintenance.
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
$(AdGuardHome/RunBounded)

# A compatible manager replacement need not interrupt a healthy independent
# writer. Capture the authenticated live generation before marking extraction
# incomplete. Do not manufacture a stopped checkpoint for this path.
live="$$yaml_job_runtime/live-upgrade"
worker=/usr/share/luci-app-adguardhome/aghmanager
runtime=/var/run/luci-app-adguardhome
keep_writer=0
rm -f "$$live" "$$yaml_job_runtime/live-ram" || exit 1
if [ "$${PKG_UPGRADE:-0}" = 1 ] && [ -f /usr/share/luci-app-adguardhome/version ] &&
   [ -f "$$worker" ] && [ ! -L "$$worker" ] &&
   grep -Fxq -e 4.0.1 -e 4.0.2 -e 4.0.3 -e 4.0.4 -e 4.0.5 -e 4.0.6 -e 4.0.7 -e 4.0.8 /usr/share/luci-app-adguardhome/version &&
   [ "$$(uci -q get aghmanager.config.enabled)" = 1 ] &&
   [ ! -e /etc/luci-app-adguardhome-core/transaction ] &&
   root_private_directory "$$runtime" && bounded_private_file "$$runtime/querylog-runtime" &&
   [ -x /etc/init.d/AdGuardHome ] && [ ! -L /etc/init.d/AdGuardHome ] &&
   [ "$$(apk info --who-owns --quiet /etc/init.d/AdGuardHome 2>/dev/null)" = luci-app-adguardhome-manager ] &&
   { [ ! -e /tmp/luci-app-adguardhome-memory/state ] ||
     run_bounded 10 1 /etc/init.d/AdGuardHome check_work_dir "" handoff; } &&
   run_bounded 40 3 /etc/init.d/AdGuardHome install_check >/dev/null 2>&1 &&
   IFS='|' read -r process rest <"$$runtime/querylog-runtime" &&
   (umask 077; set -C; { printf '%s\n' "$$process" && LC_ALL=C ls -lni "$$worker" &&
     sha256sum "$$worker"; } >"$$live"); then
	keep_writer=1
else
	rm -f "$$live" || exit 1
fi
# An installed pre-commit hook cannot identify LuCI's /tmp/upload.apk.
# This pre-upgrade script can. Complete the existing transaction receipt
# only when both procd services are explicitly absent, never on a lookup
# failure or while the independent writer is waiting for respawn.
before="$$runtime/apk-core-before"
if [ "$${PKG_UPGRADE:-0}:$$keep_writer" = 1:0 ] &&
   [ ! -e "$$install_marker" ] && [ ! -e /etc/uci-defaults/40_luci-AdGuardHome ] &&
   root_private_directory "$$runtime" && bounded_private_file "$$before" &&
   ! grep -Eq '^(restore:|stopped:|incomplete)' "$$before" &&
   [ "$$(uci -q get aghmanager.config.enabled)" = 1 ] &&
   [ "$$(ubus -t 2 -S call service list '{"name":"AdGuardHome"}')" = '{}' ] &&
   [ "$$(ubus -t 2 -S call service list '{"name":"aghmanager"}')" = '{}' ]; then
	sed -i "1istopped:$$PPID" "$$before" || exit 1
fi
if [ -e "$$install_marker" ] || [ -L "$$install_marker" ]; then
	root_private_empty_file "$$install_marker" || exit 1
else
	(umask 077; set -C; : >"$$install_marker") || exit 1
fi
trap - 0
checkpoint="$$yaml_job_runtime/ram-checkpoint"
rm -f "$$checkpoint" "$$yaml_job_runtime/ram-resume" "$$yaml_job_runtime/passwall-retired" || exit 1

$(AdGuardHome/UciPendingGuard)

# Never stop arbitrary processes by name. The separate firmware package
# owns its own configuration, service and executable.
program_files="/etc/init.d/AdGuardHome /etc/uci-defaults/40_luci-AdGuardHome /etc/hotplug.d/acme/95-AdGuardHome"
for file in $$program_files; do
	for target in "$$file" "$$file.apk-new"; do
		[ -e "$$target" ] || [ -L "$$target" ] || continue
		owner="$$(apk info --who-owns --quiet "$$target" 2>/dev/null)"
		[ "$$owner" = luci-app-adguardhome-manager ] || {
			echo "Unmanaged file $$target conflicts with luci-app-adguardhome-manager." >&2
			exit 1
		}
	done
done

if [ -e /etc/init.d/AdGuardHome ] || [ -L /etc/init.d/AdGuardHome ]; then
	[ -f /etc/init.d/AdGuardHome ] && [ ! -L /etc/init.d/AdGuardHome ] &&
		[ -x /etc/init.d/AdGuardHome ] &&
		[ -x /usr/share/luci-app-adguardhome/aghmanager ] || {
		echo "Remove earlier AdGuard Home packages before installing the managed service." >&2
		exit 1
	}
	# The installed coordinator owns DNS withdrawal, writer shutdown and the
	# stopped RAM checkpoint. Never sweep remaining processes after failure.
	[ "$${keep_writer:-0}" = 1 ] || run_bounded 180 5 env AGH_PLUGIN_UPGRADE=1 /etc/init.d/AdGuardHome stop || {
		echo "Unable to stop AdGuard Home. Check DNS and RAM recovery before retrying installation." >&2
		exit 1
	}
fi

ram_state=/tmp/luci-app-adguardhome-memory/state
[ ! -e "$$ram_state.retired" ] && [ ! -L "$$ram_state.retired" ] || exit 1
if [ -e "$$ram_state" ] || [ -L "$$ram_state" ]; then
	if [ "$$keep_writer" = 1 ]; then
		checkpoint="$$yaml_job_runtime/live-ram"
		root_private_file "$$ram_state" && (umask 077; set -C; cat "$$ram_state" >"$$checkpoint") || exit 1
	fi
	root_private_file "$$checkpoint" && root_private_file "$$ram_state" &&
		cmp -s "$$checkpoint" "$$ram_state" || {
		echo "AdGuard Home RAM write-back is incomplete; memory data was kept." >&2
		exit 1
	}
fi
# APK protects modified files below /etc. Replace only the plugin's own
# executable code. UCI and the active YAML are normal package conffiles.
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
rm -f "$$yaml_job_runtime/ram-resume" "$$yaml_job_runtime/live-upgrade" "$$yaml_job_runtime/live-ram" || exit 1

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
$(AdGuardHome/InstallBundledCore)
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

# An earlier manual stop can still have a queued withdrawal. Complete it
# before APK removes flock -w and the worker itself, outside the DNS lock.
if [ -s "$$runtime_dir/passwall-pending" ] || [ -s "$$runtime_dir/passwall2-pending" ]; then
	run_bounded 45 3 /bin/sh /usr/share/luci-app-adguardhome/passwall.sh '' '' remove 191>&- ||
		echo "Check PassWall direct DNS after removal. Automatic refresh is incomplete." >&2
fi

/bin/sh /usr/share/luci-app-adguardhome/core-cron.sh remove ||
	echo "Unable to remove the AdGuard Home core schedule. Check the root crontab." >&2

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
rm -f "$$IPKG_INSTROOT/lib/upgrade/keep.d/luci-app-adguardhome-manager"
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

define Package/luci-i18n-adguardhome-manager-zh-cn/preinst
#!/bin/sh
[ -z "$$IPKG_INSTROOT" ] || exit 0

$(AdGuardHome/UciPendingGuard)
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# package-pack.mk renders CONFLICTS only for opkg. APK expresses this as
# a negative dependency, and reads the final dependency list at pack time.
ifneq ($(CONFIG_USE_APK),)
  Package/$(PKG_NAME)/DEPENDS += $(comma) !luci-app-adguardhome
endif

# call BuildPackage - OpenWrt buildroot signature

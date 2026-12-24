#!/bin/sh
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
package_dir="$script_dir/.."
makefile="$package_dir/Makefile"
defaults="$package_dir/root/etc/uci-defaults/40_luci-AdGuardHome"

require_text() {
	grep -Fq "$2" "$1" || {
		printf 'missing installer contract in %s: %s\n' "$1" "$2" >&2
		exit 1
	}
}

reject_text() {
	if grep -Fq "$2" "$1"; then
		printf 'removed installer history remains in %s: %s\n' "$1" "$2" >&2
		exit 1
	fi
}

grep -Eq '^PKG_VERSION:=([4-9]|[1-9][0-9]+)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' "$makefile"
grep -qx 'PKG_RELEASE:=' "$makefile"
grep -Fxq 'PKG_PO_VERSION:=$(PKG_VERSION)' "$makefile"
reject_text "$makefile" '/usr/lib/opkg/'
require_text "$makefile" 'PKG_NAME:=luci-app-adguardhome-manager'
require_text "$makefile" 'LUCI_BASENAME:=adguardhome-manager'
require_text "$makefile" 'USERID:=adguardhome=853:adguardhome=853'
require_text "$makefile" 'CONFLICTS:=luci-app-adguardhome'
require_text "$makefile" '$(comma) !luci-app-adguardhome'
reject_text "$makefile" 'CONFLICTS:=adguardhome'
reject_text "$makefile" '!adguardhome'
for dependency in curl ca-bundle gpgv2; do require_text "$makefile" "+$dependency"; done
reject_text "$makefile" '+adguardhome'
reject_text "$makefile" 'LUCI_EXTRA_DEPENDS:=adguardhome'
reject_text "$makefile" 'replaces:luci-app-AdGuardHome'
require_text "$makefile" 'run_bounded 180 5 env AGH_PLUGIN_UPGRADE=1 /etc/init.d/AdGuardHome stop'
reject_text "$makefile" 'stop_adguardhome_processes'
require_text "$makefile" 'managed-adguardhome.config'

conffiles="$(sed -n '/^define Package\/$(PKG_NAME)\/conffiles$/,/^endef$/p' "$makefile")"
printf '%s\n' "$conffiles" | grep -Fqx '/etc/AdGuardHome/AdGuardHome.yaml'
printf '%s\n' "$conffiles" | grep -Fqx '/root/.luci-app-adguardhome/'
if printf '%s\n' "$conffiles" | grep -Fq '/etc/AdGuardHome.yaml'; then
	printf 'the removed root-level YAML is still a package conffile\n' >&2
	exit 1
fi

if ls -1 "$package_dir/root/etc/config" | grep -Fxq AdGuardHome; then
	printf 'the package still ships a mixed-case UCI file\n' >&2
	exit 1
fi
printf '%s\n' "$conffiles" | grep -Fqx '/etc/config/aghmanager'
if printf '%s\n' "$conffiles" | grep -Eq '/etc/config/adguardhome|/etc/luci-app-adguardhome-core'; then
	printf 'the package must not register firmware settings or trust receipts as conffiles\n' >&2
	exit 1
fi
for external in etc/config/adguardhome etc/init.d/adguardhome usr/bin/AdGuardHome usr/libexec/agh-manager/AdGuardHome; do
	[ ! -e "$package_dir/root/$external" ] && [ ! -L "$package_dir/root/$external" ] || exit 1
done
config="$package_dir/root/etc/config/aghmanager"
require_text "$config" "config adguardhome 'config'"
require_text "$config" "config luci 'luci'"
for value in "enabled '0'" "work_dir '/etc/AdGuardHome'" "config_file '/etc/AdGuardHome/AdGuardHome.yaml'" \
	"redirect 'dnsmasq-upstream'" "run_from_memory '0'" "passwall_sync '1'" "memory_writeback_interval '60'"; do
	require_text "$config" "option $value"
done
require_text "$defaults" 'UCI_CONFIG="aghmanager"'
require_text "$defaults" 'OFFICIAL_SECTION="config"'
require_text "$defaults" 'LUCI_SECTION="luci"'
require_text "$defaults" 'managed_config_is_valid'
require_text "$defaults" 'run_bounded 5 1 /etc/init.d/AdGuardHome check_work_dir "$1"'
require_text "$defaults" 'refresh_managed_config_snapshot'
reject_text "$defaults" 'select_clean_install_source'
reject_text "$defaults" 'normalize_config'
reject_text "$defaults" '/usr/share/luci-app-adguardhome/aghmanager'
! grep -Eq 'uci[[:space:]]+-q[[:space:]]+(set|delete|commit)[[:space:]]+(aghmanager|"?\$UCI_CONFIG)' "$defaults" || exit 1

for removed in \
	'/etc/config/AdGuardHome' \
	'/etc/AdGuardHome.yaml' \
	'ADGUARDHOME_UPGRADE_SOURCES' \
	'UpgradePolicy' \
	'upgrade-policy' \
	'upgrade_state' \
	'UPGRADE_STATE' \
	'BASELINE_UPGRADE_STATE' \
	'ADGUARDHOME_BASELINE_RESUME' \
	'source_version' \
	'baseline_config_is_valid' \
	'official-adguardhome.uci' \
	'exchange' \
	'dnsmasq_snapshot' \
	'dnsmasq_active_fingerprint' \
	'old_enabled' \
	'old_redirect' \
	'old_port' \
	'/var/run/AdGredir' \
	'upgrade-active.yaml' \
	'upgrade-workdir.meta' \
	'upgrade-legacy.config'; do
	reject_text "$makefile" "$removed"
	reject_text "$defaults" "$removed"
done

prerm="$(sed -n '/^define Package\/$(PKG_NAME)\/prerm$/,/^endef$/p' "$makefile")"
postrm="$(sed -n '/^define Package\/$(PKG_NAME)\/postrm$/,/^endef$/p' "$makefile")"
if printf '%s\n' "$prerm" | grep -Fq 'managed-adguardhome.config'; then
	printf 'uninstall still requires the optional managed recovery snapshot\n' >&2
	exit 1
fi
printf '%s\n' "$postrm" | grep -Fq 'if [ -e "$$managed_snapshot" ] || [ -L "$$managed_snapshot" ]; then'

# Build-only resource rules and comments do not run on the router.
printf 'Lifecycle source lines: Makefile=%s defaults=%s\n' \
	"$(wc -l <"$makefile")" "$(wc -l <"$defaults")"

sh -n "$defaults"
temporary_dir="$(mktemp -d /tmp/luci-agh-install-contract.XXXXXX)"
cleanup() {
	rm -rf "$temporary_dir"
}
trap cleanup EXIT HUP INT TERM
syntax_shell=sh
command -v busybox >/dev/null 2>&1 && syntax_shell='busybox ash'
for hook in preinst postinst prerm postrm; do
	awk -v hook="$hook" '
		BEGIN { start = "define Package/$(PKG_NAME)/" hook }
		$0 == start { copying = 1; next }
		copying && /^endef$/ { exit }
		copying { gsub(/\$\$/, "$"); print }
	' "$makefile" >"$temporary_dir/$hook.sh"
	[ -s "$temporary_dir/$hook.sh" ] || exit 1
	$syntax_shell -n "$temporary_dir/$hook.sh"
done

printf 'ok - compact install, overwrite and uninstall contract\n'

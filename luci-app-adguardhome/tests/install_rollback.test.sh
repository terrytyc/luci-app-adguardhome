#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
package_dir="$script_dir/.."
defaults="$package_dir/root/etc/uci-defaults/40_luci-AdGuardHome"
. "$script_dir/lib/function-body.sh"
temporary="$(mktemp -d /tmp/luci-agh-install-rollback.XXXXXX)"
trap 'rm -rf "$temporary"' EXIT HUP INT TERM
events="$temporary/events"
run_bounded() { shift 2; "$@"; }
root_private_file() { [ -f "$1" ] && [ ! -L "$1" ]; }

# Neither install preflight nor uninstall may depend on a historic snapshot.
! grep -Eq 'OriginalSnapshot|validate_original_snapshot|official-adguardhome.config' "$package_dir/Makefile" || exit 1
! grep -Fq '# @include original-snapshot' "$defaults" || exit 1

# Run the actual removal body against isolated service scripts. There is no
# original snapshot; current UCI/YAML/data must survive enabled and disabled cases.
fixture_root="$temporary/router"
mkdir -p "$fixture_root/etc/init.d" "$fixture_root/etc/config" \
	"$fixture_root/etc/AdGuardHome/data" "$fixture_root/var/run"
stop_count="$temporary/stop-count"
export events stop_count
printf '%s\n' '#!/bin/sh' \
	'printf "coordinator:%s\n" "$*" >>"$events"' \
	'if [ "$1" = stop ]; then' \
	'  count=0; [ ! -f "$stop_count" ] || read -r count <"$stop_count"' \
	'  count=$((count + 1)); printf "%s\n" "$count" >"$stop_count"' \
	'  [ "${fixture_stop_fail:-0}" != 1 ] || exit 1' \
	'  [ "$count" != 1 ] || printf "ram:writeback\n" >>"$events"' \
	'fi' \
	>"$fixture_root/etc/init.d/AdGuardHome"
printf '#!/bin/sh\nprintf "core:%%s\\n" "$1" >>"$events"\n' \
	>"$fixture_root/etc/init.d/adguardhome"
chmod 0700 "$fixture_root/etc/init.d/AdGuardHome" "$fixture_root/etc/init.d/adguardhome"
printf 'test "$1" = remove\n' > "$temporary/core-cron.sh"
awk '
	$0 == "define Package/$(PKG_NAME)/prerm" { copying=1; next }
	copying && /^endef$/ { exit }
	copying && !/^\$\(AdGuardHome\// { gsub(/\$\$/, "$"); print }
' "$package_dir/Makefile" | sed "s|/usr/share/luci-app-adguardhome/core-cron.sh|$temporary/core-cron.sh|g;s|/etc/|$fixture_root/etc/|g;s|/var/run/|$fixture_root/var/run/|g" \
	>"$temporary/prerm"
root_private_directory() { [ -d "$1" ] && [ ! -L "$1" ]; }
begin_yaml_maintenance() {
	printf 'maintenance:begin\n' >>"$events"
	[ "${fixture_maintenance_fail:-0}" != 1 ]
}
rollback_yaml_maintenance() { printf 'maintenance:rollback\n' >>"$events"; }
default_prerm() {
	# OpenWrt's generated APK hook ignores both service return values here.
	"$fixture_root/etc/init.d/AdGuardHome" disable >/dev/null 2>&1 || true
	"$fixture_root/etc/init.d/AdGuardHome" stop >/dev/null 2>&1 || true
}
for enabled in 0 1; do
	printf 'enabled=%s\n' "$enabled" >"$fixture_root/etc/config/aghmanager"
	printf 'current YAML\n' >"$fixture_root/etc/AdGuardHome/AdGuardHome.yaml"
	printf 'current data\n' >"$fixture_root/etc/AdGuardHome/data/querylog.json"
	before="$(cksum "$fixture_root/etc/config/aghmanager" "$fixture_root/etc/AdGuardHome/AdGuardHome.yaml" \
		"$fixture_root/etc/AdGuardHome/data/querylog.json")"
	: >"$events"; rm -f "$stop_count"
	(default_prerm; IPKG_INSTROOT=; PKG_UPGRADE=0; set -- remove; . "$temporary/prerm")
	[ "$(cat "$events")" = "$(printf 'coordinator:disable\ncoordinator:stop\nram:writeback\nmaintenance:begin\ncoordinator:stop')" ]
	[ "$(cat "$fixture_root/var/run/luci-app-adguardhome/remove-ok")" = 1 ]
	[ "$(cksum "$fixture_root/etc/config/aghmanager" "$fixture_root/etc/AdGuardHome/AdGuardHome.yaml" \
		"$fixture_root/etc/AdGuardHome/data/querylog.json")" = "$before" ]
done
rm "$fixture_root/var/run/luci-app-adguardhome/remove-ok"
: >"$events"; rm -f "$stop_count"
if (export fixture_stop_fail=1; default_prerm; IPKG_INSTROOT=; PKG_UPGRADE=0;
	set -- remove; . "$temporary/prerm"); then
	exit 1
fi
[ "$(cat "$events")" = "$(printf 'coordinator:disable\ncoordinator:stop\nmaintenance:begin\ncoordinator:stop\nmaintenance:rollback')" ]
[ ! -e "$fixture_root/var/run/luci-app-adguardhome/remove-ok" ]

# An earlier successful stop may leave its marker when post-deinstall fails.
# Even a failure before this stop starts must revoke that old authorization.
printf '1\n' >"$fixture_root/var/run/luci-app-adguardhome/remove-ok"
chmod 0600 "$fixture_root/var/run/luci-app-adguardhome/remove-ok"
if (export fixture_maintenance_fail=1; IPKG_INSTROOT=; PKG_UPGRADE=0;
	set -- remove; . "$temporary/prerm"); then
	exit 1
fi
[ ! -e "$fixture_root/var/run/luci-app-adguardhome/remove-ok" ]

# A failed package script cannot stop APK removal. It must not re-enable or
# restart the coordinator, including when pending UCI prevented cleanup.
for pending_config in aghmanager dhcp firewall; do
	: >"$events"; rm -f "$stop_count"
	if (export fixture_stop_fail=1 TEST_PENDING_CONFIG="$pending_config";
		default_prerm; IPKG_INSTROOT=; PKG_UPGRADE=0; set -- remove;
		. "$temporary/prerm"); then
		exit 1
	fi
	[ "$(cat "$events")" = "$(printf 'coordinator:disable\ncoordinator:stop\nmaintenance:begin\ncoordinator:stop\nmaintenance:rollback')" ]
done
printf 'ok - managed uninstall preserves current UCI/YAML/data\n'

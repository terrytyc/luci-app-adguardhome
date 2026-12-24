#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
package_dir="$script_dir/.."
defaults="$package_dir/root/etc/uci-defaults/40_luci-AdGuardHome"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/work" "$temp/private" "$temp/etc/config" "$temp/etc/init.d" "$temp/tmp" "$temp/run"
firmware="$temp/etc/init.d/adguardhome"
chmod 0700 "$temp/private" "$temp/run"
printf 'test "$1" = install\n' > "$temp/core-cron.sh"
cp "$package_dir/root/etc/config/aghmanager" "$temp/etc/config/aghmanager"
cp "$package_dir/root/usr/share/luci-app-adguardhome/default.yaml" "$temp/work/AdGuardHome.yaml"
cp "$temp/etc/config/aghmanager" "$temp/before"
cp "$temp/work/AdGuardHome.yaml" "$temp/yaml"
awk -v helper_dir="$package_dir/scripts" -f "$package_dir/scripts/expand-helpers.awk" "$defaults" |
	sed -e "s|/usr/share/luci-app-adguardhome/core-cron.sh|$temp/core-cron.sh|g" \
	-e "s|/etc/config/|$temp/etc/config/|g" -e "s|/etc/init.d/adguardhome|$firmware|g" \
	-e "s|/lib/upgrade/keep.d/|$temp/|g" -e "s|/root/.luci-app-adguardhome|$temp/private|g" \
	-e "s|/var/run/luci-app-adguardhome-yaml|$temp/run|g" \
	-e "s|/tmp/luci-app-adguardhome-memory|$temp/tmp|g" \
	| sed '/^run_bounded() (/,/^)/d' >"$temp/initialize"
# Load the real defaults and private-file checks. Keep all state inside the
# fixture. The core, global UCI writes and network are unavailable.
initialize() (
	local fault="$1"
	apk() {
		[ "$*" = "info --who-owns --quiet $firmware" ] || return 1
		[ "$fault" = foreign ] && echo another-package || echo adguardhome
	}
	uci() {
		case "$*" in
			'-q get aghmanager.config') echo adguardhome ;;
			'-q get aghmanager.luci') [ "$fault" != missing ] && echo luci ;;
			'-q get aghmanager.config.work_dir') echo "$temp/work" ;;
			'-q get aghmanager.config.config_file') echo "$temp/work/AdGuardHome.yaml" ;;
			'-q get aghmanager.config.enabled') [ "$fault" = enabled ] && echo 1 || echo 0 ;;
			'-q get aghmanager.config.verbose'|'-q get aghmanager.luci.run_from_memory') echo 0 ;;
			'-q get aghmanager.luci.memory_writeback_interval') echo 60 ;;
			'-q get aghmanager.luci.redirect') echo dnsmasq-upstream ;;
			'-q changes aghmanager') [ "$fault" != delta ] || echo pending ;;
			'-q get adguardhome.config') echo adguardhome ;;
			'-q changes adguardhome') [ "$fault" != pending ] || echo edit ;;
			'-q get adguardhome.config.enabled') cat "$temp/etc/config/adguardhome" ;;
			'-q set adguardhome.config.enabled=0') echo 0 >"$temp/staged" ;;
			'-q commit adguardhome') mv "$temp/staged" "$temp/etc/config/adguardhome" ;;
			*) echo "unexpected: $*" >&2; exit 9 ;;
		esac
	}
	id() {
		[ "$fault" != root ] || { echo 0; return; }
		case "$1" in -u|-g) echo 853 ;; -gn) echo adguardhome ;; esac
	}
	# Stub only calls that need the platform coordinator, keep dd copying real.
	run_bounded() {
		shift 2
		case "$1" in
			/etc/init.d/AdGuardHome) [ "$2" = check_work_dir ] && [ "$fault" != path ] ;;
			"$firmware") echo "$2" >>"$temp/calls"; [ "$fault" != "$2" ] ;;
			/bin/dd) "$@" ;;
			*) exit 1 ;;
		esac
	}
	. "$temp/initialize"
)
initialize fresh
cmp "$temp/before" "$temp/private/managed-adguardhome.config"
grep -Fxq "$temp/work/AdGuardHome.yaml" "$temp/luci-app-adguardhome-manager"
for policy in schedule hold; do
	grep -Fxq "/etc/luci-app-adguardhome-core/$policy" "$temp/luci-app-adguardhome-manager"
done
grep -Fxq '/etc/luci-app-adguardhome-core/no-auto' "$temp/luci-app-adguardhome-manager"
if grep -Eq '/(libexec/agh-manager|luci-app-adguardhome-core)/(active|previous|pending|AdGuardHome)' "$temp/luci-app-adguardhome-manager"; then exit 1; fi
for fault in missing root path delta; do
	if initialize "$fault" 2>/dev/null; then exit 1; fi
done
touch "$temp/run/install-incomplete"
if ( . "$temp/initialize" ) 2>/dev/null; then exit 1; fi
rm "$temp/run/install-incomplete"

# A separate distribution package can remain installed. Only stop an
# authenticated service, and preserve the separate UCI setting on failure.
touch "$firmware"
chmod 0755 "$firmware"
echo 1 >"$temp/etc/config/adguardhome"
for fault in foreign pending stop disable; do
	: >"$temp/calls"
	if initialize "$fault" 2>/dev/null; then exit 1; fi
	case "$fault" in
		foreign|pending) [ ! -s "$temp/calls" ] ;;
		stop) [ "$(cat "$temp/calls")" = stop ] ;;
		disable) [ "$(cat "$temp/calls")" = "$(printf 'stop\ndisable')" ] ;;
	esac
	[ "$(cat "$temp/etc/config/adguardhome")" = 1 ] && [ ! -e "$temp/staged" ]
done
: >"$temp/calls"
initialize coexist
[ "$(cat "$temp/calls")" = "$(printf 'stop\ndisable')" ]
[ "$(cat "$temp/etc/config/adguardhome")" = 0 ] && [ -x "$firmware" ]
rm "$firmware"

echo state >"$temp/tmp/state"
if initialize orphan 2>/dev/null; then exit 1; fi
cp "$temp/tmp/state" "$temp/run/ram-checkpoint"
chmod 0600 "$temp/run/ram-checkpoint"
initialize enabled
cmp "$temp/tmp/state" "$temp/run/ram-resume"
cmp "$temp/before" "$temp/etc/config/aghmanager"
cmp "$temp/yaml" "$temp/work/AdGuardHome.yaml"
printf 'ok - fresh install without a core, immutable UCI/YAML and checked RAM handoff\n'

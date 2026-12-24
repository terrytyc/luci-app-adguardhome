#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

set -eu

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

[ "$#" -eq 4 ] ||
	die "usage: $0 APK_BIN EXPECTED_VERSION MAIN_APK I18N_APK"

apk_bin=$1
expected_version=$2
main_apk=$3
i18n_apk=$4

[ -x "$apk_bin" ] || die "APK tool is not executable: $apk_bin"
case "$expected_version" in
	''|*[!0-9A-Za-z.+_~-]*) die "unsafe expected APK version: $expected_version" ;;
esac
for command_name in awk basename cat grep mkdir mktemp rm tr wc; do
	command -v "$command_name" >/dev/null 2>&1 ||
		die "required command is unavailable: $command_name"
done

temporary=$(mktemp -d "${TMPDIR:-/tmp}/verify-adguardhome-apk.XXXXXX") ||
	die 'unable to create APK verification directory'
cleanup() {
	rc=$?
	trap - EXIT HUP INT TERM
	case "$temporary" in
		*/verify-adguardhome-apk.*) rm -rf -- "$temporary" ;;
	esac
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

metadata_value() {
	awk -v key="$2" '
		$0 == "info:" { inside = 1; next }
		inside && /^[^ ]/ { exit }
		inside && index($0, "  " key ": ") == 1 {
			print substr($0, length(key) + 5)
			found++
		}
		END { if (found != 1) exit 1 }
	' "$1"
}

metadata_has_list_item() {
	awk -v key="$2" -v wanted="$3" '
		index($0, "  " key ":") == 1 { inside = 1; next }
		inside && /^    - / {
			# apk adbdump quotes negative dependencies in YAML.
			item = substr($0, 7)
			if (item ~ /^\047.*\047$/) item = substr(item, 2, length(item) - 2)
			if (item == wanted) found = 1
			next
		}
		inside { exit }
		END { if (!found) exit 1 }
	' "$1"
}

extract_script() {
	awk -v header="  $2: |" '
		$0 == header { found = 1; copying = 1; next }
		copying && /^  [-a-z]+: \|$/ { exit }
		copying && /^# data block/ { exit }
		copying { sub(/^    /, ""); print }
		END { if (!found) exit 1 }
	' "$1"
}

script_line() {
	awk -v wanted="$2" '{ line = $0; sub(/^[[:space:]]*/, "", line) }
		line == wanted { print NR; exit }' "$1"
}

verify_identity() {
	package_path=$1
	expected_name=$2
	metadata=$3
	extract_dir=$4
	[ -f "$package_path" ] && [ ! -L "$package_path" ] ||
		die "APK is missing or unsafe: $package_path"
	[ "$(basename "$package_path")" = "$expected_name-$expected_version.apk" ] ||
		die "APK filename does not match expected package: $package_path"
	"$apk_bin" verify --allow-untrusted "$package_path" >/dev/null ||
		die "invalid APK: $package_path"
	"$apk_bin" adbdump --format yaml "$package_path" >"$metadata" ||
		die "unable to read APK metadata: $package_path"
	[ "$(metadata_value "$metadata" name)" = "$expected_name" ] ||
		die "APK name mismatch: $package_path"
	[ "$(metadata_value "$metadata" version)" = "$expected_version" ] ||
		die "APK version mismatch: $package_path"
	[ "$(metadata_value "$metadata" arch)" = noarch ] ||
		die "APK is not noarch: $package_path"
	mkdir "$extract_dir" || die "unable to create extraction directory: $extract_dir"
	"$apk_bin" extract --allow-untrusted --destination "$extract_dir" \
		"$package_path" >/dev/null || die "unable to extract APK: $package_path"
}

main_metadata=$temporary/main.yaml
i18n_metadata=$temporary/i18n.yaml
main_root=$temporary/main
i18n_root=$temporary/i18n
verify_identity "$main_apk" luci-app-adguardhome-manager "$main_metadata" "$main_root"
verify_identity "$i18n_apk" luci-i18n-adguardhome-manager-zh-cn \
	"$i18n_metadata" "$i18n_root"

# Report both storage costs in CI. Size drift deserves review, but must
# not prevent shipping a repair or accepting a different SDK compressor.
packed=$(wc -c <"$main_apk")
installed=$(metadata_value "$main_metadata" installed-size || true)
case "$installed" in
	''|*[!0-9]*) ;;
	*)
		printf 'APK_BYTES packed=%s installed=%s\n' "$packed" "$installed"
		if [ "$packed" -gt 196608 ] || [ "$installed" -gt 655360 ]; then
			echo 'WARNING: review main APK growth above 192 KiB packed or 640 KiB installed' >&2
		fi ;;
esac

for dependency in dnsmasq firewall4 rsync curl ca-bundle gpgv2; do
	metadata_has_list_item "$main_metadata" depends "$dependency" ||
		die "main APK lost its $dependency dependency"
done
metadata_has_list_item "$main_metadata" depends '!luci-app-adguardhome' ||
	die 'main APK lost its luci-app-adguardhome conflict'
if grep -Eq "^    - '?!?adguardhome(-any)?([<>=~]|'?$)" "$main_metadata"; then
	die 'main APK must not depend on or conflict with the adguardhome package'
fi
if grep -q '^  replaces:' "$main_metadata"; then
	die 'main APK must not replace other packages'
fi
metadata_has_list_item "$i18n_metadata" depends luci-app-adguardhome-manager ||
	die 'zh-cn APK lost its luci-app-adguardhome-manager dependency'

conffiles=$main_root/lib/apk/packages/luci-app-adguardhome-manager.conffiles
[ -f "$conffiles" ] && [ ! -L "$conffiles" ] ||
	die 'main APK conffile manifest is missing or unsafe'
grep -Fqx '/etc/config/aghmanager' "$conffiles" ||
	die 'main APK does not preserve its UCI configuration'
grep -Fqx '/etc/AdGuardHome/AdGuardHome.yaml' "$conffiles" ||
	die 'main APK does not preserve its active YAML'
grep -Fqx '/root/.luci-app-adguardhome/' "$conffiles" ||
	die 'main APK does not preserve its private snapshot directory'
version_file=$main_root/usr/share/luci-app-adguardhome/version
[ -f "$version_file" ] && [ ! -L "$version_file" ] &&
	[ "$(cat "$version_file")" = "$expected_version" ] ||
	die 'main APK embedded version does not match package metadata'

# The firmware may seed a managed core. Neither the managed binary nor the
# independently packaged official service files belong to the manager APK.
for path in usr/libexec/agh-manager/AdGuardHome usr/bin/AdGuardHome etc/init.d/adguardhome \
	etc/config/adguardhome etc/capabilities/adguardhome.json etc/sysctl.d/50-adguardhome.conf \
	etc/uci-defaults/adguardhome lib/upgrade/keep.d/adguardhome; do
	[ ! -e "$main_root/$path" ] && [ ! -L "$main_root/$path" ] ||
		die "main APK must not ship /$path"
done
for path in etc/config/aghmanager etc/capabilities/aghmanager.json; do
	[ -f "$main_root/$path" ] && [ -s "$main_root/$path" ] && [ ! -L "$main_root/$path" ] ||
		die "main APK lost its managed configuration: /$path"
done
runtime=$main_root/usr/share/luci-app-adguardhome
for file in aghmanager core-release.sh core-release.uc adguardhome-release.asc core-manager.sh core-cron.sh core-trust.uc core-snapshot.uc; do
	[ -f "$runtime/$file" ] && [ -s "$runtime/$file" ] && [ ! -L "$runtime/$file" ] ||
		die "main APK lost its managed runtime file: $file"
done
[ -x "$runtime/aghmanager" ] || die 'managed service is not executable'
view=adguardhome/core_$(printf '%s' "$expected_version" | tr . _)
[ -s "$main_root/www/luci-static/resources/view/$view.js" ] &&
	grep -Fq "\"$view\"" "$main_root/usr/share/luci/menu.d/luci-app-adguardhome.json" ||
	die 'main APK lost the versioned core management page'

# Check the actual package. The SDK csstidy can drop the @container guard
# while leaving its mobile rules in the desktop stylesheet.
css="$main_root/www/luci-static/resources/adguardhome/style.css"
grep -Fq '@container agh-overview (max-width: 40rem) {' "$css" ||
	die 'main APK lost the responsive layout guard'

awk 'BEGIN { RS = "}" }
	{ gsub(/[[:space:]]/, "") }
	/^\.adguardhome-view\.adguardhome-yaml-viewport\{/ {
		if (index($0, "left:var(--adguardhome-yaml-gutter)") &&
		    index($0, "width:calc(100%-var(--adguardhome-yaml-gutter))")) viewport = 1
	}
	/^\.adguardhome-view\.adguardhome-editor\{/ {
		if (index($0, "width:100%") && !index($0, "--adguardhome-yaml-gutter")) editor = 1
	}
	END { exit !(viewport && editor) }
' "$css" ||
	die 'main APK YAML caret and highlight gutter are misaligned'

for hook in pre-install post-install pre-deinstall post-deinstall pre-upgrade post-upgrade; do
	extract_script "$main_metadata" "$hook" >"$temporary/main-$hook" ||
		die "main APK is missing its $hook hook"
	[ -s "$temporary/main-$hook" ] || die "main APK has an empty $hook hook"
done
for hook in pre-install pre-upgrade; do
	extract_script "$i18n_metadata" "$hook" >"$temporary/i18n-$hook" ||
		die "zh-cn APK is missing its $hook hook"
	for guard_script in "$temporary/main-$hook" "$temporary/i18n-$hook"; do
		grep -Fq 'pending_uci_changes="$(uci -q changes 2>/dev/null)"' \
			"$guard_script" || die "$hook UCI guard no longer checks all default deltas"
	done
	grep -Fq 'run_bounded 180 5 env AGH_PLUGIN_UPGRADE=1 /etc/init.d/AdGuardHome stop' \
		"$temporary/main-$hook" || die "main APK $hook lost safe coordinator stop"
done
for hook in post-install post-upgrade; do
	grep -Fq default_postinst "$temporary/main-$hook" ||
		die "main APK $hook lost the platform installation hook"
	grep -Fq 'AdGuard Home initialization failed; installed files were kept for repair.' \
		"$temporary/main-$hook" || die "main APK $hook lost initialization validation"
	grep -Fq '/etc/init.d/rpcd reload' "$temporary/main-$hook" ||
		die "main APK $hook lost RPC reload"
done
grep -Fq default_prerm "$temporary/main-pre-deinstall" ||
	die 'main APK pre-deinstall lost the platform removal hook'
grep -Fq 'run_bounded 180 5 env LUCI_ADGUARDHOME_PRERM_PHASE=bounded' \
	"$temporary/main-pre-deinstall" ||
	die 'main APK pre-deinstall lost safe coordinator stop'
if grep -Eq '/etc/init.d/AdGuardHome (enable|start)|recover_failed_removal' \
	"$temporary/main-pre-deinstall"; then
	die 'main APK pre-deinstall may restart a service whose files APK will remove'
fi
default_line=$(script_line "$temporary/main-pre-deinstall" default_prerm)
cleanup_trap_line=$(script_line "$temporary/main-pre-deinstall" \
	"trap 'rollback_yaml_maintenance' 0")
stop_line=$(script_line "$temporary/main-pre-deinstall" \
	'run_bounded 180 5 env LUCI_ADGUARDHOME_PRERM_PHASE=bounded /etc/init.d/AdGuardHome stop >/dev/null 2>&1 || exit 1')
clear_trap_line=$(script_line "$temporary/main-pre-deinstall" 'trap - 0 HUP INT TERM')
for line in "$default_line" "$cleanup_trap_line" "$stop_line" "$clear_trap_line"; do
	case "$line" in
		''|*[!0-9]*) die 'main APK pre-deinstall cleanup ordering is incomplete' ;;
	esac
done
if ! { [ "$default_line" -lt "$cleanup_trap_line" ] &&
	[ "$cleanup_trap_line" -lt "$stop_line" ] &&
	[ "$stop_line" -lt "$clear_trap_line" ]; }; then
	die 'main APK pre-deinstall does not clean up around its verified stop'
fi
grep -Fq 'verified AdGuard Home removal state' "$temporary/main-post-deinstall" ||
	die 'main APK post-deinstall lost verified cleanup state'

printf 'APK_OK version=%s\n' "$expected_version"

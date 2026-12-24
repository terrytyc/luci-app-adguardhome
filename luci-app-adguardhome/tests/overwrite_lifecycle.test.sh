#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
package_dir="$script_dir/.."
makefile="$package_dir/Makefile"
defaults="$package_dir/root/etc/uci-defaults/40_luci-AdGuardHome"
init_file="$package_dir/root/etc/init.d/AdGuardHome"
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"

hook_body() {
	awk -v hook="$2" '
		BEGIN { start = "define Package/$(PKG_NAME)/" hook }
		$0 == start { copying = 1; next }
		copying && /^endef$/ { exit }
		copying { print }
	' "$1"
}

preinst="$(hook_body "$makefile" preinst)"
postinst="$(hook_body "$makefile" postinst)"
prerm="$(hook_body "$makefile" prerm)"
postrm="$(hook_body "$makefile" postrm)"
for body in "$preinst" "$postinst" "$prerm" "$postrm"; do
	[ -n "$body" ] || {
		printf 'missing package lifecycle hook\n' >&2
		exit 1
	}
done

test_tmp="$(mktemp -d /tmp/luci-agh-overwrite.XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM
coordinator="$test_tmp/AdGuardHome"
worker="$test_tmp/aghmanager"
stop_marker="$test_tmp/stopped"
export stop_marker
printf '#!/bin/sh\nprintf "%%s:%%s\\n" "$AGH_PLUGIN_UPGRADE" "$1" >"$stop_marker"\nexit "$stop_status"\n' >"$coordinator"
touch "$worker"
chmod 0700 "$coordinator" "$worker"
runtime_overwrite="$(printf '%s\n' "$preinst" |
	sed -n '/^if \[ -e \/etc\/init.d\/AdGuardHome \]/,/^fi$/p' |
	sed 's|/etc/init.d/AdGuardHome|"$coordinator"|g;s|/usr/share/luci-app-adguardhome/aghmanager|"$worker"|g')"
run_bounded() {
	[ "$1:$2" = 180:5 ] || return 1
	shift 2
	"$@"
}
export stop_status=0
(eval "$runtime_overwrite")
[ "$(cat "$stop_marker")" = 1:stop ]
stop_status=1
if (eval "$runtime_overwrite") 2>"$test_tmp/error"; then exit 1; fi
grep -q 'DNS and RAM recovery' "$test_tmp/error"
rm "$worker" "$stop_marker"
if (eval "$runtime_overwrite") 2>"$test_tmp/error"; then exit 1; fi
[ ! -e "$stop_marker" ]
grep -q 'Remove earlier' "$test_tmp/error"

eval "$(function_body "$init_file" install_check)"
eval "$(function_body "$init_file" apk_preserve_manual_stop)"
eval "$(function_body "$init_file" installation_complete)"
YAML_JOB_RUNTIME_DIR="$test_tmp"
disabled_integration_clean() { [ "$scenario" != disabled_dns ]; }
eval "$(function_body "$init_file" log_error)"
logger() { printf '%s\n' "$*" >>"$test_tmp/check-log"; }
open_integration_read_lock() { [ "$lock_ready" = 1 ]; }
read_settings() { [ "$settings_ready" = 1 ]; }
official_running() { [ "$core_running" = 1 ]; }
monitors_running() { [ "$scenario" != no_monitor ]; }
load_runtime_dns_port() { dns_port=53335; [ "$yaml_ready" = 1 ]; }
official_socket_snapshot() { [ "$core_running" = 1 ]; }
official_memory_data_mount_visible() { [ "$memory_visible" = 1 ]; }
dns_port_listening() { [ "$dns_ready:$memory_visible" = 1:1 ]; }
integration_status_locked() { [ "$1:$2" = 53335:none ]; return "$integration_rc"; }
redirect_mode=none
for scenario in disabled disabled_running disabled_ram disabled_dns ready lock settings yaml no_core no_monitor no_memory no_listener no_integration invalid_integration; do
	MEMORY_ACTIVE=0
	service_enabled=1 core_running=1 dns_ready=1 integration_rc=0 expected=0
	lock_ready=1 settings_ready=1 yaml_ready=1 memory_visible=1 reason=''
	case "$scenario" in
		disabled) service_enabled=0 core_running=0 ;;
		disabled_running) service_enabled=0 reason='the disabled core is still running' ;;
		disabled_ram) service_enabled=0 core_running=0 MEMORY_ACTIVE=1 reason='disabled service has pending RAM data; run /etc/init.d/AdGuardHome stop to finish recovery' ;;
		disabled_dns) service_enabled=0 core_running=0 reason='disabled service has unresolved DNS integration; check DHCP and firewall, then run /etc/init.d/AdGuardHome stop' ;;
		lock) lock_ready=0 reason='unable to acquire the integration lock within 30 seconds' ;;
		settings) settings_ready=0 reason='unable to read valid service settings and runtime paths' ;;
		yaml) yaml_ready=0 reason='unable to read a valid DNS port from the active YAML' ;;
		no_core) core_running=0 reason='the supervised core has no owned sockets' ;;
		no_monitor) reason='the service monitor or query log monitor is not running' ;;
		no_memory) memory_visible=0 reason='the supervised core is not using the active RAM work directory' ;;
		no_listener) dns_ready=0 reason='the supervised core is not listening on DNS port 53335 for none' ;;
		no_integration) integration_rc=1 reason='DNS integration does not match none on port 53335' ;;
		invalid_integration) integration_rc=2 reason='DNS integration configuration is unavailable or has pending changes' ;;
	esac
	[ -z "$reason" ] || expected=1
	: >"$test_tmp/check-log"
	rc=0
	install_check 2>"$test_tmp/check-error" || rc=$?
	[ "$rc" = "$expected" ] || {
		printf 'installation verification failed: %s\n' "$scenario" >&2
		exit 1
	}
	if [ "$expected" = 1 ]; then
		[ "$(cat "$test_tmp/check-error")" = "Installation verification failed: $reason" ]
		[ "$(cat "$test_tmp/check-log")" = "-t AdGuardHome Installation verification failed: $reason" ]
	else
		[ ! -s "$test_tmp/check-error" ] && [ ! -s "$test_tmp/check-log" ]
	fi
done

# A healthy monitor can briefly own the real integration lock after startup.
# UI snapshots stay nonblocking; installation waits before reading settings.
(
	eval "$(function_body "$init_file" open_integration_read_lock)"
	eval "$(function_body "$init_file" integration_status)"
	INTEGRATION_LOCK="$test_tmp/integration.lock"
	: >"$INTEGRATION_LOCK"
	service_enabled=1 dns_ready=1 integration_rc=0
	read_settings() {
		[ -e "$test_tmp/lock-released" ] || return 1
		printf 'read\n' >>"$test_tmp/settings-read"
	}
	(
		exec 9>"$INTEGRATION_LOCK"
		/usr/bin/flock -x 9
		: >"$test_tmp/lock-acquired"
		sleep 1
		: >"$test_tmp/lock-released"
	) &
	lock_owner=$!
	while [ ! -e "$test_tmp/lock-acquired" ]; do
		kill -0 "$lock_owner" || exit 1
		sleep .01
	done
	rc=0; integration_status 53335 none || rc=$?
	[ "$rc" = 2 ] && [ ! -e "$test_tmp/lock-released" ]
	rc=0; (open_integration_read_lock -w 0) || rc=$?
	[ "$rc" = 2 ] && [ ! -e "$test_tmp/settings-read" ]
	install_check
	wait "$lock_owner"
	[ "$(cat "$test_tmp/settings-read")" = read ]
	dns_ready=0
	rc=0; install_check 2>"$test_tmp/check-error" || rc=$?
	[ "$rc" = 1 ]
)

ln -s missing "$test_tmp/install-incomplete"
if install_check 2>"$test_tmp/check-error"; then exit 1; fi
grep -q 'incomplete installation' "$test_tmp/check-error"
rm "$test_tmp/install-incomplete"
function_body "$init_file" start_service | grep -Fq 'installation_complete' &&
	function_body "$init_file" installation_complete | grep -Fq '/etc/uci-defaults/40_luci-AdGuardHome' || {
	printf 'start no longer blocks incomplete first-install initialization\n' >&2
	exit 1
}

for removed in ADGUARDHOME_UPGRADE_SOURCES UpgradePolicy upgrade-policy \
	upgrade_state UPGRADE_STATE BASELINE_UPGRADE_STATE \
	ADGUARDHOME_BASELINE_RESUME source_version official-adguardhome.uci; do
	if grep -Fq "$removed" "$makefile" "$defaults" "$init_file" \
	   "$package_dir/scripts/expand-helpers.awk"; then
		printf 'removed upgrade compatibility remains: %s\n' "$removed" >&2
		exit 1
	fi
done
[ ! -e "$package_dir/scripts/upgrade-policy.mk" ]

if printf '%s\n' "$postinst" | grep -Eq '/etc/init.d/AdGuardHome (start|stop|restart)'; then
	printf 'package postinst duplicates the generated init-script convergence\n' >&2
	exit 1
fi
rpcd_reload='[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || exit 1'
[ "$(printf '%s\n' "$postinst" | grep -Fc "$rpcd_reload")" = 1 ]
printf '%s\n' "$prerm" | grep -Fq '1:*|*:upgrade) exit 0'
printf '%s\n' "$postrm" | grep -Fq '1:*|*:upgrade) exit 0'
printf '%s\n' "$postrm" | grep -Fq 'rmdir "$$snapshot_dir" 2>/dev/null || true'

rm -rf "$test_tmp"
trap - EXIT HUP INT TERM
printf 'ok - native overwrite preserves configuration without versioned upgrade state\n'

#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
uci_root="${ADGUARDHOME_TEST_UCI_ROOT:-}"
if [ -z "$uci_root" ]; then
	printf 'skip - set ADGUARDHOME_TEST_UCI_ROOT for the target ACME recovery test\n'
	exit 0
fi
. "$script_dir/lib/function-body.sh"
eval "$(init_source "$script_dir/../root/etc/init.d/AdGuardHome")"

# Use real libuci, jsonfilter and private publication against isolated paths.
fixture="$(mktemp -d /tmp/adguardhome-acme-XXXXXX)"
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
UCI_CONFIG_DIRECTORY="$fixture/config"
UCI_DELTA_DIRECTORY="$fixture/delta"
NORMALIZER_RUNTIME_DIR="$fixture/runtime"
mkdir -m 0700 "$UCI_CONFIG_DIRECTORY" "$UCI_DELTA_DIRECTORY" "$NORMALIZER_RUNTIME_DIR"
target_tool() {
	"$uci_root/lib/ld-musl-x86_64.so.1" --library-path "$uci_root/lib:$uci_root/usr/lib" "$@"
}
uci() {
	target_tool "$uci_root/sbin/uci" -c "$UCI_CONFIG_DIRECTORY" -t "$UCI_DELTA_DIRECTORY" "$@"
}
jsonfilter() { target_tool "$uci_root/usr/bin/jsonfilter" "$@"; }
ubus() { printf '%s\n' "$registry"; }
log_error() { :; }
refresh_managed_config_snapshot() { :; }
config_file="$fixture/AdGuardHome.yaml"
: >"$config_file"
work_dir="$fixture"
redirect_mode=none
load_settings() { service_enabled=1; uci_guard_no_delta adguardhome; }
validate_work_dir_mount_dependency() { :; }
load_active_tls_access() { TLS_USES_ACME=1 TLS_FINGERPRINT="$material"; }
check_core_config() { :; }
sync_tls_access() {
	uci -q set "$key=${concurrent:-$material}" && uci -q commit adguardhome || return 1
	[ "$fault" != snapshot ]
}
official_running() { return 1; }
clear_recorded_integration_locked() { :; }
core_runtime_fingerprint() { printf 'fixture\n'; }
resume_yaml_runtime() { :; }
start_official_core() { starts=$((starts + 1)); }
load_runtime_dns_port() { dns_port=53335; }
wait_for_core_ready() {
	[ "$fault" = pending ] || return 0
	uci set adguardhome.luci.redirect=redirect
	cp "$UCI_CONFIG_DIRECTORY/adguardhome" "$fixture/before"
	cp "$UCI_DELTA_DIRECTORY/adguardhome" "$fixture/pending"
	return 1
}
apply_integration_locked() { :; }
record_ready_core_runtime() { :; }

key=adguardhome.luci.managed_tls_fingerprint
printf "config luci 'luci'\n option redirect 'none'\n option managed_tls_fingerprint 'old'\n" >"$UCI_CONFIG_DIRECTORY/adguardhome"
starts=0 material=new registry='{"AdGuardHome":false}'
fault=none
if tls_refresh_locked; then exit 1; fi
[ "$(uci get "$key")" = old ]
registry='{"AdGuardHome":{}}'
fault=snapshot
if tls_refresh_locked; then exit 1; fi
[ "$starts" = 0 ]
[ "$(uci get "$key")" = old ]

# The user stages a setting after the new certificate has been recorded.
# A failed start must preserve both files, then retry after the user reverts.
fault=pending
if tls_refresh_locked; then exit 1; fi
[ "$starts" = 1 ]
cmp "$fixture/before" "$UCI_CONFIG_DIRECTORY/adguardhome"
cmp "$fixture/pending" "$UCI_DELTA_DIRECTORY/adguardhome"
[ "$(cat "$NORMALIZER_RUNTIME_DIR/acme-retry")" = new ]
uci revert adguardhome
fault=none registry='{}'
tls_refresh_locked
[ "$starts" = 1 ]
registry='{"AdGuardHome":{}}'
tls_refresh_locked
[ "$starts" = 2 ]
[ ! -e "$NORMALIZER_RUNTIME_DIR/acme-retry" ]
tls_refresh_locked
[ "$starts" = 2 ]

# A different writer's committed fingerprint must survive a stale rollback.
concurrent=other
if tls_refresh_locked; then exit 1; fi
[ "$starts" = 2 ]
unset concurrent
material=other
tls_refresh_locked
[ "$starts" = 3 ]
restore_tls_fingerprint old new
[ "$(uci get "$key")" = other ]
restore_tls_fingerprint '' other
if uci -q get "$key"; then exit 1; fi
[ -z "$(uci changes adguardhome)" ]
printf 'ok - ACME recovery preserves pending edits and retries only under an active coordinator\n'

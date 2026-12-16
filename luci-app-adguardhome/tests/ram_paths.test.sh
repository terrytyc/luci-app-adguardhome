#!/bin/sh
set -eu
base=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
. "$base/tests/lib/function-body.sh"
init="$base/root/etc/init.d/AdGuardHome"
eval "$(function_body "$init" ram_paths_compatible)"
work=/etc/AdGuardHome
ram_paths_compatible "$base/root/usr/share/luci-app-adguardhome/default.yaml" "$work"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT HUP INT TERM
file=$root/AdGuardHome.yaml
for separator in '\r' '\302\205' '\342\200\250' '\342\200\251'; do
	printf '# comment%bstatistics:%b  dir_path: %s/data\n' "$separator" "$separator" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
done
for prefix in '---' '--- !!map'; do
	printf '%s {statistics: {dir_path: %s/data}}\n' "$prefix" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
done
printf '\377\376s\000t\000a\000t\000' >"$file"
if ram_paths_compatible "$file" "$work"; then exit 1; fi
printf '%s\n' '--- # document' 'statistics:' '  dir_path: ""' >"$file"
ram_paths_compatible "$file" "$work"
for section in querylog statistics; do
	for path in '""' "''" /mnt/logs /etc/AdGuardHome/data2; do
		printf '%s:\r\n  dir_path: %s # optional\r\n' "$section" "$path" >"$file"
		ram_paths_compatible "$file" "$work"
	done
	for path in "$work/data" "$work/data/" "$work/data/nested" "$work/./data" \
		"'/etc/AdGuardHome/data/logs'" '"/etc/AdGuardHome/data"' \
		/tmp/luci-app-adguardhome-memory/work/data /var/luci-app-adguardhome-memory/work/data \
		'./data' '../other' '*anchor'; do
		printf '%s:\n  dir_path: %s\n' "$section" "$path" >"$file"
		if ram_paths_compatible "$file" "$work"; then exit 1; fi
	done
	printf '%s: {dir_path: %s/data}\n' "$section" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
	for mapping in '<<: {dir_path: /etc/AdGuardHome/data}' \
		'<<: *directory' '{dir_path: /etc/AdGuardHome/data}' \
		'"\u0064ir_path": /etc/AdGuardHome/data' \
		'!!str dir_path: /etc/AdGuardHome/data'; do
		printf '%s:\n  %s\n' "$section" "$mapping" >"$file"
		if ram_paths_compatible "$file" "$work"; then exit 1; fi
	done
	printf '%s:\n  dir_path: # folded\n    /etc/AdGuardHome/data\n' "$section" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
	printf '%s:\n  dir_path:\n  enabled: true\n' "$section" >"$file"
	ram_paths_compatible "$file" "$work"
done
for key in file certificate_path private_key_path upstream_dns_file ipset_file dnscrypt_config_file url; do
	printf 'section:\n  %s: %s/data/shared\n' "$key" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
done
printf 'filters:\n  - url: %s/data/filter\n' "$work" >"$file"
if ram_paths_compatible "$file" "$work"; then exit 1; fi
printf 'filters: [{url: /etc/AdGuardHome/data/filter}]\n' >"$file"
if ram_paths_compatible "$file" "$work"; then exit 1; fi
printf 'filters: []\nwhitelist_filters: [] # valid\n' >"$file"
ram_paths_compatible "$file" "$work"

# Both ordinary and forced Apply must test the active backing before
# stopping the supervised core or withdrawing a working DNS route.
for fn in memory_paths_verified orchestrate_core_locked stop_wrapper_locked wait_for_core_ready; do
	eval "$(function_body "$init" "$fn")"
done
MEMORY_ACTIVE=1 MEMORY_BACKING_WORK_DIR="$root"
memory_requested=1 service_enabled=1
persistent_work_dir="$root/other"
mkdir "$persistent_work_dir"
printf 'statistics:\n  dir_path: ""\n' >"$persistent_work_dir/AdGuardHome.yaml"
OFFICIAL_SERVICE=unexpected_change
unexpected_change() { : >"$root/changed"; return 1; }
clear_recorded_integration_locked() { unexpected_change; }
load_settings() { :; }
log_error() { :; }
printf 'statistics:\n  dir_path: %s/data\n' "$root" >"$file"
if orchestrate_core_locked || stop_wrapper_locked 0 restart; then exit 1; fi
[ ! -e "$root/changed" ]
printf 'statistics:\n  dir_path: ""\n' >"$file"
memory_paths_verified

# Model a core expanding a hidden directory into a canonical path during
# startup. A correct PID and healthy sockets alone cannot establish safety.
READY_TIMEOUT=1 READY_STABLE_COUNT=1
single_core_listener() { QUERYLOG_PROCESS=42:123; }
runtime_settings_match() {
	printf 'statistics:\n  dir_path: %s/data\n' "$root" >"$file"
}
if wait_for_core_ready 53335 none "$root"; then exit 1; fi
runtime_settings_match() { printf 'statistics:\n  dir_path: ""\n' >"$file"; }
wait_for_core_ready 53335 none "$root"
printf 'ok - RAM path isolation and local fallback for explicit disk data paths\n'

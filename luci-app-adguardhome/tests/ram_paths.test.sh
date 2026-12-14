#!/bin/sh
set -eu
base=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
. "$base/tests/lib/function-body.sh"
eval "$(function_body "$base/root/etc/init.d/AdGuardHome" ram_paths_compatible)"
work=/etc/AdGuardHome
ram_paths_compatible "$base/root/usr/share/luci-app-adguardhome/default.yaml" "$work"
file=$(mktemp)
trap 'rm -f "$file"' EXIT HUP INT TERM
for section in querylog statistics; do
	for path in '""' "''" /mnt/logs /etc/AdGuardHome/data2; do
		printf '%s:\r\n  dir_path: %s # optional\r\n' "$section" "$path" >"$file"
		ram_paths_compatible "$file" "$work"
	done
	for path in "$work/data" "$work/data/" "$work/data/nested" "$work/./data" \
		"'/etc/AdGuardHome/data/logs'" '"/etc/AdGuardHome/data"' \
		/tmp/luci-app-adguardhome-memory/work/data './data' '../other' '*anchor'; do
		printf '%s:\n  dir_path: %s\n' "$section" "$path" >"$file"
		if ram_paths_compatible "$file" "$work"; then exit 1; fi
	done
	printf '%s: {dir_path: %s/data}\n' "$section" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
done
for key in file certificate_path private_key_path upstream_dns_file url; do
	printf 'section:\n  %s: %s/data/shared\n' "$key" "$work" >"$file"
	if ram_paths_compatible "$file" "$work"; then exit 1; fi
done
printf 'filters:\n  - url: %s/data/filter\n' "$work" >"$file"
if ram_paths_compatible "$file" "$work"; then exit 1; fi
printf 'ok - RAM path isolation and local fallback for explicit disk data paths\n'

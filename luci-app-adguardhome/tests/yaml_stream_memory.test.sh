#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# A valid 512 KiB snapshot can contain half a million empty lines.
# Run the production readers and rewriters under a modest address limit.
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
init="$script_dir/../root/etc/init.d/AdGuardHome"
for name in yaml_get_section_value load_tls_access yaml_replace_tls_paths \
	yaml_replace_section_list_item install_yaml_temp; do
	eval "$(function_body "$init" "$name")"
done
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
file="$dir/config.yaml"
LC_ALL=C
export LC_ALL
awk 'BEGIN { for (i=0; i<510000; i++) print "" }' >"$file"
cat >>"$file" <<'YAML'
tls:
    enabled: true
    child:
        certificate_path: nested
    certificate_path: "/cert/old" # keep separate from the nested value
    private_key_path: '/key/old'
filtering:
  safe_fs_patterns:
  - /old/data/userfilters/*
  - /manual
  other:
    - /old/data/userfilters/*
YAML
resolve_tls_path() { RESOLVED_TLS_PATH="$1"; RESOLVED_TLS_EXTERNAL=0; }
TLS_PREFLIGHT_ONLY=1
(
	ulimit -v 24576
	load_tls_access "$file"
	[ "$TLS_CERT_REAL:$TLS_KEY_REAL" = /cert/old:/key/old ]
	yaml_replace_tls_paths /cert/new /key/new "$file"
	load_tls_access "$file"
	[ "$TLS_CERT_REAL:$TLS_KEY_REAL" = /cert/new:/key/new ]
	yaml_replace_section_list_item filtering safe_fs_patterns \
		'/old/data/userfilters/*' '/new/data/userfilters/*' "$file"
)
[ "$(wc -l <"$file")" -eq 510012 ]
grep -Fxq '        certificate_path: nested' "$file"
grep -Fxq '  - /new/data/userfilters/*' "$file"
grep -Fxq '  - /manual' "$file"
grep -Fxq '    - /old/data/userfilters/*' "$file"
for fault in duplicate missing repeated-section; do
	printf 'tls:\n  enabled: true\n  certificate_path: /cert/old\n' >"$file"
	case "$fault" in
		duplicate) printf '  certificate_path: /another\n  private_key_path: /key/old\n' >>"$file" ;;
		repeated-section) printf '  private_key_path: /key/old\ntls:\n  enabled: false\n' >>"$file" ;;
	esac
	cp "$file" "$dir/before"
	if load_tls_access "$file" || yaml_replace_tls_paths /a /b "$file"; then exit 1; fi
	cmp "$file" "$dir/before"
done
echo 'ok - bounded dense YAML reads and atomic TLS pair and list edits'

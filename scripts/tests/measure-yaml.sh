#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Measure only the production parsers, without running any router service.
set -euo pipefail
cd "$(dirname "$0")/../.."
runtime=${TARGET_ROOT:?Set TARGET_ROOT to the prepared OpenWrt x86_64 test root}
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
package=luci-app-adguardhome
source_root=$PWD/$package
if [[ $# == 1 ]]; then
	git archive "$1" "$package" | tar -C "$tmp" -xf -
	source_root=$tmp/$package
fi
export TARGET_ROOT="$runtime"
loader=$runtime/lib/ld-musl-x86_64.so.1
libs=$runtime/lib:$runtime/usr/lib
rpc=$source_root/root/usr/share/rpcd/ucode/luci.adguardhome
init=$source_root/root/etc/init.d/AdGuardHome
python3 - "$tmp" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
(root / 'dense').write_text('\n' * 510000 + 'tls:\n    enabled: true\n    certificate_path: /cert/old\n    private_key_path: /key/old\n')
(root / 'nested').write_text('dns:\n  port: 53335\n  nested:\n' + '    x: 1\n' * 55000)
(root / 'users').write_text('users:\n  - name: admin\n    password: $2a$10$' + 'x' * 53 + '\n' + '    x: 1\n' * 54000)
PY

. "$source_root/tests/lib/function-body.sh"
{
	function_body "$init" yaml_get_section_value
	function_body "$init" load_tls_access
	cat <<'SH'
awk() {
	"$TARGET_ROOT/lib/ld-musl-x86_64.so.1" --library-path "$TARGET_ROOT/lib:$TARGET_ROOT/usr/lib" \
		"$TARGET_ROOT/bin/busybox" awk "$@"
}
resolve_tls_path() { RESOLVED_TLS_PATH="$1"; RESOLVED_TLS_EXTERNAL=0; }
TLS_PREFLIGHT_ONLY=1
load_tls_access "$1" || exit 1
[ "$TLS_CERT_REAL:$TLS_KEY_REAL" = /cert/old:/key/old ]
SH
} >"$tmp/tls.sh"
{
	echo 'import { readfile } from "fs";'
	sed -n '/^function yaml_scalar(/,/^function credentials_info(/ { /^function credentials_info(/!p; }' "$rpc"
	sed -n '/^function yaml_config_values(/,/^function yaml_section_value(/ { /^function yaml_section_value(/!p; }' "$rpc"
	cat <<'UC'
let content = readfile(ARGV[0]);
if (ARGV[1] == 'users') {
	if (credential_record(content)?.username != 'admin') exit(1);
}
else if (yaml_config_values(content)?.dns?.values?.port != '53335') exit(1);
UC
} >"$tmp/parse.uc"

for name in nested users; do
	/usr/bin/time -f "$name: %M KiB maxRSS, %e s" "$loader" --library-path "$libs" \
		"$runtime/usr/bin/ucode" -L "$runtime/usr/lib/ucode" "$tmp/parse.uc" "$tmp/$name" "$name"
done
/usr/bin/time -f 'dense TLS: %M KiB maxRSS, %e s' "$loader" --library-path "$libs" \
	"$runtime/bin/busybox" ash "$tmp/tls.sh" "$tmp/dense"

#!/bin/sh
# Exercise the exact byte-preserving protection toggle used on respawn.
set -eu
[ -n "${UCODE_LOADER:-}" ] || { echo 'SKIP protection reconstruction (requires target ucode)'; exit 0; }
src="$(dirname "$0")/../scripts/core-runtime.mk"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
extract() {
	awk -v mode="$1" '
		index($0, "= " mode " ]; then") { active=1 }
		active && index($0, "import { readfile }") { body=1 }
		body { gsub(/\$\$/, "$"); print }
		body && /print\(sha256/ { exit }
	' "$src" >"$d/reconstruct.uc"
	[ -s "$d/reconstruct.uc" ]
}
extract previous-protection
reconstruct() {
	"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
		-L "${UCODE%/bin/ucode}/lib/ucode" "$d/reconstruct.uc" "$d/data"
}
check() {
	local expected
	expected=$(sha256sum "$d/old")
	[ "$(reconstruct)" = "${expected%% *}" ]
}
printf 'filtering:\n  protection_enabled: true' >"$d/data"
printf 'filtering:\n  protection_enabled: false' >"$d/old"
check
for kind in rules blank; do
	printf 'http:\n  address: "127.0.0.1"\nfiltering:\n  # retained\n  protection_enabled: false\n' >"$d/data"
	case "$kind" in
		rules) awk 'BEGIN { print "user_rules:"; for (i=0;i<82000;i++) print "  - x" }' ;;
		blank) awk 'BEGIN { for (i=0;i<520000;i++) print "" }' ;;
	esac >>"$d/data"
	sed 's/enabled: false/enabled: true/' "$d/data" >"$d/old"
	check
	printf '\n' >>"$d/data"
	if check; then echo 'extra bytes were ignored' >&2; exit 1; fi
done
for bad in '  protection_enabled: yes' '  protection_enabled: true # comment' \
	'  protection_enabled: true\n  protection_enabled: false' \
	'  protection_enabled: true\nfiltering:\n  x: y' \
	'other:\n  protection_enabled: false'; do
	printf 'filtering:\n%b\n' "$bad" >"$d/data"
	if reconstruct; then echo 'accepted ambiguous protection flag' >&2; exit 1; fi
done
echo 'ok - unique canonical protection toggle, large YAML and exact byte comparison'
extract previous-tls
cat >"$d/canonical" <<'EOF'
dns:
  port: 53335
tls:
  certificate_chain: ""
  certificate_path: /etc/ssl/cert.pem
  dnscrypt_config_file: ""
  server_name: agh.invalid
  private_key: ""
  private_key_path: /etc/ssl/key.pem
  port_dnscrypt: 0
  port_dns_over_quic: 0
  port_dns_over_tls: 853
  port_https: 10443
  enabled: true
  force_https: false
  strict_sni_check: false
querylog:
  enabled: true
EOF
awk 'NR<=3 || NR>=17 { print; next }
	{ row[NR]=$0 }
	NR==16 { n=split("14 7 15 13 12 11 10 6 4 8 5 9 16", x); for (i=1;i<=n;i++) print row[x[i]] }
' "$d/canonical" >"$d/old"
cp "$d/canonical" "$d/data"
check
for edit in 's/10443/10444/' 's/53335/53/' 's/key.pem/other.pem/' 's/enabled: true/enabled: false/'; do
	sed "$edit" "$d/canonical" >"$d/data"
	if check; then echo 'ignored a real TLS or DNS edit' >&2; exit 1; fi
done
for edit in '/^tls:$/p' '/^  port_https:/p' 's/server_name: .*/server_name: *alias/' \
	's/server_name: .*/server_name: |/' 's/10443/10443 # changed/'; do
	sed "$edit" "$d/canonical" >"$d/data"
	if reconstruct; then echo 'accepted an ambiguous TLS block' >&2; exit 1; fi
done
echo 'ok - only the exact TLS reorder can reproduce the trusted startup bytes'

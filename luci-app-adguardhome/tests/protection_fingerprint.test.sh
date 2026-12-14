#!/bin/sh
# Exercise the exact byte-preserving protection toggle used on respawn.
set -eu
[ -n "${UCODE_LOADER:-}" ] || { echo 'SKIP protection reconstruction (requires target ucode)'; exit 0; }
src="$(dirname "$0")/../scripts/core-runtime.mk"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
sed -n '/import { readfile }/,/print(sha256/p' "$src" >"$d/reconstruct.uc"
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

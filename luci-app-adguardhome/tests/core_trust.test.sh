#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

if [ -z "${ADGUARDHOME_TEST_UCI_ROOT:-}" ]; then
	printf 'skip - set ADGUARDHOME_TEST_UCI_ROOT for the managed core trust test\n'
	exit 0
fi
here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
temp="$(mktemp -d /tmp/agh-trust.XXXXXX)"
trap 'rm -rf "$temp"' EXIT HUP INT TERM
bin="$temp/AdGuardHome"
receipt="$temp/private/active"
mkdir -m 0700 "$temp/private" "$temp/runtime"
sed -e "s|/usr/libexec/agh-manager/AdGuardHome|$bin|g" \
	-e "s|/etc/luci-app-adguardhome-core|$temp/private|g" \
	-e "s|/var/run/luci-app-adguardhome-core|$temp/runtime|g" \
	"$here/../root/usr/share/luci-app-adguardhome/core-trust.uc" >"$temp/trust.uc"

trust() {
	"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
		-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" "$temp/trust.uc"
}
reject() {
	if trust >"$temp/out" || [ -s "$temp/out" ] || [ -e "$temp/ran" ]; then
		printf 'unexpected trust or execution for %s\n' "$1" >&2
		exit 1
	fi
}

# Discovery must never execute a pre-existing, unverified program.
printf '#!/bin/sh\ntouch "%s/ran"\n' "$temp" >"$bin"
chmod 0755 "$bin"
reject no-receipt
hash="$(sha256sum "$bin")"
hash="${hash%% *}"
printf '%s 1.0.3\n' "$hash" >"$receipt"
chmod 0600 "$receipt"
[ "$(trust)" = 1.0.3 ]
[ ! -e "$temp/ran" ]

chmod 0644 "$receipt"
reject public-receipt
chmod 0600 "$receipt"
chmod 0755 "$temp/private"
reject public-directory
chmod 0700 "$temp/private"
for path in "$bin" "$receipt"; do
	ln "$path" "$temp/alias"
	reject hardlink
	rm "$temp/alias"
	mv "$path" "$temp/alias"
	ln -s "$temp/alias" "$path"
	reject symlink
	mv -f "$temp/alias" "$path"
done
printf '%s 1.0.3\nextra\n' "$hash" >"$receipt"
reject trailing-data
printf '%s 1.0.3\n' "$hash" >"$receipt"
[ "$(trust)" = 1.0.3 ]
printf 'tampered\n' >>"$bin"
reject changed-executable
printf 'ok - managed core identity requires a matching private receipt\n'

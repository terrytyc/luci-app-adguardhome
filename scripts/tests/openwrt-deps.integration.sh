#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail
scripts=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
rt=${1:?prepared runtime required}
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
input=$work/input
bash "$scripts/offline/input.sh" "$rt" "$input"
files=("$input"/{base,packages}/*.apk)
[[ ${#files[@]} == 18 && -f $rt/root/etc/init.d/adguardhome ]]
# Extra files in a transferred artifact must never enter the signed bundle.
cp "$rt"/vendor/adguardhome-*.apk "$input/packages/"
bash "$scripts/prepare-test-runtime.sh" "$work/replay" "$input"
diff -r --exclude=packages.adb "$rt/deps" "$work/replay/deps"
cmp "$rt/root/usr/bin/AdGuardHome" "$work/replay/root/usr/bin/AdGuardHome"

reject() {
	local reason=$1
	if sh "$scripts/openwrt-deps.sh" "$rt/apk/sbin/apk.static" "$work/$reason" \
		"$rt/rootfs.tar.gz" "$input" >"$work/$reason.log" 2>&1; then
		echo "FAIL: accepted $reason" >&2
		exit 1
	fi
}
index=$input/base/packages.adb
head -c 128 "$rt/deps/base/packages.adb" >"$index"
reject broken-index
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/test.pem"
"$rt/apk/sbin/apk.static" mkndx --allow-untrusted --sign-key "$work/test.pem" \
	--output "$index" "$input/base/"*.apk
reject wrong-signer
cp "$rt/deps/base/packages.adb" "$index"
flock=("$input"/base/flock-*.apk)
python3 - "${flock[0]}" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
data = bytearray(path.read_bytes())
data[len(data) // 2] ^= 1
path.write_bytes(data)
PY
reject same-size-corruption
cp "$input"/base/terminfo-*.apk "${flock[0]}"
reject substituted-package
rm -- "${flock[0]}"
reject missing-package
echo 'OPENWRT_DEPS_OK offline replay, signed index, package integrity and allowlist'

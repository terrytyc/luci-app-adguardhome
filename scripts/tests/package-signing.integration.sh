#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Exercise the production publisher with real SDK APKs and a disposable key.
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
apk=${1:?APK tool required}
packages=${2:?Built APK directory required}
temporary=$(mktemp -d /tmp/adguardhome-signing.XXXXXX)
trap 'rm -rf -- "$temporary"' EXIT
main=("$packages"/luci-app-adguardhome-manager-*.apk)
[[ ${#main[@]} == 1 && -f ${main[0]} ]]
version=${main[0]##*/luci-app-adguardhome-manager-}
version=${version%.apk}
# Check numeric sorting within the manager package with the real APK tool.
for pair in '4.0.0 4.0.1' '4.0.9 4.0.10' '4.0.10 4.1.0'; do
	read -r old new <<<"$pair"
	[[ $("$apk" version -t "$old" "$new") == '<' ]]
done
sha256sum "$packages/"*.apk >"$temporary/input.sha256"
mkdir "$temporary/keys" "$temporary/empty-keys" "$temporary/download"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 \
	-out "$temporary/private.pem" 2>/dev/null
openssl pkey -in "$temporary/private.pem" -pubout \
	-out "$temporary/keys/public-key.pem" 2>/dev/null
export APK_SIGNING_KEY_B64
APK_SIGNING_KEY_B64=$(base64 <"$temporary/private.pem" | tr -d '\n')
if [[ -n ${5:-} ]]; then
	export FULL_APK_DIR="$temporary/full"
	mkdir "$FULL_APK_DIR"
	cp "$5/"*-x86_64-full.apk "$FULL_APK_DIR/"
fi
sh "$repo/scripts/publish-feed.sh" "$apk" "$temporary/keys/public-key.pem" \
	"v$version" "$packages" "$temporary/feed"
unset APK_SIGNING_KEY_B64
sha256sum --check "$temporary/input.sha256"

for name in luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn; do
	package=$name-$version.apk
	"$apk" --keys-dir "$temporary/keys" verify "$temporary/feed/$package"
	if "$apk" --keys-dir "$temporary/empty-keys" verify "$temporary/feed/$package" \
		>"$temporary/untrusted.log" 2>&1; then
		printf 'FAIL: APK trusted without the signing key\n' >&2; exit 1
	fi
	grep -q 'UNTRUSTED signature' "$temporary/untrusted.log"
	head -c 128 "$temporary/feed/$package" >"$temporary/truncated.apk"
	if "$apk" --keys-dir "$temporary/keys" verify "$temporary/truncated.apk" >/dev/null 2>&1; then
		printf 'FAIL: truncated APK accepted\n' >&2; exit 1
	fi
	mkdir "$temporary/original-$name" "$temporary/signed-$name"
	"$apk" extract --allow-untrusted --destination "$temporary/original-$name" "$packages/$package"
	"$apk" --keys-dir "$temporary/keys" extract --destination "$temporary/signed-$name" "$temporary/feed/$package"
	diff -r "$temporary/original-$name" "$temporary/signed-$name"
done

"$apk" --keys-dir "$temporary/keys" --repositories-file /dev/null \
	--repository "$temporary/feed/packages.adb" --arch x86_64 \
	fetch --output "$temporary/download" luci-app-adguardhome-manager luci-i18n-adguardhome-manager-zh-cn
for package in "$temporary/download/"*.apk; do
	cmp "$package" "$temporary/feed/${package##*/}"
done
[[ $(find "$temporary/download" -name '*.apk' | wc -l) == 2 ]]
printf 'PACKAGE_SIGNING_OK: standalone trust, missing-key/corruption rejection, unchanged payload and signed-feed download\n'

# Test the complete offline artifact before shipping its exact input set.
if [[ -n ${3:-} ]]; then
	runtime=$3
	input=${4:-$temporary/inputs}
	bash "$repo/scripts/offline/input.sh" "$runtime" "$input"
	export APK_SIGNING_KEY_B64
	APK_SIGNING_KEY_B64=$(base64 <"$temporary/private.pem" | tr -d '\n')
	# The release image can sign and verify, but its older apk cannot
	# resolve version constraints. No second network dependency for this test.
	cat >"$temporary/signer" <<'SH'
#!/bin/sh
for arg do
	[ "$arg" != fetch ] || exit 1
done
exec "$TEST_APK" "$@"
SH
	chmod +x "$temporary/signer"
	build_offline() {
		TEST_APK="$apk" sh "$repo/scripts/offline/build.sh" "$temporary/signer" \
			"$temporary/keys/public-key.pem" "$temporary/feed" "$1" "$2" "$version"
	}
	mkdir "$temporary/tampered"
	cp -r "$input/." "$temporary/tampered/"
	printf x >>"$temporary/tampered/apk-tools-static.apk"
	if build_offline "$temporary/tampered" "$temporary/rejected" >"$temporary/tampered.log" 2>&1; then
		echo 'FAIL: changed resolver archive accepted' >&2
		exit 1
	fi
	build_offline "$input" "$temporary/offline"
	unset APK_SIGNING_KEY_B64
	AGH_OFFLINE_BUNDLE="$temporary/offline/adguardhome-manager-$version-linux-amd64-offline.tar.gz" \
		AGH_SCENARIO=offline bash "$repo/scripts/tests/target-apk.integration.sh" "$runtime" "$packages"
fi

if [[ -n ${5:-} ]]; then
	(cd "$FULL_APK_DIR" && sha256sum -c *.sha256)
	AGH_SCENARIO=full-apk AGH_FULL_KEY="$temporary/keys/public-key.pem" \
		bash "$repo/scripts/tests/target-apk.integration.sh" "$runtime" "$FULL_APK_DIR"
	# Reproduce the tagged-source failure, migrate both world entries via
	# the solver and verify the ordinary and firmware selections separately.
	mkdir "$temporary/root" "$temporary/base"
	tar -xzf "$runtime/rootfs.tar.gz" -C "$temporary/root"
	tar -xzf "$temporary/offline/"*.tar.gz --strip-components=1 -C "$temporary/base"
	manager=luci-app-adguardhome-manager
	locale=luci-i18n-adguardhome-manager-zh-cn
	solve() {
		"$apk" --keys-dir "$temporary/keys" --network=no --root "$temporary/root" \
			--arch x86_64 --repositories-file "$temporary/repositories" --no-scripts --sync=no "$@"
	}
	echo "$temporary/base/packages/packages.adb" >"$temporary/repositories"
	solve add rsync curl flock gpgv2 ucode-mod-digest
	echo "@terrytyc $temporary/feed/packages.adb" >"$temporary/repositories"
	if solve --simulate add "$manager" >"$temporary/tagged" 2>&1; then exit 1; fi
	grep -Fq 'masked in: @terrytyc' "$temporary/tagged"
	solve add "$manager@terrytyc" "$locale@terrytyc"
	echo "$temporary/feed/packages.adb" >"$temporary/repositories"
	solve add --upgrade "$manager" "$locale"
	for n in "$manager" "$locale"; do grep -Fxq "$n" "$temporary/root/etc/apk/world"; done
	[[ ! -e $temporary/root/usr/share/luci-app-adguardhome/bootstrap.tar.gz ]]
	echo "$temporary/firmware/packages.adb" >"$temporary/repositories"
	solve add --upgrade "$manager" "$locale"
	cmp "$runtime/core.tar.gz" "$temporary/root/usr/share/luci-app-adguardhome/bootstrap.tar.gz"
	echo 'CHANNELS_OK untagged lightweight feed, migrated world, independent signed firmware bootstrap'
fi

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

set -Eeuo pipefail

umask 022

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(git -C "$SCRIPT_DIR/.." rev-parse --show-toplevel)
APK_VERIFIER=$SCRIPT_DIR/verify-apk.sh
PACKAGE_REL=luci-app-adguardhome
SDK=${SDK:-/root/sdk-x86-64}
OUTPUT_DIR=${OUTPUT_DIR:-$REPO/dist}
JOBS=${JOBS:-$(nproc)}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

for command_name in awk cp git gzip make mktemp nproc readlink sha256sum tar; do
	command -v "$command_name" >/dev/null 2>&1 ||
		die "required command is unavailable: $command_name"
done

[[ -d $SDK && -f $SDK/.config ]] || die "initialized SDK is missing: $SDK"
[[ -f $APK_VERIFIER ]] || die "APK verifier is missing: $APK_VERIFIER"
SDK=$(cd -- "$SDK" && pwd -P)
grep -Fqx 'CONFIG_TARGET_ARCH_PACKAGES="x86_64"' "$SDK/.config" ||
	die 'SDK is not configured for x86_64 packages'

source_commit=$(git -C "$REPO" rev-parse --verify "${SOURCE_REF:-HEAD}^{commit}")
stage=$(mktemp -d "${TMPDIR:-/tmp}/luci-app-adguardhome-build.XXXXXX")
stage=$(cd -- "$stage" && pwd -P)
link=$SDK/package/feeds/local/luci-app-adguardhome
old_link=

cleanup() {
	local rc=$?
	trap - EXIT HUP INT TERM
	if [[ -n $old_link ]]; then
		# Only the source directory installed below can replace this SDK link.
		if [[ -d $link && ! -L $link ]]; then
			mv -- "$link" "$stage/source/$PACKAGE_REL" || exit 1
		fi
		ln -sfn "$old_link" "$link"
	fi
	case "$stage" in
		*/luci-app-adguardhome-build.*) rm -rf -- "$stage" ;;
	esac
	exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

[[ -L $link ]] || die "initialized SDK package link is missing: $link"

source_tar=$stage/source.tar.gz
git -C "$REPO" archive --format=tar "$source_commit" "$PACKAGE_REL" | gzip -n -9 >"$source_tar"
mkdir "$stage/source"
tar -xzf "$source_tar" -C "$stage/source"
staged_package=$stage/source/$PACKAGE_REL
[[ -f $staged_package/Makefile ]] || die 'source snapshot omitted the package Makefile'

read_make_value() {
	awk -F':=' -v key="$1" '
		$1 == key && NF == 2 { count++; sub(/^[[:space:]]*/, "", $2); print $2 }
		END { if (count != 1) exit 1 }
	' "$staged_package/Makefile" || die "expected one explicit $1 assignment"
}

package_name=$(read_make_value PKG_NAME)
package_version=$(read_make_value PKG_VERSION)
release=$(read_make_value PKG_RELEASE)
[[ $package_name == luci-app-adguardhome-manager ]] || die 'unexpected manager package name'
[[ $package_version =~ ^([4-9]|[1-9][0-9]+)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
	die 'manager PKG_VERSION must be X.Y.Z starting at 4.0.0'
[[ -z $release ]] || die 'leave PKG_RELEASE empty and increment PKG_VERSION'
source_name=$package_name-$package_version.tar.gz

# Only the separate x86_64 first-install artifact carries the official archive.
# Derive its pin from the same revision as the runtime and integration tests.
if [[ -n ${FULL_CORE_ARCHIVE:-} ]]; then
	[[ $package_version == 4.0.1 ]] || die 'review the core pin and revision before building another full APK'
	archive_sha=$(git -C "$REPO" show "$source_commit:scripts/prepare-test-runtime.sh" |
		awk '$1=="fetch" && $2=="core.tar.gz"{print $3}')
	[[ $archive_sha =~ ^[0-9a-f]{64}$ ]] || die 'ambiguous core archive pin'
	archive_path=$staged_package/root/usr/share/luci-app-adguardhome/bootstrap.tar.gz
	cp "$FULL_CORE_ARCHIVE" "$archive_path"
	echo "$archive_sha  $archive_path" | sha256sum -c -
fi

# A real directory inside the SDK gives both APKs a stable, SDK-relative
# origin. A symlink to mktemp would embed that random path in the metadata.
old_link=$(readlink "$link")
rm -- "$link"
mv -- "$staged_package" "$link"

make_args=(V=s PKG_PO_VERSION="$package_version" AGH_FULL_APK="${FULL_CORE_ARCHIVE:+1}")
[[ ${NO_DEPS:-0} != 1 ]] || make_args+=(NO_DEPS=1)
make -C "$SDK" package/luci-app-adguardhome/clean "${make_args[@]}"
make -C "$SDK" -j"$JOBS" package/luci-app-adguardhome/compile "${make_args[@]}"

package_output=$SDK/bin/packages/x86_64/local
if [[ -n ${FULL_CORE_ARCHIVE:-} ]]; then
	name=$package_name-$package_version-r1
	artifact=$name-x86_64-full.apk
	apk=$SDK/staging_dir/host/bin/apk
	"$apk" verify --allow-untrusted "$package_output/$name.apk"
	"$apk" adbdump --format yaml "$package_output/$name.apk" >"$stage/full.yaml"
	grep -Fxq "  name: $package_name" "$stage/full.yaml"
	grep -Fxq "  version: $package_version-r1" "$stage/full.yaml"
	grep -Fxq '  arch: x86_64' "$stage/full.yaml"
	mkdir "$stage/full"
	"$apk" extract --allow-untrusted --destination "$stage/full" "$package_output/$name.apk"
	cmp "$FULL_CORE_ARCHIVE" "$stage/full/usr/share/luci-app-adguardhome/bootstrap.tar.gz"
	test -s "$stage/full/usr/lib/lua/luci/i18n/AdGuardHome-full.zh-cn.lmo"
	test ! -e "$stage/full/usr/libexec/agh-manager/AdGuardHome"
	mkdir -p "$OUTPUT_DIR"
	cp "$package_output/$name.apk" "$OUTPUT_DIR/$artifact"
	sha256sum "$OUTPUT_DIR/$artifact"
	printf 'FULL_APK_OK version=%s-r1 commit=%s\n' "$package_version" "$source_commit"
	exit 0
fi
main_name=$package_name-$package_version.apk
i18n_name=luci-i18n-adguardhome-manager-zh-cn-$package_version.apk
main_apk=$package_output/$main_name
i18n_apk=$package_output/$i18n_name
[[ -f $main_apk ]] || die "main APK was not built: $main_apk"
[[ -f $i18n_apk ]] || die "Chinese APK was not built with the main version: $i18n_apk"

apk_host=$SDK/staging_dir/host/bin/apk
[[ -x $apk_host ]] || die "SDK APK verifier is missing: $apk_host"
sh "$APK_VERIFIER" "$apk_host" "$package_version" "$main_apk" "$i18n_apk"

mkdir -p "$OUTPUT_DIR"
cp -p "$source_tar" "$OUTPUT_DIR/$source_name"
cp -p "$main_apk" "$i18n_apk" "$OUTPUT_DIR/"
sha256sum "$OUTPUT_DIR/$source_name" "$OUTPUT_DIR/$main_name" "$OUTPUT_DIR/$i18n_name"
printf 'BUILD_OK version=%s commit=%s output=%s\n' "$package_version" "$source_commit" "$OUTPUT_DIR"

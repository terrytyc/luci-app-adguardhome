#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Real APK coexistence and solver conflicts, isolated from host files and services; full suite only.
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
apk=${APK_BIN:-${SDK:-/root/sdk-x86-64}/staging_dir/host/bin/apk}
busybox=${STATIC_BUSYBOX:-$(command -v busybox || true)}
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ $(id -u) == 0 && -x $apk && -x $busybox ]] || die 'root, APK_BIN and static BusyBox are required'
[[ $("$apk" --version) == 'apk-tools 3.'* ]] || die 'APK v3 is required'
temporary=$(mktemp -d /tmp/adguardhome-package-replaces.XXXXXX)
trap 'rm -rf -- "$temporary"' EXIT

# Evaluate the same negative APK dependency passed to package-pack.mk.
mkdir -p "$temporary/sdk/feeds/luci"
printf 'comma:=,\nCONFIG_USE_APK:=y\n' >"$temporary/sdk/rules.mk"
: >"$temporary/sdk/feeds/luci/luci.mk"
{
	printf 'include %s/luci-app-adguardhome/Makefile\n' "$repo"
	printf 'metadata:\n\t@echo "$(PKG_NAME) $(Package/$(PKG_NAME)/DEPENDS) $(APK_SCRIPTS_$(PKG_NAME))"\n'
} >"$temporary/metadata.mk"
read -r manager comma conflict extra < <(make -s -f "$temporary/metadata.mk" TOPDIR="$temporary/sdk" metadata)
[[ $manager == luci-app-adguardhome-manager && $comma == , && $conflict == '!luci-app-adguardhome' && -z $extra ]] ||
	die 'unexpected APK conflict or replacement metadata'
legacy=${conflict#!}
vendor=adguardhome
cat >"$temporary/remove" <<'SH'
#!/bin/sh
echo removed >>/removed
SH
for pkg in "$manager" "$vendor" "$legacy"; do
	payload=$temporary/$pkg
	args=()
	case "$pkg" in
		"$manager")
			paths=(etc/init.d/AdGuardHome etc/config/aghmanager etc/capabilities/aghmanager.json usr/share/luci-app-adguardhome/aghmanager)
			args=(--info "depends:$conflict") ;;
		"$vendor")
			paths=(etc/init.d/adguardhome etc/config/adguardhome etc/capabilities/adguardhome.json usr/bin/AdGuardHome) ;;
		"$legacy")
			# Deliberately disjoint. A failure must come from dependency
			# resolution, even if the old files have already been removed.
			paths=(usr/share/legacy-service) ;;
	esac
	for path in "${paths[@]}"; do
		mkdir -p "$payload/${path%/*}"
		echo "$pkg" > "$payload/$path"
	done
	"$apk" mkpkg --info "name:$pkg" --info version:4.0.0-r0 --info arch:noarch \
		"${args[@]}" --files "$payload" --script "pre-deinstall:$temporary/remove" \
		--output "$temporary/$pkg-4.0.0-r0.apk" >/dev/null
done
"$apk" mkndx --allow-untrusted --output "$temporary/packages.adb" "$temporary"/*.apk >/dev/null
apk_call() {
	"$apk" --root "$root" --arch x86_64 --network=no --repositories-file /dev/null \
		--allow-untrusted --sync=no --repository "$temporary/packages.adb" "$@"
}
count=0
for source in local repository; do
	for pair in "$vendor $manager" "$manager $vendor" "$legacy $manager" "$manager $legacy"; do
		read -r first second <<<"$pair"
		count=$((count + 1))
		root=$temporary/root-$count
		mkdir -p "$root/bin" "$root/etc/AdGuardHome/data" "$root/etc/ssl/acme" "$root/usr/libexec/agh-manager"
		cp "$busybox" "$root/bin/busybox"
		ln -s busybox "$root/bin/sh"
		chroot "$root" /bin/sh -c ':' || die 'BusyBox must be static'
		for file in etc/AdGuardHome/AdGuardHome.yaml etc/AdGuardHome/data/user-data etc/ssl/acme/certificate usr/libexec/agh-manager/AdGuardHome; do
			echo "$file" >"$root/$file"
			sha256sum "$root/$file" >> "$temporary/$count.sha256"
		done
		a=$first b=$second
		if [[ $source == local ]]; then
			a=$temporary/$first-4.0.0-r0.apk b=$temporary/$second-4.0.0-r0.apk
		fi
		apk_call add --initdb "$a" >"$temporary/install.log" 2>&1
		if [[ $first == "$legacy" || $second == "$legacy" ]]; then
			if apk_call add "$b" >"$temporary/solver.log" 2>&1; then
				die "solver accepted conflicting $first and $second"
			fi
			grep -Fq "[$conflict]" "$temporary/solver.log" || { cat "$temporary/solver.log" >&2; die 'unexpected solver failure'; }
			apk_call info -e "$first" >/dev/null || die 'conflict uninstalled the first package'
			! apk_call info -e "$second" >/dev/null || die 'conflicting package was installed'
			[[ ! -e $root/removed ]] || die 'conflict ran a removal hook'
		else
			apk_call add "$b" >"$temporary/coexist.log" 2>&1 || { cat "$temporary/coexist.log" >&2; die 'coexistence failed'; }
			apk_call fix --reinstall "$manager" >"$temporary/fix.log" 2>&1
			for pkg in "$first" "$second"; do
				while IFS= read -r file; do
					[[ $(apk_call info --who-owns --quiet "/$file") == "$pkg" ]] || die "ownership lost for $file"
				done < <(find "$temporary/$pkg" -type f -printf '%P\n')
			done
			apk_call del "$first" >"$temporary/del.log" 2>&1
			apk_call info -e "$second" >/dev/null || die 'removing one package removed its peer'
			[[ $(<"$root/removed") == removed ]] || die 'unexpected removal hook count'
			while IFS= read -r file; do
				cmp "$temporary/$second/$file" "$root/$file" || die "peer removal modified $file"
			done < <(find "$temporary/$second" -type f -printf '%P\n')
		fi
		sha256sum -c "$temporary/$count.sha256" >/dev/null || die 'user data or independent core changed'
	done
done
printf 'APK conflicts and coexistence: %s ownership/data/hook cases passed\n' "$count"

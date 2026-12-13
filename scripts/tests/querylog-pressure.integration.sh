#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Use the target interpreter and real, size-limited mounts. No host files or
# router partitions are filled. Keep the parent trap outside the mount namespace.
set -Eeuo pipefail
if [[ ${1:-} != child ]]; then
	base=$(mktemp -d /tmp/agh-query-space.XXXXXX)
	trap 'rmdir "$base"' EXIT
	chmod 755 "$base"
	unshare --mount --fork --kill-child bash "$0" child "$base"
	exit
fi
mount --make-rprivate /
base=$2
mount -t tmpfs -o size=16m tmpfs "$base"
work="$base/work"
data="$work/data"
target="$base/backing"
mkdir -p "$data" "$target" "$base/external"
for d in "$data" "$target" "$base/external"; do
	mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700 tmpfs "$d"
done
root=${TARGET_ROOT:?}
cp -a "$root/lib" "$base/lib"
mkdir "$base/modules"
cp "$root/usr/lib/ucode/fs.so" "$base/modules/"
cp "$root/usr/bin/ucode" "$base/ucode"
cp luci-app-adguardhome/root/usr/share/luci-app-adguardhome/querylog.uc "$base/guard.uc"
chmod 755 "$base/lib" "$base/modules"
chmod 644 "$base/guard.uc"
# The dynamic loader and its libraries must be accessible after dropping uid.
cp -P "$root"/usr/lib/*.so* "$base/lib/"
probe() {
	setpriv --reuid=853 --regid=853 --clear-groups \
		"$base/lib/ld-musl-x86_64.so.1" --library-path "$base/lib" \
		"$base/ucode" -L "$base/modules" "$base/guard.uc" "$1" "$work" "$target" "${2:-}"
}
plan() {
	find "$data" -mindepth 1 -printf '%P\0' | probe plan "$data"
}
guard() {
	local budget=
	if [[ $1 == save ]]; then budget=$(plan) || return 1; fi
	probe "$1" "$budget"
}
write() {
	dd if=/dev/zero of="$1" bs=1024 count="$2" status=none
	chown 853:853 "$1"
}
config() {
	printf 'querylog:\n  dir_path: "%s"\n  enabled: true\n  file_enabled: true\n' "$1" >"$work/AdGuardHome.yaml"
}
config ''
current=querylog.json
old=querylog.json.1
write "$data/$current" 2048
write "$data/$old" 2048
write "$data/stats.db" 128
guard disk
[[ -s $data/$old && -s $data/$current ]]
write "$data/fill" 3200
guard disk
[[ ! -e $data/$old && -s $data/$current ]]
echo 'ok - healthy filesystem preserved both logs; low space reclaimed only the rotated log'
write "$data/$old" 128
write "$data/fill" 5500
guard ram
[[ ! -e $data/$old && ! -e $data/$current && -s $data/stats.db ]]
echo 'ok - insufficient after first pass, active log cleared but database preserved'
write "$data/fill" 0
write "$data/$old" 1024
write "$data/$current" 1024
write "$target/$old" 1024
write "$target/$current" 512
write "$target/fill" 5984
[[ $(guard save) == '. 1' ]]
[[ ! -e $target/$old && -s $target/$current && -s $data/$old && -s $data/$current ]]
write "$target/fill" 7000
[[ $(guard save) == '. 2' ]]
[[ ! -e $target/$current && -s $data/$current ]]
write "$target/fill" 0
[[ -z $(guard save) ]]
echo 'ok - reserve calculated on backing partition, refill suppressed only under pressure'
# 1024 KiB above reserve. The two managed logs already match in size.
# Test database and rule growth together, including a pending shrink
# which must not be counted as free space until it really happens.
write "$data/$old" 512
write "$data/$current" 512
mkdir "$data/filters" "$target/filters"
chown 853:853 "$data/filters" "$target/filters"
write "$data/filters/8.txt" 512
write "$target/filters/8.txt" 256
for extra in 1024 1536 2048; do
	write "$target/fill" 4864
	write "$target/$old" 512
	write "$target/$current" 512
	write "$data/stats.db" "$extra"
	[[ $(plan) == "$((extra + 256)) ." ]]
	case "$extra" in
		1024) [[ $(guard save) == '. 1' && -s $target/$current ]] ;;
		1536) [[ $(guard save) == '. 2' && ! -e $target/$current ]] ;;
		2048) if guard save 2>/dev/null; then echo 'oversize write-back accepted' >&2; exit 1; fi ;;
	esac
	[[ ! -e $target/$old && -s $data/$old && -s $data/$current && -s $data/stats.db ]]
done
write "$target/fill" 0
write "$data/stats.db" 128
write "$data/$old" 1024
write "$data/$current" 1024
truncate -s 128K "$target/stats.db"
[[ $(plan) == '384 .' ]]
write "$target/stats.db" 128
[[ $(plan) == '256 .' ]]
if printf 'stats.db' | probe plan "$data" 2>/dev/null; then echo 'partial input accepted' >&2; exit 1; fi
stale=$(plan)
config "$base/external"
if probe save "$stale" 2>/dev/null; then echo 'stale plan accepted' >&2; exit 1; fi
write "$target/fill" 6400
if guard save 2>/dev/null; then echo 'external path bypassed data budget' >&2; exit 1; fi
write "$target/fill" 0
write "$target/filters/8.txt" 0
write "$target/stats.db" 0
write "$data/filters/8.txt" 0
echo 'ok - positive DB/rule growth, sparse files, space after both removals and changed paths'
config '../../unknown'
guard save
write "$target/fill" 7050
if guard save 2>/dev/null; then echo 'unverified write-back accepted' >&2; exit 1; fi
[[ -s $data/$old && -s $data/$current ]]
write "$target/fill" 0
echo 'ok - ambiguous YAML never selects a deletion target or bypasses space checks'
config "$base/external"
write "$base/external/$old" 512
write "$base/external/$current" 128
write "$base/external/fill" 6750
guard disk
[[ ! -e $base/external/$old && -s $base/external/$current && -s $data/$old ]]
ln "$base/external/$current" "$base/external/$old"
write "$base/external/fill" 7450
if guard disk 2>/dev/null; then echo 'unsafe links accepted' >&2; exit 1; fi
[[ -s $base/external/$old && -s $base/external/$current ]]
unlink "$base/external/$old"
ln -s "$data/$old" "$base/external/$old"
if guard disk 2>/dev/null; then echo 'symlink accepted' >&2; exit 1; fi
[[ -L $base/external/$old && -s $data/$old ]]
echo 'ok - custom path uses its own volume; hard links and symlinks rejected'
# Reclaim memory even if the tmpfs has room. Fake meminfo only within
# this private mount namespace, leaving the actual host under no pressure.
config ''
printf 'MemTotal: 131072 kB\nMemAvailable: 512 kB\n' >"$base/meminfo"
mount --bind "$base/meminfo" /proc/meminfo
guard ram
[[ ! -e $data/$old && ! -e $data/$current && -s $data/stats.db ]]
umount /proc/meminfo
write "$data/$old" 1024
write "$data/$current" 1024
# Simulate a full /tmp without requiring even a temporary marker.
write "$data/fill" 6016
guard ram
[[ ! -e $data/$old && -s $data/$current && -s $data/stats.db ]]
echo 'QUERYLOG_SPACE_OK'

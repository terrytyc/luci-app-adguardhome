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
data="$base/ram/work/data"
target="$work/data"
mkdir -p "$data" "$target" "$base/external"
for d in "$data" "$target" "$base/external"; do
	mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700 tmpfs "$d"
done
root=${TARGET_ROOT:?}
cp -a "$root/lib" "$base/lib"
mkdir "$base/modules"
cp "$root/usr/lib/ucode/fs.so" "$base/modules/"
mkdir -m 755 "$base/modules/luci"
cp "$root/usr/lib/ucode/luci/core.so" "$base/modules/luci/"
cp "$root/usr/bin/ucode" "$base/ucode"
cp luci-app-adguardhome/root/usr/share/luci-app-adguardhome/querylog.uc "$base/guard.uc"
chmod 755 "$base/lib" "$base/modules"
chmod 644 "$base/guard.uc"
# The dynamic loader and its libraries must be accessible after dropping uid.
cp -P "$root"/usr/lib/*.so* "$base/lib/"
probe() {
	setpriv --reuid=853 --regid=853 --clear-groups \
		"$base/lib/ld-musl-x86_64.so.1" --library-path "$base/lib" \
		"$base/ucode" -L "$base/modules" "$base/guard.uc" "$1" "$work" "$target" "${2:-}" "${3:-}" "${4:-}"
}
plan() {
	probe plan "$data" "${1:-online}"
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
	export AGH_QUERYLOG_DATA="$data"
	AGH_QUERYLOG_BINDING=$(probe bind) || AGH_QUERYLOG_BINDING=unverified
	export AGH_QUERYLOG_BINDING
}
config ''
current=querylog.json
old=querylog.json.1

# When already below reserve, report the actual deficit, not negative free
# space or a ucode exception trace for an expected refusal.
write "$data/new-db" 1024
write "$target/fill" 7680
if probe save "$(plan stopped)" stopped 2>"$base/space-error"; then exit 1; fi
[[ $(cat "$base/space-error") == 'Insufficient space for RAM write-back: need 1024 KiB growth, short by 1536 KiB including reserve' ]]
rm "$target/fill" "$data/new-db"

# The persistent data directory may be a separate read-only mount even
# though /etc/config can still accept a settings change.
mount -o remount,ro "$target"
[[ $(plan preview) == readonly ]]
mount -o remount,rw "$target"
[[ $(plan preview) == '' ]]

# Before a requested restart, a forecast must not remove logs or approve a
# write. Only reject growth that cannot fit even with both logs reclaimed.
(
	# A file may use a single page yet exceed the entire backing volume.
	# Preflight has to check the actual tree even on a nearly empty tmpfs.
	truncate -s 20000001 "$data/hole"
	chown 853:853 "$data/hole"
	[[ $(plan preview) == shortfall ]]
	rm "$data/hole"
	write "$data/private" 1
	chmod 000 "$data/private"
	if plan preview >/dev/null 2>&1; then exit 1; fi
	if plan stopped >/dev/null 2>&1; then exit 1; fi
	rm "$data/private"
	write "$data/new-db" 2304
	write "$target/fill" 5500
	write "$target/$old" 1024
	write "$target/$current" 256
	before=$(sha256sum "$target"/*)
	[[ $(plan preview) == shortfall ]]
	[[ $(AGH_QUERYLOG_BINDING=unverified plan preview) == shortfall ]]
	[[ $(sha256sum "$target"/*) == "$before" ]]
	write "$data/new-db" 1024
	[[ $(plan preview) == '' && $(sha256sum "$target"/*) == "$before" ]]
	# Only the coordinator's explicit obsolete ID list is exempt. An
	# unchanged sparse pair must not trigger a spurious space refusal.
	mkdir "$data/filters"
	chown 853:853 "$data/filters"
	write "$data/filters/7.txt.old" 2500
	write "$data/sparse" 2048
	truncate -s 2M "$target/sparse"
	chown 853:853 "$target/sparse"
	[[ $(plan preview) == shortfall ]]
	[[ $(AGH_OLD_IDS=7 plan preview) == '' ]]
	rm -f "$data/new-db" "$data/filters/7.txt.old" "$data/sparse" "$target/sparse" \
		"$target/$old" "$target/$current" "$target/fill"
	rmdir "$data/filters"
)
(
	# A changed DB needs a complete sibling even at unchanged size and
	# mtime. The forecast must fail before reclaiming logs or stopping.
	write "$data/stats.db" 2048
	cp -p --sparse=never "$data/stats.db" "$target/"
	write "$target/fill" 4608
	before=$(sha256sum "$target/stats.db")
	[[ $(plan preview) == '' ]]
	printf x | dd of="$data/stats.db" bs=1 seek=2097151 conv=notrunc status=none
	touch -r "$target/stats.db" "$data/stats.db"
	[[ $(plan preview) == shortfall && $(sha256sum "$target/stats.db") == "$before" ]]
	rm "$target/fill" "$target/stats.db" "$data/stats.db"
)
(
	mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700,nr_inodes=8 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	for i in {1..8}; do write "$data/db-$i" 1; done
	[[ $(plan preview) == shortfall ]]
	rm "$data/db-8"
	[[ $(plan preview) == '' ]]
	rm "$data"/db-{1..7}
)
echo 'ok - restart forecast is read-only and respects log, sparse and inode limits'

# Only a successful timed copy can return a reusable signature. Age the two
# files across the interpreter's second-resolution timestamp boundary.
timed_plan() {
	local previous=$1
	setpriv --reuid=853 --regid=853 --clear-groups \
		"$base/lib/ld-musl-x86_64.so.1" --library-path "$base/lib" \
		"$base/ucode" -L "$base/modules" "$base/guard.uc" plan "$work" "$target" "$data" online "$previous"
}
write "$data/rule.txt" 1024
cp -p "$data/rule.txt" "$target/"
sleep 2
first=$(timed_plan 0)
[[ $first == 'inodes=1:1048576 sparse 1024 .|'*'|' ]]
signature=$(cut -d'|' -f2 <<<"$first")
sleep 1
[[ $(timed_plan "$signature") == 'inodes=1:1048576 sparse 1024 .|'*'|rule.txt' ]]
[[ $(plan stopped) == 'inodes=1:1048576 sparse 1024 .' && $(plan online) == 'inodes=1:1048576 sparse 1024 .' ]]
[[ $(plan verify) == '0 .' && $(plan verify-online) == '0 .' ]]
printf x | dd of="$data/rule.txt" conv=notrunc status=none
touch -r "$target/rule.txt" "$data/rule.txt"
[[ $(timed_plan "$signature") != *'|rule.txt' ]]
sleep 2
[[ $(timed_plan "$signature") != *'|rule.txt' ]]
second=$(timed_plan 0)
sleep 1
printf y | dd of="$target/rule.txt" conv=notrunc status=none
touch -r "$data/rule.txt" "$target/rule.txt"
[[ $(timed_plan "$(cut -d'|' -f2 <<<"$second")") != *'|rule.txt' ]]
rm "$data/rule.txt" "$target/rule.txt"
echo 'ok - scheduled cache checks both files and rejects same-size restored-mtime edits'
# Only the largest 32 pairs may be remembered, with stable equal-size ties.
for dir in "$data" "$target"; do mount -o remount,size=40m "$dir"; done
rules=(rule{01..32}.txt)
for name in "${rules[@]}" big.txt; do
	if [[ $name == big.txt ]]; then write "$data/$name" 2048; else write "$data/$name" 1024; fi
	cp --sparse=never -p "$data/$name" "$target/"
done
sleep 2
first=$(timed_plan 0)
sleep 1
second=$(timed_plan "$(cut -d'|' -f2 <<<"$first")")
skipped=$(cut -d'|' -f3 <<<"$second")
[[ $skipped == 'big.txt rule01.txt '* && $skipped != *rule32.txt* && $(wc -w <<<"$skipped") == 32 ]]
for dir in "$data" "$target"; do
	rm "$dir"/rule{01..32}.txt "$dir/big.txt"
	mount -o remount,size=8m "$dir"
done
echo 'ok - cache preserves largest pairs and stable ties regardless of traversal order'

# A lower file occupies no space on the writable upper. Replacing three
# such files must pay for all three, even at unchanged size and mtime.
(
	lower="$base/lower"
	work="$base/merged"
	target="$work/data"
	mkdir "$lower" "$base/thin" "$work"
	mount -t tmpfs -o size=8m tmpfs "$lower"
	mkdir "$lower/data"
	mkdir "$lower/data/filters"
	chown 853:853 "$lower/data" "$lower/data/filters"
	for name in a.txt b.txt c.txt; do
		write "$data/$name" 1024
		cp --sparse=never -p "$data/$name" "$lower/data/"
	done
	write "$lower/data/$old" 1024
	mount -t tmpfs -o size=2560k tmpfs "$base/thin"
	mkdir "$base/thin"/{upper,work}
	mount -t overlay -o "lowerdir=$lower,upperdir=$base/thin/upper,workdir=$base/thin/work,xino=off" overlay "$work"
	trap 'umount "$work"; umount "$base/thin"; umount "$lower"' EXIT
	config ''
	sleep 2
	[[ $(plan verify) == '0 .' && $(plan verify-online) == '0 .||a.txt b.txt c.txt' ]]
	mount -o remount,size=8m "$base/thin"
	pairs=$(probe plan "$data" preview restart)
	[[ $pairs =~ ^restart:[0-9,:]+$ ]]
	[[ $(probe plan "$data" stopped "$pairs") == *'||a.txt b.txt c.txt' ]]
	cp --sparse=never -p "$data/a.txt" "$target/new"
	mv "$target/new" "$target/a.txt"
	[[ $(probe plan "$data" stopped "$pairs") == *'||b.txt c.txt' ]]
	mount -o remount,size=3584k "$base/thin"
	# rsync -tp alone can copy up a lower file, even at equal content.
	touch -d yesterday "$data"/{a,b,c}.txt
	[[ $(plan preview) == shortfall ]]
	for name in a.txt b.txt c.txt; do
		printf x | dd of="$data/$name" conv=notrunc status=none
		touch -r "$target/$name" "$data/$name"
	done
	[[ $(plan preview) == shortfall && $(plan verify) == 'inodes=3:1048576 3072 .' ]]
	if probe save "$(plan verify)" verify 2>"$base/space-error"; then exit 1; fi
	grep -q 'Insufficient space for RAM write-back' "$base/space-error"
	rm "$data"/{a,b,c}.txt
	write "$data/$old" 2048
	[[ $(probe save "$(plan verify)" verify) == '. 1' && -s "$target/$old" ]]
	rm "$data/$old"
	# On the first write to lower-only filters, both parent and child
	# need upper inodes. A single remaining inode cannot fit the write.
	mkdir "$data/filters"
	chown 853:853 "$data/filters"
	write "$data/filters/1.txt" 4
	[[ $(plan verify) == 'inodes=2 4 .' ]]
	rm "$data/filters/1.txt"
	rmdir "$data/filters"
)
echo 'ok - OverlayFS copy-up budget, byte equality and layer-aware restart cache'

# Both previous copies occupy upper blocks. One replacement fits at a
# time, and rsync releases its old sibling before receiving the next.
for xino in on off; do (
	work="$base/merged"
	target="$work/data"
	mount -t tmpfs -o size=4608k tmpfs "$base/thin"
	mkdir "$base/thin"/{upper,work}
	mount -t overlay -o "lowerdir=$base/lower,upperdir=$base/thin/upper,workdir=$base/thin/work,xino=$xino" overlay "$work"
	trap 'umount "$work"; umount "$base/thin"' EXIT
	mkdir "$target"
	chown 853:853 "$target"
	config ''
	for name in "$old" "$current"; do
		write "$target/$name" 1024
		write "$data/$name" 1024
		printf x | dd of="$data/$name" conv=notrunc status=none
	done
	[[ -z $(probe save "$(plan stopped)" stopped) && -z $(guard save) ]]
	# With no spare inode, keep the existing upper logs and skip both.
	mount -o remount,nr_inodes=32 "$base/thin"
	for ((n=0; n<32; n++)); do
		[[ $(stat -f -c %d "$target") -gt 0 ]] || break
		touch "$work/pad-$n"
	done
	[[ $(stat -f -c %d "$target") == 0 && $(probe save "$(plan stopped)" stopped) == '. 2' ]]
	rm "$work"/pad-*
	for dir in "$target" "$data"; do
		mv "$dir/$old" "$dir/stats.db"
		mv "$dir/$current" "$dir/sessions.db"
	done
	[[ -z $(plan preview) ]]
	for phase in verify verify-online; do
		budget=$(plan "$phase")
		[[ $budget == 'inodes=1:1048576 1024 .' && -z $(probe save "$budget" "$phase") ]]
	done
	rm "$data"/{stats,sessions}.db
); done
echo 'ok - OverlayFS upper rotations and databases share a single temporary allocation'

# A growing current log takes the same atomic path as a replacement.
write "$data/$current" 1025
write "$target/$current" 1024
[[ -z $(probe save "$(plan)" online) && -z $(probe save "$(plan stopped)" stopped) ]]
write "$target/$current" 1025
[[ -z $(probe save "$(plan)" online) ]]
write "$target/$current" 1026
[[ -z $(probe save "$(plan)" online) ]]
rm "$data/$current" "$target/$current"
# Exhaust a private tmpfs after a successful forecast, while receiving
# a larger rotation whose prefix does not match the saved current log.
(
	for dir in "$data" "$target"; do
		size=2
		if [[ $dir == "$data" ]]; then size=3; fi
		dd if=/dev/urandom of="$dir/$current" bs=1M count="$size" status=none
		chown 853:853 "$dir/$current"
	done
	saved=$(sha256sum "$target/$current")
	[[ -z $(probe save "$(plan)" online) ]]
	write "$target/fill" 6016
	copy_log() {
		setpriv --reuid=853 --regid=853 --clear-groups rsync -rtpc --sparse \
			--no-whole-file --fsync -- "$data/" "$target/"
	}
	if copy_log 2>"$base/log-full"; then exit 1; fi
	[[ $(sha256sum "$target/$current") == "$saved" ]]
	rm "$target/fill"
	copy_log
	cmp "$data/$current" "$target/$current"
	rm "$data/$current" "$target/$current"
)
echo 'ok - a failed growing log transfer preserves the last complete copy'
# The same sibling slot and temporary bytes serve a changed database
# and a changed rotation. Neither file may be dropped from the transfer.
(
	mount -t tmpfs -o size=8m,nr_inodes=4,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	for name in stats.db "$old"; do
		write "$data/$name" 2048
		write "$target/$name" 2048
		printf x | dd of="$data/$name" conv=notrunc status=none
	done
	for phase in stopped online; do
		budget=$(plan "$phase")
		[[ $budget == 'inodes=1:2097152 sparse 2048 .' ]]
		[[ -z $(probe save "$budget" "$phase") && -s "$target/$old" ]]
	done
	setpriv --reuid=853 --regid=853 --clear-groups rsync -rtpc --sparse \
		--no-whole-file --fsync -- "$data/" "$target/"
	for name in stats.db "$old"; do
		cmp "$data/$name" "$target/$name"
		rm "$data/$name"
	done
)
echo 'ok - database and log replacements share one temporary allocation and inode'
# A fresh ordinary file needs an inode even with plenty of free blocks.
# The extra file on disk must survive, and an unwritable destination never
# authorizes cleanup. Verify both the decision and a real copy with it.
(
	mount -t tmpfs -o size=8m,nr_inodes=4,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	for name in "$current" "$old"; do
		write "$data/$name" 128
		cp -p "$data/$name" "$target/"
	done
	write "$target/extra" 4
	write "$data/ordinary" 4
	[[ $(df -Pi "$target" | awk 'END {print $4}') = 0 ]]
	mount -o remount,ro "$target"
	if plan 2>/dev/null; then echo 'read-only backing accepted' >&2; exit 1; fi
	[[ -s "$target/$old" && -s "$target/$current" ]]
	mount -o remount,rw "$target"
	budget=$(plan)
	# The rotation is released and the verified equal current log is skipped.
	[[ $budget == 'inodes=1 4 .' && $(probe save "$budget" online) == '. 2' ]]
	[[ ! -e "$target/$old" && -s "$target/$current" ]]
	setpriv --reuid=853 --regid=853 --clear-groups rsync -rtpc --sparse \
		--fsync --exclude="/$old" --exclude="/$current" -- "$data/" "$target/"
	cmp "$data/ordinary" "$target/ordinary"
	[[ -s "$target/extra" && -s "$target/$current" && ! -e "$target/$old" ]]
	rm "$data/$current" "$data/$old" "$data/ordinary"
)
echo 'ok - exhausted backing inodes release only the rotation, read-only targets retain both'
# The two checks must share one inode budget. Both would pass separately
# with one slot left, and rsync would create the log before stats.db.
(
	mount -t tmpfs -o size=8m,nr_inodes=3,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	write "$data/$current" 4
	write "$data/stats.db" 4
	budget=$(plan)
	decision=$(probe save "$budget" online)
	[[ -z $decision ]]
	# Consume one inode between the walk and the final space check.
	write "$target/extra" 4
	[[ $(probe save "$budget" online) == '. 2' ]]
	[[ $(probe save "$(plan stopped)" stopped) == '. 2' ]]
	setpriv --reuid=853 --regid=853 --clear-groups rsync -rtpc --sparse \
		--fsync --exclude="/$old" --exclude="/$current" -- "$data/" "$target/"
	cmp "$data/stats.db" "$target/stats.db"
	[[ ! -e $target/$current && -s $data/$current && -s $target/extra ]]
	rm "$target/stats.db" "$data/stats.db"
	# Two new logs compete for that same last slot. Prefer the current log.
	write "$data/$old" 4
	[[ $(probe save "$(plan)" online) == '. 1' ]]
	rm "$data/$current" "$data/$old"
)
# Even reclaiming the only log cannot fit two new ordinary entries.
(
	mount -t tmpfs -o size=8m,nr_inodes=2,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	write "$target/$old" 4
	write "$data/stats.db" 4
	write "$data/rules.txt" 4
	if probe save "$(plan)" online 2>"$base/inode-error"; then exit 1; fi
	[[ $(cat "$base/inode-error") == 'Insufficient inodes even after skipping query logs' ]]
	[[ -s $target/$old ]]
	rm "$data/stats.db" "$data/rules.txt"
)
echo 'ok - shared inode budget prioritizes the database and avoids futile log deletion'
# A real import can exceed a small probe window. With exactly 8 free slots
# the two logs would otherwise crowd out stats.db in rsync's filename order.
(
	mount -t tmpfs -o size=8m,nr_inodes=9,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	for file in {1..6}.db stats.db "$old" "$current"; do write "$data/$file" 4; done
	for phase in online stopped; do
		[[ $(probe save "$(plan "$phase")" "$phase") == '. 1' ]]
	done
	setpriv --reuid=853 --regid=853 --clear-groups rsync -rtpc --sparse \
		--fsync --exclude="/$old" -- "$data/" "$target/"
	cmp "$data/stats.db" "$target/stats.db"
	[[ ! -e $target/$old && -s $target/$current ]]
	rm "$data/"{1..6}.db "$data/stats.db" "$data/$old" "$data/$current"
)
(
	# No configured inode ceiling is different from zero available inodes.
	mount -t tmpfs -o size=8m,nr_inodes=0,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	write "$data/stats.db" 4
	write "$target/$old" 4
	decision=$(probe save "$(plan)" online)
	[[ -z $decision && -s $target/$old ]]
	rm "$data/stats.db"
)
echo 'ok - bulk creation and unlimited inode counts use the actual filesystem budget'
# A sparse non-log pair can fit its full allocation while the new current
# log needs the last inode. The sparse fast path must still check that inode.
(
	mount -t tmpfs -o size=8m,nr_inodes=3,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	write "$target/$old" 32
	write "$data/$current" 32
	for dir in "$data" "$target"; do
		truncate -s 128K "$dir/sparse.db"
		chown 853:853 "$dir/sparse.db"
	done
	[[ $(df -Pi "$target" | awk 'END {print $4}') = 0 ]]
	budget=$(plan stopped)
	[[ $budget == 'inodes=1:0 sparse 128 .' && $(probe save "$budget" stopped) == verify-sparse ]]
	[[ $(probe save "$(plan verify)" verify) == '. 1' ]]
	[[ ! -e "$target/$old" && -s "$data/$current" ]]
	setpriv --reuid=853 --regid=853 --clear-groups cp "$data/$current" "$target/"
	rm "$data/$current" "$data/sparse.db"
)
echo 'ok - a sparse ordinary file cannot bypass inode checks for newly created logs'
# A changed sparse file with zero allocated blocks still needs an inode
# for its sibling. Check both the cheap preview and the final save.
(
	mount -t tmpfs -o size=8m,nr_inodes=2,uid=853,gid=853,mode=700 tmpfs "$target"
	trap 'umount "$target"' EXIT
	config ''
	for dir in "$data" "$target"; do
		truncate -s 128K "$dir/sparse.db"
		chown 853:853 "$dir/sparse.db"
	done
	[[ $(plan preview) == '' ]]
	printf x | dd of="$data/sparse.db" conv=notrunc status=none
	[[ $(plan preview) == shortfall ]]
	if probe save "$(plan verify)" verify 2>/dev/null; then exit 1; fi
	rm "$data/sparse.db"
)
# The apparent length of identical sparse logs should not force their
# removal. Changing a byte defeats equality even across a long NUL prefix.
for name in "$current" "$old"; do
	for dir in "$data" "$target"; do
		truncate -s 8M "$dir/$name"
		echo y >>"$dir/$name"
		chown 853:853 "$dir/$name"
	done
done
[[ $(probe save "$(plan)" online) == '. 2' && -s "$target/$old" && -s "$target/$current" ]]
printf x | dd of="$data/$old" bs=1 seek=8388608 conv=notrunc status=none
[[ $(probe save "$(plan)" online) == '. 2' && ! -e "$target/$old" && -s "$target/$current" ]]
rm "$data/$old"
[[ $(probe save "$(plan stopped)" stopped) == '. 3' && -s "$target/$current" ]]
rm "$data/$current" "$target/$current"
echo 'ok - sparse log omissions require equal contents and never outlive one transfer'
# An empty dir_path follows the actual runtime data tree. The persistent
# data directory is visible throughout, and only the backing check may
# reclaim its logs. Exercise the two filesystems under pressure separately.
(
	config ''
	record=$(probe record)
	[[ ${record%$'\n'*} == *"|$data" ]]
	export AGH_QUERYLOG_STOPPED_YAML="${record##*$'\n'}"
	for dir in "$data" "$target"; do
		write "$dir/fill" 6976
		write "$dir/$old" 512
	done
	guard stopped
	[[ ! -e "$data/$old" && -s "$target/$old" ]]
	write "$data/$old" 512
	guard backing
	[[ -s "$data/$old" && ! -e "$target/$old" ]]
	# A changed backing inode no longer matches the authorized pair.
	(
		mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700 tmpfs "$target"
		trap 'umount "$target"' EXIT
		write "$target/fill" 6976
		write "$target/$old" 512
		guard backing
		[[ -s "$target/$old" && -s "$data/$old" ]]
	)
	# Neither an unrelated persistent target nor the RAM tree itself is
	# a write-back destination, even if both are writable by the core.
	if target="$base/external" plan stopped 2>/dev/null; then exit 1; fi
	if target="$data" plan stopped 2>/dev/null; then exit 1; fi
	if AGH_QUERYLOG_DATA='' plan stopped 2>/dev/null; then exit 1; fi
	# A disk-only instance uses the same YAML but must never inherit a
	# stopped RAM cleanup request or reclaim the unrelated RAM rotation.
	(
		data="$target"
		# Force a new revision even when both fixtures run in the same
		# second. A stopped disk writer needs its own recorded YAML.
		mv "$work/AdGuardHome.yaml" "$work/ram.yaml"
		config ''
		write "$target/$old" 512
		if guard stopped 2>/dev/null; then exit 1; fi
		guard disk
		[[ -s "$target/$old" ]]
		record=$(probe record)
		export AGH_QUERYLOG_STOPPED_YAML="${record##*$'\n'}"
		guard disk
		[[ ! -e "$target/$old" ]]
	)
	[[ -s "$data/$old" ]]
	rm "$data/fill" "$data/$old" "$target/fill"
	mkdir "$data/query logs" "$target/query logs"
	chown 853:853 "$data/query logs" "$target/query logs"
	config "$data/query logs"
	record=$(probe record)
	export AGH_QUERYLOG_STOPPED_YAML="${record##*$'\n'}"
	write "$data/query logs/$old" 2048
	write "$target/query logs/$old" 64
	write "$data/ordinary" 64
	write "$target/fill" 6144
	budget=$(plan stopped)
	[[ $budget == 'inodes=1 64 query logs' && $(probe save "$budget" stopped) == 'query logs 1' ]]
	[[ ! -e "$target/query logs/$old" ]]
	mv "$data/query logs" "$data/previous"
	mkdir "$data/query logs"
	if probe save "$budget" stopped 2>/dev/null; then exit 1; fi
	rmdir "$data/query logs"
	mv "$data/previous" "$data/query logs"
	# A replaced YAML with identical bytes invalidates the original binding.
	write "$target/query logs/$old" 64
	cp "$work/AdGuardHome.yaml" "$work/new"
	mv "$work/new" "$work/AdGuardHome.yaml"
	# An unbound log is an ordinary atomic replacement, including the
	# previous file's 64 KiB allocation and one temporary inode.
	[[ $(plan stopped) == 'inodes=2 2112 /' ]]
	if probe save "$budget" stopped 2>/dev/null; then exit 1; fi
	# A writer switching to the disk data tree must block the entire save,
	# including a change between the planner and the final pressure check.
	for path in "$target" "$target/query logs"; do
		config "$path"
		[[ $AGH_QUERYLOG_BINDING == unverified ]]
		if plan online 2>/dev/null || plan stopped 2>/dev/null ||
		   probe save "$budget" stopped 2>/dev/null; then exit 1; fi
		[[ -s "$target/query logs/$old" && -s "$data/query logs/$old" ]]
	done
	rm "$data/ordinary" "$target/fill" "$data/query logs/$old" "$target/query logs/$old"
	rmdir "$data/query logs" "$target/query logs"
)
config ''
echo 'ok - independent RAM and disk pressure, config and directory identity, conflicting log paths'
# The sparse verification list is independent of the 32-entry timer cache.
# Exercise its byte limit, retaining the largest candidate even when last.
(
	names=(hole{01..33}.db)
	for dir in "$data" "$target"; do
		(cd "$dir" && truncate -s 256K "${names[@]}" && chown 853:853 "${names[@]}")
	done
	sleep 2
	[[ $(plan) == 'inodes=1:0 sparse 8448 .' && $(probe save "$(plan)" online) == verify-sparse ]]
	result=$(plan verify-online)
	[[ $result == "0 .||${names[*]}" ]]
	for dir in "$data" "$target"; do rm "$dir"/hole*.db; done
	printf -v pad '%0130d' 0
	names=()
	for i in {1..400}; do names+=("$pad-$i.db"); done
	for dir in "$data" "$target"; do
		(cd "$dir" && truncate -s 4K "${names[@]}" && truncate -s 8M big.db &&
			chown 853:853 "${names[@]}" big.db)
	done
	sleep 2
	result=$(plan verify-online)
	[[ $result == *'||big.db '* && ${#result} -lt 65536 && $result != '0 .||'* ]]
	[[ -z $(probe save "${result%%|*}" verify-online) ]]
	truncate -s 9M "$data/impossible"
	chown 853:853 "$data/impossible"
	if plan verify-online 2>"$base/insufficient"; then exit 1; fi
	[[ $(cat "$base/insufficient") == 'Insufficient space even after all eligible sparse file savings' ]]
	rm "$data/impossible"
	for dir in "$data" "$target"; do rm "$dir"/"$pad"-*.db "$dir/big.db"; done
)
echo 'ok - live sparse estimates handle 33 pairs, prioritize savings and stop futile scans'
# A byte-identical sparse target needs no allocation with checksum rsync.
# Both phases keep the full estimate until actual pressure calls for a
# second comparison. Live exclusions are scoped to just this one copy.
write "$data/stats.db" 6144
truncate -s 6M "$target/stats.db"
chown 853:853 "$target/stats.db"
# Initially allow room for a full ordinary file and one temporary log.
for name in "$current" "$old"; do
	write "$data/$name" 256
	write "$target/$name" 256
done
sleep 2
[[ $(plan) == 'inodes=1:0 sparse 6144 .' && $(plan stopped) == 'inodes=1:0 sparse 6144 .' ]]
[[ -z $(probe save "$(plan stopped)") ]]
write "$target/fill" 2048
[[ $(probe save "$(plan stopped)") == verify-sparse ]]
[[ $(probe save "$(plan)" online) == verify-sparse ]]
[[ $(plan verify-online) == '0 .||stats.db' && -z $(probe save '0 .' verify-online) ]]
[[ $(plan verify) == '0 .' && -z $(probe save "$(plan verify)") ]]
[[ -s $target/$current && -s $target/$old ]]
# A single different byte after a long NUL prefix defeats equality, even
# when the file sizes and mtimes match.
printf x | dd of="$data/stats.db" bs=1 seek=6291455 conv=notrunc status=none
touch -r "$target/stats.db" "$data/stats.db"
[[ $(plan verify) == 'inodes=1:0 6144 .' ]]
if probe save "$(plan verify)" 2>/dev/null; then echo 'changed sparse data undercounted' >&2; exit 1; fi
sleep 2
[[ $(plan verify-online) == 'inodes=1:0 6144 .' ]]
[[ -s $target/$current && -s $target/$old && -s $data/$current && -s $data/$old ]]
rm "$target/stats.db" "$target/fill" "$data/stats.db" "$target/$current" "$target/$old"
echo 'ok - equal sparse files rechecked under pressure and futile log removal avoided'
# The online preflight reclaims the least useful log first. Keep writing
# the current log and the database when that one removal is sufficient.
write "$data/$old" 1024
write "$data/$current" 1024
write "$data/stats.db" 128
write "$data/fill" 5120
online_decision=$(probe save "$(plan)" online)
[[ -z $online_decision ]]
[[ ! -e $data/$old && -s $data/$current && -s $data/stats.db ]]
# No amount of log reclamation can make up for unrelated RAM pressure.
# Do not start an optional transfer, and leave the persistent data alone.
write "$data/$current" 256
write "$data/$old" 128
write "$data/fill" 7424
if probe save "$(plan)" online 2>/dev/null; then echo 'unsafe live transfer allowed' >&2; exit 1; fi
[[ ! -e $data/$current && ! -e $data/$old && -s $data/stats.db ]]
rm "$data/fill"
echo 'ok - live copy proceeds after rotated cleanup, unresolved pressure blocks optional transfer'
write "$data/$current" 2048
write "$data/$old" 2048
write "$data/stats.db" 128
guard disk
[[ -s $data/$old && -s $data/$current ]]
write "$data/fill" 3200
# After a writer exits, even a byte-identical YAML replacement cannot
# grant deletion rights inherited from the former process.
record=$(probe record)
revision=${record##*$'\n'}
[[ ${record%$'\n'*} == "$AGH_QUERYLOG_BINDING" && -n $revision ]]
cp -p "$work/AdGuardHome.yaml" "$work/new"
mv "$work/new" "$work/AdGuardHome.yaml"
AGH_QUERYLOG_STOPPED_YAML="$revision" guard stopped
[[ -s $data/$old && -s $data/$current ]]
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
# After rotation removal 1152 KiB fits a 1024 KiB temporary and the DB.
write "$target/fill" 5504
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
	# One new DB and one temporary inode for the whole replacement rule.
	[[ $(plan) == "inodes=2:262144 $((extra + 512)) ." ]]
	case "$extra" in
		1024) [[ $(guard save) == '. 2' && -s $target/$current ]] ;;
		1536) [[ $(guard save) == '. 2' && ! -e $target/$current ]] ;;
		2048)
			if guard save 2>/dev/null; then echo 'oversize write-back accepted' >&2; exit 1; fi
			[[ -s $target/$old && -s $target/$current ]]
			rm "$target/$old" "$target/$current"
			;;
	esac
	[[ ! -e $target/$old && -s $data/$old && -s $data/$current && -s $data/stats.db ]]
done
write "$target/fill" 0
write "$data/stats.db" 128
write "$data/$old" 1024
write "$data/$current" 1024
truncate -s 128K "$target/stats.db"
[[ $(plan) == 'inodes=1:262144 640 .' ]]
write "$target/stats.db" 128
[[ $(plan) == 'inodes=1:262144 512 .' ]]
ln -s "$data/stats.db" "$data/filters/.1.txt987"
if plan 2>/dev/null; then echo 'unsafe download symlink accepted' >&2; exit 1; fi
unlink "$data/filters/.1.txt987"
chmod 0400 "$data/stats.db"
if plan 2>/dev/null; then echo 'read-only source accepted' >&2; exit 1; fi
chmod 0600 "$data/stats.db"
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
# Keep the actual bounded BusyBox guard and production ucode. Substitute
# only the target account launcher and the interpreter's library paths.
pkg=luci-app-adguardhome
export base
cat >"$base/live-probe" <<'SH'
#!/bin/sh
set -eu
shift 9
exec setpriv --reuid=853 --regid=853 --clear-groups \
	"$base/lib/ld-musl-x86_64.so.1" --library-path "$base/lib" \
	"$base/ucode" -L "$base/modules" "$base/guard.uc" "$@"
SH
chmod 0755 "$base/live-probe"
awk -v helper_dir="$pkg/scripts" -f "$pkg/scripts/expand-helpers.awk" "$pkg/root/etc/init.d/AdGuardHome" |
	awk -f "$pkg/scripts/querylog-monitor.awk" |
	sed -e '/^\. \/lib\/functions.sh$/d' -e '$d' -e 's@/usr/bin/setsid /bin/sh@/usr/bin/setsid busybox ash@g' \
		-e "s@/sbin/start-stop-daemon@$base/live-probe@g" >"$base/live"
mkdir -m 0700 "$base/runtime"
cat >>"$base/live" <<'SH'
NORMALIZER_RUNTIME_DIR="$base/runtime"
MEMORY_ACTIVE=1
MEMORY_DATA_DIR="$AGH_QUERYLOG_DATA"
QUERYLOG_RUNTIME_DATA="$AGH_QUERYLOG_DATA"
if [ "$1" = bind ]; then
	querylog_process_identity "$3" || exit 1
	signature="$(querylog_guard bind "$2")" || exit 1
	umask 077
	printf '%s|%s\n' "$QUERYLOG_PROCESS" "$signature" >"$NORMALIZER_RUNTIME_DIR/querylog-runtime"
	exit
fi
querylog_guard live "$@"
SH
unlink "$base/external/$old"
write "$base/external/fill" 6750
write "$base/external/$old" 512
guard stopped
[[ -s $base/external/$old ]]
mkdir "$base/jail"
mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700 tmpfs "$base/jail"
write "$base/jail/$old" 512
write "$base/jail/fill" 6900
unshare --mount bash -ec '
	mount --make-rprivate /
	mount --bind "$base/jail" "$base/external"
	touch "$base/ready"
	exec sleep 15
' &
jail=$!
for i in {1..100}; do [[ ! -e $base/ready ]] || break; sleep .02; done
[[ -e $base/ready && ! $base/external -ef /proc/$jail/root$base/external ]]
busybox ash "$base/live" bind "$work" "$jail"
if busybox ash "$base/live" "$work" "$jail"; then echo 'wrong mount accepted' >&2; exit 1; fi
[[ -s /proc/$jail/root$base/external/$old && -s $base/external/$old ]]
kill "$jail"
wait "$jail" || true
# Even if a pathname stays the same, replacement of the YAML between the
# two passes must invalidate the first decision.
# A writer disappearing between the root and unprivileged checks must
# not clear a paused monitor's status.
if "$base/live-probe" {1..9} live "$work" 99999999; then exit 1; else [[ $? = 3 ]]; fi
if env -u AGH_QUERYLOG_BINDING "$base/live-probe" {1..9} live "$work" "$$"; then exit 1; else [[ $? = 3 ]]; fi
proof=$("$base/live-probe" {1..9} live "$work" "$$")
[[ $proof == "$base/external|"* ]]
cp "$work/AdGuardHome.yaml" "$work/new"
mv "$work/new" "$work/AdGuardHome.yaml"
if "$base/live-probe" {1..9} live "$work" "$$" "$proof" 2>/dev/null; then exit 1; fi
[[ -s $base/external/$old ]]
if busybox ash "$base/live" "$work" "$$"; then echo 'old process accepted' >&2; exit 1; fi
busybox ash "$base/live" bind "$work" "$$"
busybox ash "$base/live" "$work" "$$"
[[ ! -e $base/external/$old && -s $base/external/$current ]]
echo 'ok - live recovery compares the final directory inside the process root and rechecks the YAML'
for malformed in \
	$'# note\rquerylog:\n  dir_path: ""\nquerylog:\n  dir_path: ' \
	$'querylog:\n  "dir\\u005fpath": ""\n  dir_path: ' \
	$'querylog:\n  <<: {dir_path: ""}\n  dir_path: ' \
	$'querylog:\n  nested:\n    dir_path: ' \
	$'querylog:\n  dir_path: ""\n  dir_path: ' \
	$'querylog:\n  enabled: true\nquerylog:\n  dir_path: ' \
	$'querylog:\n  "dir_path": ""\n  dir_path: '; do
	printf '%s%s\n' "$malformed" "$base/external" >"$work/AdGuardHome.yaml"
	write "$base/external/$old" 512
	if busybox ash "$base/live" "$work" "$$"; then exit 1; else [[ $? = 3 ]]; fi
	[[ -s $base/external/$old ]]
done
# A non-LF separator may cross a chunk boundary inside a long comment.
for separator in $'\xc2\x85' $'\xe2\x80\xa8' $'\xe2\x80\xa9'; do
	printf '#%8190s%squerylog:\n  dir_path: ""\nquerylog:\n  dir_path: "%s"\n' \
		' ' "$separator" "$base/external" >"$work/AdGuardHome.yaml"
	if busybox ash "$base/live" "$work" "$$"; then exit 1; else [[ $? = 3 ]]; fi
	[[ -s $base/external/$old ]]
done
for sample in comments blanks rules boundary long; do
	{
		case "$sample" in
			comments) awk 'BEGIN { for (i=0;i<260000;i++) print "#" }' ;;
			blanks) awk 'BEGIN { for (i=0;i<523900;i++) print "" }' ;;
			rules) awk 'BEGIN { print "user_rules:"; for (i=0;i<82000;i++) print "  - a" }' ;;
			boundary) printf '#%8187s\n' ' ' ;;
			long) printf 'user_rules:\n  - %250000s\n#%250000s\n' ' ' ' ' ;;
		esac
		printf 'querylog:\r\n  dir_path: "%s"' "$base/external"
	} >"$work/AdGuardHome.yaml"
	write "$base/external/$old" 512
	busybox ash "$base/live" "$work" "$$"
	[[ ! -e $base/external/$old && -s $base/external/$current ]]
done
# A split dir_path must still be parsed after the complete section header.
printf '#%8175s\nquerylog:\n  dir_path: "%s"\n' ' ' "$base/external" >"$work/AdGuardHome.yaml"
write "$base/external/$old" 512
busybox ash "$base/live" "$work" "$$"
[[ ! -e $base/external/$old && -s $base/external/$current ]]
echo 'ok - bounded dense YAML, split keys, CRLF, duplicate and nested query log keys'
# A pending SSH edit must not authorize cleanup in a different directory.
mkdir "$base/external/query logs"
chown 853:853 "$base/external/query logs"
write "$base/external/query logs/$old" 512
printf 'querylog:\n  dir_path: %s/query logs\n' "$base/external" >"$work/AdGuardHome.yaml"
if busybox ash "$base/live" "$work" "$$"; then exit 1; else [[ $? = 3 ]]; fi
[[ -s "$base/external/query logs/$old" ]]
config "$base/external"
write "$base/external/fill" 0
busybox ash "$base/live" "$work" "$$"
[[ -s "$base/external/query logs/$old" ]]
config "$base/external/query logs"
busybox ash "$base/live" bind "$work" "$$"
write "$base/external/fill" 6750
printf 'querylog:\n  dir_path: %s/query logs\n' "$base/external" >"$work/AdGuardHome.yaml"
busybox ash "$base/live" "$work" "$$"
[[ ! -e "$base/external/query logs/$old" && -s $base/external/$current ]]
echo 'ok - pending log directory edits retained until verified reload, including paths with spaces'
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
# A second private tmpfs lets us exhaust inodes without touching the host
# /tmp. Pin the loader and fixtures by cwd before overlaying the pathname.
(
	cd "$base"
	mount -t tmpfs -o mode=1777,size=8m,nr_inodes=48 tmpfs /tmp
	mkdir "$base"
	mount --no-canonicalize --bind . "$base"
	work=/tmp/agh-inode
	data="$work/data"
	mkdir -p "$data" /tmp/other /tmp/fill
	chown 853:853 "$data"
	mount -t tmpfs -o size=8m,uid=853,gid=853,mode=700 tmpfs /tmp/other
	write "$data/$old" 32
	write "$data/$current" 32
	write "/tmp/other/$old" 32
	config ''
	busybox ash "$base/live" bind "$work" "$$"
	# Permission failures are not evidence of inode pressure.
	chmod 0755 /tmp
	busybox ash "$base/live" "$work" "$$" 2>/dev/null
	[[ -s $data/$old && -s $data/$current ]]
	chmod 1777 /tmp
	for i in {1..60}; do touch "/tmp/fill/$i" 2>/dev/null || break; done
	[[ ! -e /tmp/fill/60 ]]
	config /tmp/other
	busybox ash "$base/live" bind "$work" "$$"
	busybox ash "$base/live" "$work" "$$"
	[[ -s /tmp/other/$old ]]
	config ''
	busybox ash "$base/live" bind "$work" "$$"
	busybox ash "$base/live" "$work" "$$"
	[[ ! -e $data/$old && -s $data/$current ]]
	touch /tmp/fill/recovered
)
echo 'ok - verified inode pressure only releases logs on the affected tmpfs, rotated first'
echo 'QUERYLOG_SPACE_OK'

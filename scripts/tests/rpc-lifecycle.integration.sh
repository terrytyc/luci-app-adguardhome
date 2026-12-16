#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Full-only native RPC check. No installed services or previous fixture required.
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
runtime=${TARGET_ROOT:-${ADGUARDHOME_TEST_UCI_ROOT:-${SDK:-/root/sdk-x86-64}/staging_dir/target-x86_64_musl/root-x86}}
busybox=${STATIC_BUSYBOX:-$(command -v busybox || true)}
[[ $(id -u) == 0 && -x $runtime/usr/bin/ucode && -x $busybox ]] || {
	printf 'Native RPC integration requires root, TARGET_ROOT and STATIC_BUSYBOX\n' >&2
	exit 1
}
temporary=$(mktemp -d /tmp/adguardhome-rpc-lifecycle.XXXXXX)
trap 'rm -rf -- "$temporary"' EXIT
root=$temporary/root
mkdir -p "$root"/{bin,sbin,dev,proc,tmp/.uci,var/run,lib,usr/bin,usr/lib/ucode,etc/config,etc/init.d,mnt/adguardhome}
# Copy shared libraries, not the SDK's kernel modules or other rootfs contents.
cp -P "$runtime/lib"/*.so* "$root/lib/"
cp -P "$runtime/usr/lib"/*.so* "$root/usr/lib/"
for module in fs digest ubus uci uloop; do
	cp "$runtime/usr/lib/ucode/$module.so" "$root/usr/lib/ucode/"
done
cp "$runtime/usr/bin/ucode" "$root/usr/bin/ucode"
cp "$busybox" "$root/bin/busybox"
chmod 0755 "$root/bin/busybox"
chroot "$root" /bin/busybox --install -s /bin
ln -s /bin/busybox "$root/usr/bin/setsid"
mknod "$root/dev/null" c 1 3
mknod "$root/dev/urandom" c 1 9
printf 'root:x:0:0:root:/root:/bin/sh\n' > "$root/etc/passwd"
printf 'root:x:0:\n' > "$root/etc/group"
cp "$repo/luci-app-adguardhome/root/usr/share/rpcd/ucode/luci.adguardhome" "$root/tmp/rpc.uc"
cp "$repo/scripts/tests/rpc-lifecycle.uc" "$root/tmp/probe.uc"
cp "$repo/luci-app-adguardhome/root/usr/share/luci-app-adguardhome/default.yaml" "$root/mnt/adguardhome/AdGuardHome.yaml"
cat > "$root/etc/config/adguardhome" <<'UCI'
config adguardhome 'config'
	option enabled '0'
	option work_dir '/mnt/adguardhome'
	option config_file '/mnt/adguardhome/AdGuardHome.yaml'
	option verbose '0'
config adguardhome 'luci'
	option redirect 'none'
	option run_from_memory '0'
	option memory_writeback_interval '0'
UCI
# Only the service worker is substituted. The complete RPC module owns real
# UCI reads, native child callbacks, staging, lock descriptors and job records.
cat > "$root/etc/init.d/AdGuardHome" <<'SH'
#!/bin/sh
set -eu
mode=$(cat /tmp/worker-mode)
stage=
case "$1" in
	settings_update)
		kind=settings
		[ "$#" = 13 ]
		expected=$8; token=$9; shift 9; candidate=$1; lock=$2
		case "$3" in 0|1) ;; *) exit 1 ;; esac
		printf '%s\n' "$3" >/tmp/worker-force
		printf '%s\n' "$4" >/tmp/worker-sync
		;;
	yaml_update_job) kind=yaml; expected=$2; candidate=$3; stage=$4; descriptor=$5; lock=$6; token=$7
		test -r "/proc/self/fd/$descriptor" ;;
	*) exit 1 ;;
esac
test -r "/proc/self/fd/$lock"
grep -Fqx "pending:$expected:$candidate:$kind" "/var/run/luci-app-adguardhome-yaml/$token"
wait_for_release() {
	remaining=500
	while [ ! -e "$1" ] && [ "$remaining" -gt 0 ]; do
		sleep 0.01
		remaining=$((remaining - 1))
	done
	test -e "$1"
}
[ "$mode" != handoff ] || wait_for_release /tmp/release-pending
[ "$mode" != exit ] || exit 0
if [ "$mode" = failure ]; then
	result="failure:$expected:$candidate"
elif [ "$mode" = capacity ] || [ "$mode" = resumed ] || [ "$mode" = readonly ]; then
	result="failure:$expected:$candidate:$mode"
elif [ "$mode" = mismatch ] || [ "$mode" = mismatch-full ]; then
	result="success:$expected:0:$candidate:$expected"
elif [ "$mode" = missing ]; then
	rm "/var/run/luci-app-adguardhome-yaml/$token"
	exit 0
elif [ "$mode" = truncated ]; then
	result="success:"
elif [ "$mode" = normalized ]; then
	result="success:$expected:0:$expected:$candidate"
else
	[ -z "$stage" ] || cp "/proc/self/fd/$descriptor" /mnt/adguardhome/AdGuardHome.yaml
	result="success:$candidate:0:$expected:$candidate"
fi
umask 077
temporary="/var/run/luci-app-adguardhome-yaml/.$token.Work01"
printf '%s:%s\n' "$result" "$kind" > "$temporary"
mv "$temporary" "/var/run/luci-app-adguardhome-yaml/$token"
if [ "$mode" = mismatch-full ]; then
	# Exhaust only the tiny private tmpfs after publishing a wrong success.
	i=0
	while [ "$i" -lt 64 ] && touch "/var/run/fill$i" 2>/dev/null; do
		i=$((i + 1))
	done
	[ "$i" -lt 64 ] && echo "$i" >/tmp/inodes-used
fi
if [ "$mode" = handoff ]; then
	wait_for_release /tmp/release-worker
fi
SH
chmod 0755 "$root/etc/init.d/AdGuardHome"
# Count the actual reader processes without starting a sampling subprocess.
# A stalled read must also terminate its descendants in the private group.
cat > "$root/sbin/logread" <<'SH'
#!/bin/sh
count=0
for file in /proc/[0-9]*/stat; do
	read -r pid comm state rest < "$file" || continue
	[ "$state" = Z ] || count=$((count + 1))
done
echo "$count" >>/tmp/readers
if [ -e /tmp/stall ]; then
	sleep 30 &
	echo "$$ $!" > /tmp/stalled
	wait
fi
if [ -e /tmp/large ]; then
	exec awk 'BEGIN {
		for (i = 1; i <= 500; i++) {
			printf "AdGuardHome[1]: %03d %01000d 核心\n", i, 1
			printf "AdGuardHome: %03d %01000d 插件\n", i, 1
		}
	}'
fi
echo 'AdGuardHome[1]: core'
echo 'AdGuardHome: plugin'
SH
chmod 0755 "$root/sbin/logread"
# A private PID namespace also terminates the worker if a test assertion fails.
# The root bind makes its actual filesystem visible to RPC mount validation.
unshare --mount --pid --fork --kill-child bash -c '
	set -eu
	root=$1
	mount --make-rprivate /
	mount --bind "$root" "$root"
	mount -t tmpfs -o size=2m,nr_inodes=32 tmpfs "$root/var/run"
	mount -t proc proc "$root/proc"
	exec chroot "$root" /usr/bin/ucode /tmp/probe.uc
' rpc-lifecycle "$root"

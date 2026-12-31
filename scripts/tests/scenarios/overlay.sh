#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced in a private OpenWrt root with xino off or on.
service=/etc/init.d/AdGuardHome
scanner=/usr/share/luci-app-adguardhome/ram-runtime.uc
wd=/etc/AdGuardHome
disk=$wd/data
live=/tmp/luci-app-adguardhome-memory/work/data

ucode -e '
	let fs = require("fs");
	function dev(path) {
		let d = fs.stat(path).dev;
		return d.major + ":" + d.minor;
	}
	let wd = "/etc/AdGuardHome";
	let splitdev = getenv("AGH_OVERLAY_XINO") != "on";
	exit((splitdev && (dev(wd) == dev(wd + "/AdGuardHome.yaml") ||
	     dev(wd) == dev(wd + "/data/lower.txt"))) ||
	     fs.stat("/root/.luci-app-adguardhome").nlink != 1 ? 1 : 0);
' || fail 'OverlayFS fixture lacks distinct device numbers or a merged directory'

reject_tree() {
	if ucode "$scanner" official "$wd" || ucode "$scanner" size "$disk" 4 ||
	   ucode "$scanner" writable "$disk"; then
		fail "OverlayFS accepted $1"
	fi
}

echo upper >"$disk/upper.txt"
chown 853:853 "$disk/upper.txt"
ucode "$scanner" official "$wd" && ucode "$scanner" size "$disk" 4 >/dev/null &&
	ucode "$scanner" writable "$disk" || fail 'Mixed layers rejected'
ln "$disk/upper.txt" "$disk/link"
reject_tree hardlink
rm "$disk/link"
ln -s upper.txt "$disk/link"
reject_tree symlink
rm "$disk/link"
mv /test/fifo "$disk/fifo"
reject_tree fifo
rm "$disk/fifo"
chmod 0400 "$disk/upper.txt"
if ucode "$scanner" writable "$disk"; then
	fail 'OverlayFS accepted a read-only file for write-back'
fi
chmod 0600 "$disk/upper.txt"
mount -o bind "$disk/upper.txt" "$disk/lower.txt"
reject_tree file-bind
umount "$disk/lower.txt"
mount -o bind "$disk" "$disk"
reject_tree data-bind
umount "$disk"
mount -o bind "$wd" "$wd"
ucode "$scanner" official "$wd" || fail 'Dedicated workdir mount rejected'
umount "$wd"
echo 'ok - mixed layer devices allowed, links and nested mounts rejected'

check_mode() {
	"$service" install_check && check_storage_mode "$1" &&
		uci -q get 'dhcp.@dnsmasq[0].server' | grep -Fq '127.0.0.1#53335' &&
		nslookup localhost. 127.0.0.1:5053 >/dev/null &&
		nslookup localhost. 127.0.0.1:53335 >/dev/null || fail "OverlayFS $2"
}

uci set 'dhcp.@dnsmasq[0].port=5053'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.run_from_memory=0
uci set aghmanager.luci.redirect=dnsmasq-upstream
uci commit aghmanager
"$service" start
check_mode 0 'disk start'
[ -s "$disk/stats.db" ] && [ ! -e "$live" ] || fail 'Missing disk database'
"$service" restart
check_mode 0 'disk restart'
echo 'ok - OverlayFS local start, restart and DNS'

uci set aghmanager.luci.run_from_memory=1
uci commit aghmanager
"$service" restart
check_mode 1 'RAM start'
ubus call luci.adguardhome get_overview | jsonfilter -e '@.status.memory_active' |
	grep -qx true || fail 'LuCI did not recognize the active RAM directory'
[ "$(cat "$live/lower.txt")" = lower ] || fail 'Lost lower layer data'
echo checkpoint >"$live/upper.txt"
"$service" memory_writeback
[ "$(cat "$disk/upper.txt")" = checkpoint ] || fail 'OverlayFS write-back'
rm "$live/upper.txt"
uci set aghmanager.luci.run_from_memory=0
uci commit aghmanager
"$service" restart
check_mode 0 'return to disk'
[ ! -e "$disk/upper.txt" ] && [ "$(cat "$disk/lower.txt")" = lower ] ||
	fail 'OverlayFS prune'
"$service" stop
echo 'ok - OverlayFS RAM load, write-back, prune and return to disk'

# A 4 MiB core fits twice separately on a 15 MiB upper with an 8 MiB
# reserve, but the snapshot and its staged sibling must fit together.
mkdir -p /test/lower/bin /test/lower/snapshot /test/lower/wd/data /test/thin /test/merged
dd if=/dev/zero of=/test/lower/bin/AdGuardHome bs=1 seek=4194303 count=1 2>/dev/null
mount -t tmpfs -o size=15m tmpfs /test/thin
mkdir /test/thin/upper /test/thin/work
mount -t overlay -o lowerdir=/test/lower,upperdir=/test/thin/upper,workdir=/test/thin/work,xino=off overlay /test/merged
mount -o bind /test/merged/bin /usr/libexec/agh-manager
mount -o bind /test/merged/snapshot /etc/luci-app-adguardhome-core
space_check() {
	ucode /usr/share/luci-app-adguardhome/core-snapshot.uc space /test/merged/wd/data /test/merged/wd install
}
if space_check; then
	fail 'OverlayFS budget spent the same free space twice'
fi
mount -t tmpfs -o remount,size=18m tmpfs /test/thin
space_check || fail 'Sufficient OverlayFS space refused'
echo 'ok - OverlayFS core staging shares its snapshot capacity'

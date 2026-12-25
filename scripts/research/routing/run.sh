#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Offline fixture. No downloads or host service changes.
set -euo pipefail
case "$#:${3-}" in
    2:) fixture=probe.py ;;
    3:--timing) fixture=timing.py ;;
    3:--lan) fixture=lan.py ;;
    3:--sets) fixture=sets.py ;;
    3:--fake) fixture=fake.py ;;
    4:--core) fixture=core.py ;;
    *) echo "usage: bash $0 TEST_RUNTIME ASSET_DIR [--timing|--lan|--sets|--fake|--core DNSMASQ_TAR_XZ]" >&2; exit 2 ;;
esac
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d /tmp/agh-routing.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -- "$1/rootfs.tar.gz" "$1/apk/sbin/apk.static" "$here/SHA256SUMS" "$work/"
# Keep the archived 3.0.12 pin for the original experiments. Accept the
# verified Alpine 3.0.15 binary supplied by the current test runtime too.
apk_digest=4401f6f7e2bfdd2dbe991231a93dfd78c6ef77658bb9ed0e77b1147deeadadad
if [[ $(sha256sum "$work/apk.static") == "$apk_digest  $work/apk.static" ]]; then
    sed -i "/  apk[.]static$/c\\$apk_digest  apk.static" "$work/SHA256SUMS"
fi
if [[ $fixture == sets.py ]]; then
    cat "$here/SHA256SUMS.sets" >>"$work/SHA256SUMS"
    cp -- "$here"/{sets.py,sets.sh} "$work/"
elif [[ $fixture == fake.py ]]; then
    cp -- "$here"/{fake.py,fake.sh} "$work/"
fi
while read -r _ file; do
    [[ $file == rootfs.tar.gz || $file == apk.static ]] && continue
    cp -- "$2/$file" "$work/"
done < "$work/SHA256SUMS"
cp -- "$here"/{generate.sh,probe.py,timing.py} "$work/"
if [[ $fixture == lan.py || $fixture == sets.py || $fixture == fake.py ]]; then
    cp -- "$here"/{lan.py,lan.sh,lan.yaml} "$work/"
elif [[ $fixture == core.py ]]; then
    cp -- "$here"/../core-path/{core.py,bridge.py} "$here/../client-ip/fixture.yaml" "$work/"
    for diff in selective.patch reload.patch; do
        tr -d '\r' <"$here/../ingress/$diff" >"$work/$diff"
    done
    cp -- "$4" "$work/dnsmasq-2.91.tar.xz"
    echo 'f622682848b33677adb2b6ad08264618a2ae0a01da486a93fd8cd91186b3d153  dnsmasq-2.91.tar.xz' >>"$work/SHA256SUMS"
fi
if [[ -f $work/lan.sh || $fixture == core.py ]]; then
    if [[ -d $1/vendor ]]; then
        cp -- "$1/vendor"/adguardhome-*.apk "$work/adguardhome.apk"
    else
        cp -- "$1/adguardhome.apk" "$work/"
    fi
    # Historical experiments accept only the reviewed 1.0.1-r2 and 1.0.3-r1 builds.
    digest=$(sha256sum "$work/adguardhome.apk")
    case ${digest%% *} in
        f4460bec8a90903465838a2297290dfe3b05b975240e0c336f2d6fa4158da6e2|\
        f8e6d629a835f7d779b5834f49d30829fbc945f1cf2e365d13bd6a7c3eb2a78e|\
        9dd013481881ef01a4344c5bdf8dcfeafc964fa57adb627a2b564995e736266d|\
        9243923ab696867675683390d263fc5c3c0fa4c8c935d3ea3f0ed5466b10cab1) ;;
        *) echo "unexpected test adguardhome.apk" >&2; exit 1 ;;
    esac
    printf '%s  adguardhome.apk\n' "${digest%% *}" >>"$work/SHA256SUMS"
fi
cd "$work"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C \
    timeout -k 3s 90s unshare --user --map-root-user --net --mount --pid --fork --kill-child bash -eu -s "$fixture" <<'LAB'
mount --make-rprivate /
sha256sum --check --status SHA256SUMS
mkdir root
tar --no-same-owner -xzf rootfs.tar.gz -C root
# All unsigned packages are pinned by SHA256SUMS.
if [[ $1 == sets.py ]]; then
    # Replace only the executable in the private root, not the init files.
    mkdir full
    mv -- dnsmasq-full-*.apk full/dnsmasq.apk
    ./apk.static extract --allow-untrusted --destination "$PWD/full" full/dnsmasq.apk >/dev/null
    cp full/usr/sbin/dnsmasq root/usr/sbin/dnsmasq
    cp sets.sh root/tmp/
fi
./apk.static extract --allow-untrusted --destination "$PWD/root" ./*.apk >/dev/null
for suffix in '' 2; do
    name=passwall$suffix
    mkdir "pw$suffix"
    tar --no-same-owner -xzf "pw$suffix.tar.gz" --strip-components=1 -C "pw$suffix"
    src="pw$suffix/luci-app-$name"
    cp -R "$src/root/usr/share/$name" root/usr/share/
    cp -R "$src/luasrc/$name" root/usr/lib/lua/luci/
done
mount -t proc proc root/proc
mount -t tmpfs tmpfs root/dev
for f in null zero random urandom; do
    touch "root/dev/$f"
    mount --bind "/dev/$f" "root/dev/$f"
done
chroot root /bin/busybox ip link set lo up
chroot root /bin/busybox mkdir -p /var/run/ubus
chroot root /sbin/ubusd &
for n in {1..100}; do
    chroot root /bin/ubus list >/dev/null 2>&1 && break
    sleep .03
done
chroot root /sbin/rpcd &
for n in {1..100}; do
    if chroot root /bin/ubus list uci 2>/dev/null | grep -qx uci; then break; fi
    sleep .03
done
chroot root /bin/ubus list uci | grep -qx uci
cp generate.sh root/tmp/
touch root/tmp/.agh-routing-fixture
# Local SOCKS endpoint for the synthetic default proxy node.
cat >root/tmp/socks.json <<'JSON'
{"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":1080,"protocol":"socks","settings":{"auth":"noauth","udp":true,"ip":"127.0.0.1"}}],"outbounds":[{"protocol":"freedom"}]}
JSON
if [[ $1 != fake.py ]]; then
    chroot root /usr/bin/xray run -c /tmp/socks.json >socks.log &
fi
if [[ -f lan.sh ]]; then
    bash -eu lan.sh "$1"
else
    python3 -B "$1"
fi
LAB

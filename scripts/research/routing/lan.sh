#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Only called after the parent harness has created all four namespaces.
set -eu
[[ -f root/tmp/.agh-routing-fixture && -f root/proc/1/status ]]
[[ $(awk '/^Pid:/ { print $2 }' root/proc/1/status) == 1 ]]
[[ $(busybox ip link show | grep -c '^[0-9]') == 1 ]]
busybox ip link add lan0 type veth
unshare --net sleep 85 &
peer=$!
for i in {1..100}; do
    peer_net=$(readlink "root/proc/$peer/ns/net" || true)
    [[ -n "$peer_net" && "$peer_net" != "$(readlink root/proc/self/ns/net)" ]] && break
    sleep .01
done
[[ -n "$peer_net" && "$peer_net" != "$(readlink root/proc/self/ns/net)" ]]
busybox ip link set veth0 netns "$peer"
busybox ip link set lan0 up
# Extra addresses expose redirects that select an arbitrary LAN address.
busybox ip addr add 192.0.2.254/24 dev lan0
busybox ip addr add 192.0.2.1/24 dev lan0
busybox ip -6 addr add 2001:db8::1/64 dev lan0
busybox ip -6 addr add 2001:db8::254/64 dev lan0
client() { nsenter --net="root/proc/$peer/ns/net" busybox ip "$@"; }
client link set lo up
client link set veth0 up
client addr add 192.0.2.11/24 dev veth0
client addr add 192.0.2.12/24 dev veth0
client addr add 192.0.2.43/24 dev veth0
client -6 addr add 2001:db8::12/64 dev veth0
sleep 2
case ${1:-lan.py} in
    fake.py) . ./fake.sh ;;
    sets.py) python3 -B sets.py "$peer" ;;
    lan.py)
        chroot root /bin/sh /tmp/generate.sh direct
        python3 -B lan.py "$peer"
        ;;
    *) exit 2 ;;
esac

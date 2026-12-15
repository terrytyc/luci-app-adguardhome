#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Only run inside the private LAN fixture, after the Python namespace checks.
set -eu
[ -f /tmp/.agh-routing-fixture ] && [ -f /tmp/sets.sh ] || exit 1
ip link show dev lan0 >/dev/null
[ "$(ip link show | grep -c '^[0-9]')" = 2 ] || exit 1

# Use just the pinned release's set definitions, not the router lifecycle.
for name in passwall passwall2; do
    sed -n '/^gen_nftset()/,/^}/p' "/usr/share/$name/nftables.sh" >/tmp/gen-sets.sh
    . /tmp/gen-sets.sh
    NFTABLE_NAME="inet $name"
    nft add table inet "$name"
    for family in 4 6; do
        suffix=""
        if [ "$family" = 6 ]; then suffix=6; fi
        kind="ipv${family}_addr"
        if [ "$name" = passwall ]; then
            for setname in psw_black psw_white psw_shunt psw_chn; do
                gen_nftset "$setname$suffix" "$kind" 2d
            done
            gen_nftset "psw_vps$suffix" "$kind" 0
        else
            gen_nftset "psw2_vps$suffix" "$kind" 0 -1
            gen_nftset "psw2_split_white$suffix" "$kind" 0 0
        fi
    done
done

# Render the optional PassWall2 direct resolver without starting the full app.
sed -n '/^run_ipset_dnsmasq()/,/^}/p' /usr/share/passwall2/app.sh >/tmp/gen-direct.sh
. /tmp/gen-direct.sh
eval_set_val() {
    listen_port=15331
    server_dns='127.0.0.1#15353'
    nftset='4#inet#passwall2#psw2_split_white,6#inet#passwall2#psw2_split_white6'
    config_file=/tmp/passwall2/direct.conf
    ipset=''
}
ln_run() { :; }
first_type() { echo dnsmasq; }
run_ipset_dnsmasq

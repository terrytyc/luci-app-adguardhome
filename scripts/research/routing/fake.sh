#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Sourced by lan.sh in the private router and peer network namespaces.
set -eu
declare -F client >/dev/null
[[ -f root/tmp/.agh-routing-fixture && -n ${peer:-} ]]
chroot root /bin/sh /tmp/generate.sh fake
client route add 198.18.0.0/16 via 192.0.2.1
client -6 route add 2001:2::/48 via 2001:db8::1
python3 -B fake.py "$peer"

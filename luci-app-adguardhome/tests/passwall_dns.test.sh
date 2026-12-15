#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
worker="$here/../root/usr/share/luci-app-adguardhome/passwall.sh"
box="$(mktemp -d /tmp/agh-passwall-XXXXXX)"
trap 'rm -rf "$box"' EXIT HUP INT TERM
export box
mkdir -p "$box/etc/init.d" "$box/var/lock"
: >"$box/var/lock/AdGuardHome-integration.lock"

# Run the complete worker, with no host UCI, service or lock interactions.
cat >"$box/worker" <<'MOCK'
flock() { :; }
logger() { printf '%s\n' "$*" >>"$box/log"; }
sleep() {
	if [ -f "$box/busy" ] && [ "$1" -gt 0 ]; then mv "$box/busy" "$box/retried"; fi
	if [ "$1" = 5 ]; then rm -f "$box/removing"; fi
}
uci() {
	[ "$1" != -q ] || shift
	case "$1:${2:-}" in
		changes:*)
			case "$scenario:$2" in
				pending:dhcp|pending_pw:passwall|pending_pw:passwall2) echo "$2.pending=1" ;;
			esac ;;
		get:*.enabled) if [ "$scenario" = disabled ]; then echo 0; else echo 1; fi ;;
		get:passwall.*.direct_dns_mode|get:passwall2.*.direct_dns_protocol)
			[ "$scenario" = manual ] || return 1
			echo udp ;;
		get:*.dns_shunt) if [ "$scenario" = smartdns ]; then echo smartdns; else echo dnsmasq; fi ;;
		get:*.luci_adguardhome_owner)
			if [ "$scenario" = replaced ]; then echo other; elif [ -n "$target_port" ]; then echo token; fi ;;
		get:/etc/config/adguardhome.luci.managed_dnsmasq_owner) [ -n "$target_port" ] && echo token ;;
		get:/etc/config/adguardhome.luci.managed_dnsmasq_upstream) [ -n "$target_port" ] && echo "$target_port" ;;
		*) return 1 ;;
	esac
}
MOCK
sed -e "s|/tmp/etc/|$box/tmp/etc/|g" -e "s|/etc/init.d/|$box/etc/init.d/|g" \
	-e "s|/var/run/luci-app-adguardhome-yaml/|$box/|g" \
	-e "s|/var/run/luci-app-adguardhome/|$box/|g" \
	-e "s|/var/lock/|$box/var/lock/|g" -e 's|/usr/bin/flock|flock|g' "$worker" >>"$box/worker"

cat >"$box/service" <<'MOCK'
#!/bin/sh
# A busy PassWall may report success without updating its cached endpoint.
if [ "$scenario" = busy ] && [ ! -e "$box/retried" ]; then
	: >"$box/busy"
	exit 0
fi
echo "${0##*/} $1" >>"$box/events"
[ ! -e "$box/removing" ] || exit 1
if [ "$scenario" = missing ]; then rm "$box/tmp/etc/${0##*/}/var"; exit 0; fi
cp "$box/fresh" "$box/tmp/etc/${0##*/}/var"
MOCK
chmod 0755 "$box/service"

cache() {
	case "$app" in
		passwall) printf "ENABLED_DEFAULT_ACL='1'\nLOCAL_DNS='%s'\n" "$1" ;;
		passwall2) printf 'ENABLED_DEFAULT_ACL="1"\nDIRECT_DNS="%s"\n' "$1" ;;
	esac
	echo ': >"$box/evaluated"'
}

check() {
	export scenario="$1" target_port="$3"
	if [ "$scenario" = immediate_stop ]; then target_port=""; fi
	: >"$box/events"
	: >"$box/log"
	cache "$4" >"$box/tmp/etc/$app/var"
	if [ "$scenario" = acl ]; then sed -i '/ENABLED_DEFAULT_ACL/d' "$box/tmp/etc/$app/var"; fi
	if [ -n "$target_port" ]; then cache "127.0.0.1#$target_port"; else cache "$isp"; fi >"$box/fresh"
	busybox ash "$box/worker" "$2" "$3"
	[ ! -e "$box/evaluated" ] || { echo 'PassWall cache executed as code' >&2; exit 1; }
	[ "$(cat "$box/events")" = "${5:+$app restart}" ] || {
		echo "Unexpected $app calls for $scenario: $(cat "$box/events")" >&2
		exit 1
	}
	case "$scenario" in
		pending|pending_pw|missing) grep -q 'automatic refresh failed' "$box/log" ;;
		*) if grep -q 'automatic refresh failed' "$box/log"; then exit 1; fi ;;
	esac
}

isp=192.0.2.10#53
agh=127.0.0.1#53335
for app in passwall passwall2; do
	mkdir -p "$box/tmp/etc/$app"
	ln -s "$box/service" "$box/etc/init.d/$app"
	check start '' 53335 "$isp" restart
	check stop 53335 '' "$agh" restart
	check port_change 53335 53336 "$agh" restart
	check unchanged 53335 53335 "$agh"
	check heal 53335 53335 "$isp" restart
	check immediate_stop 53335 53336 "$agh" restart
	check matched '' 53335 "$agh"
	check unrelated 53335 '' "$isp"
	check disabled '' 53335 "$isp"
	check manual '' 53335 "$isp"
	check pending '' 53335 "$isp"
	check pending_pw 53335 '' "$agh"
	check acl 53335 '' "$agh"
	check replaced '' 53335 "$isp"
	check replaced 53335 '' "$agh"
	check missing 53335 '' "$agh" restart
	if [ "$app" = passwall ]; then check smartdns '' 53335 "$isp"; fi
	: >"$box/removing"
	check upgrading '' 53335 "$isp" restart
	[ ! -e "$box/removing" ]
	check busy '' 53335 "$isp" restart
	[ -e "$box/retried" ] || { echo "No delayed retry for $app" >&2; exit 1; }
	rm "$box/retried" "$box/etc/init.d/$app"
done
echo 'ok - PassWall automatic DNS refresh, ownership, pending settings and retry limits'

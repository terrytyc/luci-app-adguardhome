#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu

here="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
worker="$here/../root/usr/share/luci-app-adguardhome/passwall.sh"
box="$(mktemp -d /tmp/agh-passwall-XXXXXX)"
trap 'rm -rf "$box"' EXIT HUP INT TERM
export box
mkdir -p "$box/etc/init.d" "$box/var/lock" "$box/etc/config" "$box/tmp/.uci"
: >"$box/var/lock/AdGuardHome-integration.lock"

# Run the complete worker, with no host UCI, service or lock interactions.
cat >"$box/worker" <<'MOCK'
flock() {
	if [ "$1" = -x ]; then echo waiting >>"$box/contenders"; fi
	# Commit the off switch and clear the pending edit at lease handoff.
	if [ "$scenario:$1:$2" = deferred_off:-x:-n ]; then
		printf '0\n' >"$box/etc/config/aghmanager"
		rm "$box/tmp/.uci/$app"
	fi
	/usr/bin/flock "$@"
}
logger() { printf '%s\n' "$*" >>"$box/log"; }
sleep() {
	echo "$1" >>"$box/delays"
	case "$scenario:$1" in
		partial:5) cp "$box/complete" "$box/tmp/etc/$app/var" ;;
		late_cache:5) cp "$box/fresh" "$box/tmp/etc/$app/var" ;;
		stale_cache:5) cp "$box/stale" "$box/tmp/etc/$app/var" ;;
		stopped:5) rm -f "$box/tmp/etc/$app/var" ;;
		upgrade_off:5|retry_off:5) printf '0\n' >"$box/etc/config/aghmanager" ;;
	esac
	if [ -f "$box/busy" ] && [ "$1" -gt 0 ]; then mv "$box/busy" "$box/retried"; fi
	if [ "$1" = 5 ]; then rm -f "$box/removing"; fi
}
# An edit can land after uci has selected its output, before it exits.
late_edit() {
	[ ! -f "$box/edited" ] || return 0
	case "$scenario" in
		late_disable|late_manual|late_commit) package="$app" ;;
		late_dhcp) package=dhcp ;;
		late_off) package=aghmanager ;;
		late_pending) echo staged >"$box/tmp/.uci/$app"; return 0 ;;
		late_dhcp_pending) echo staged >"$box/tmp/.uci/dhcp"; return 0 ;;
		*) return 0 ;;
	esac
	printf '0\n' >"$box/replacement"
	mv "$box/replacement" "$box/etc/config/$package"
	: >"$box/edited"
}
# The installed-package scenario exercises the real ucode decision.
ucode() {
	local sync=1
	if [ "$#" = 2 ] && [ "$2" = 'sleep(180);' ]; then command sleep 0.18; return; fi
	IFS= read -r sync <"$box/etc/config/aghmanager" || return 2
	[ "$sync" = 1 ] || return 0
	case "$3:$4" in
		passwall:direct_dns_mode|passwall2:direct_dns_protocol) ;;
		*) return 2 ;;
	esac
	case "$scenario" in
		cache_last|cache_fresh) : >"$box/final_read" ;;
		disabled|manual|smartdns) return 0 ;;
		disable) [ ! -s "$box/events" ] || return 0 ;;
		late_disable|late_manual) [ ! -f "$box/edited" ] || return 0 ;;
		read_failed) echo auto::; return 2 ;;
		stop_during_check) rm -f "$box/tmp/etc/$app/var" ;;
		superseded) if [ -s "$box/events" ]; then echo auto::other; return; fi ;;
		replaced) echo auto::other; return ;;
		user_default) echo auto::token; return ;;
		empty_field) echo empty; return ;;
		retained) echo "auto:53335:${target_port:+token}"; return ;;
	esac
	late_edit
	echo "auto:$target_port:${target_port:+token}"
}
# Both PassWall variants use sed -i even for unrelated runtime fields.
# Change the file while the worker has the previous inode open.
read() {
	command read "$@" || return 1
	case "$scenario" in
		cache_first) ;;
		cache_last|cache_fresh) [ -f "$box/final_read" ] || return 0 ;;
		*) return 0 ;;
	esac
	[ ! -e "$box/edited" ] && [ "$cache" -ef /proc/self/fd/0 ] || return 0
	if [ "$scenario" = cache_fresh ]; then
		cp "$box/fresh" "$box/new_cache" && mv "$box/new_cache" "$cache"
	else
		sed -i '/^UNRELATED=/d' "$cache"
	fi
	: >"$box/edited"
}
uci() {
	[ "$1" != -q ] || shift
	case "$1:${2:-}" in
		changes:*)
			if [ "$scenario" = edit ] && [ -s "$box/events" ]; then echo "$2.pending=1"; fi
			if [ "$scenario" = deferred_off ] && [ -s "$box/tmp/.uci/$2" ]; then echo "$2.pending=1"; fi
			case "$scenario:$2" in
				pending:dhcp|pending_pw:passwall|pending_pw:passwall2) echo "$2.pending=1" ;;
			esac ;;
		get:"$box"/etc/config/aghmanager.luci.passwall_sync) cat "$box/etc/config/aghmanager" ;;
		get:"$box"/etc/config/aghmanager.luci.managed_dnsmasq_owner) echo token ;;
		get:"$box"/etc/config/aghmanager.luci.managed_dnsmasq_upstream) [ -n "$target_port" ] && echo "$target_port" ;;
		*) return 1 ;;
	esac
}
MOCK
sed -e 's|/usr/bin/ucode|ucode|g' -e "s|/tmp/etc/|$box/tmp/etc/|g" -e "s|/etc/init.d/|$box/etc/init.d/|g" \
	-e "s|/etc/config/|$box/etc/config/|g" -e "s|/tmp/\\.uci/|$box/tmp/.uci/|g" \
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
if [ "$scenario" = concurrent ] || [ "$scenario" = concurrent_failure ]; then
	# Keep the first worker inside restart until the second tries the lock.
	n=100
	while [ "$(wc -l <"$box/contenders")" -lt 2 ]; do
		n=$((n - 1))
		[ "$n" -gt 0 ] || exit 1
		sleep 0.02
	done
fi
if [ /proc/self/fd/5 -ef "$box/etc/config/${0##*/}" ] ||
   [ /proc/self/fd/6 -ef "$box/etc/config/dhcp" ] ||
   [ /proc/self/fd/7 -ef "$box/var/lock/AdGuardHome-passwall.lock" ] ||
   [ /proc/self/fd/8 -ef "$box/var/lock/AdGuardHome-integration.lock" ] ||
   [ /proc/self/fd/9 -ef "$box/etc/config/aghmanager" ]; then
	echo inherited >>"$box/events"
fi
echo "${0##*/} $1" >>"$box/events"
case "$scenario" in
	failed|edit|disable|stopped|superseded|retry_off) exit 1 ;;
	noop) exit 0 ;;
	mixed) [ "$(wc -l <"$box/events")" = 2 ] && exit 0; exit 1 ;;
	transient|concurrent_failure|late_cache|stale_cache)
		if [ "$(wc -l <"$box/events")" = 1 ]; then
			case "$scenario" in late_cache|stale_cache) mv "$box/tmp/etc/${0##*/}/var" "$box/stale" ;; esac
			exit 1
		fi ;;
esac
[ ! -e "$box/removing" ] || exit 1
if [ "$scenario" = missing ]; then rm "$box/tmp/etc/${0##*/}/var"; exit 0; fi
cp "$box/fresh" "$box/tmp/etc/${0##*/}/var" || exit 1
[ "$scenario" != failed_fresh ]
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
	export app scenario="$1" target_port="$3"
	rm -f "$box/edited" "$box/final_read" "$box/tmp/.uci/$app" "$box/tmp/.uci/dhcp"
	printf '1\n' >"$box/etc/config/$app"
	printf '1\n' >"$box/etc/config/dhcp"
	printf '1\n' >"$box/etc/config/aghmanager"
	case "$scenario" in
		off|off_new_owner) printf '0\n' >"$box/etc/config/aghmanager" ;;
		deferred_off) echo staged >"$box/tmp/.uci/$app" ;;
		uninstalled) rm "$box/etc/config/aghmanager" ;;
	esac
	case "$scenario" in off_new_owner|new_owner) target_port=53336 ;; esac
	: >"$box/delays"
	: >"$box/contenders"
	if [ "$scenario" = immediate_stop ]; then target_port=""; fi
	: >"$box/events"
	: >"$box/log"
	cache "$4" >"$box/tmp/etc/$app/var"
	if [ "$scenario" = acl ]; then sed -i '/ENABLED_DEFAULT_ACL/d' "$box/tmp/etc/$app/var"; fi
	if [ "$scenario" = partial ]; then
		cp "$box/tmp/etc/$app/var" "$box/complete"
		sed -i '/^LOCAL_DNS=/d;/^DIRECT_DNS=/d' "$box/tmp/etc/$app/var"
	fi
	if [ -n "$target_port" ] && [ "$scenario" != user_default ]; then
		cache "127.0.0.1#$target_port"
	else
		cache "$isp"
	fi >"$box/fresh"
	if [ "$scenario" = concurrent ] || [ "$scenario" = concurrent_failure ]; then
		busybox ash "$box/worker" "$2" "$3" &
		first=$!
	fi
	busybox ash "$box/worker" "$2" "$3" "${6:-}"
	if [ "$scenario" = concurrent ] || [ "$scenario" = concurrent_failure ]; then wait "$first"; fi
	[ ! -e "$box/evaluated" ] || { echo 'PassWall cache executed as code' >&2; exit 1; }
	case "${5:-}" in '') expected=0 ;; restart) expected=1 ;; *) expected=$5 ;; esac
	if [ "$(wc -l <"$box/events")" != "$expected" ] || grep -Fvxq "$app restart" "$box/events"; then
		echo "Unexpected $app calls for $scenario: $(cat "$box/events")" >&2
		exit 1
	fi
	if [ "${6:-}" = handoff ]; then
		[ ! -s "$box/delays" ] || [ "$(cat "$box/delays")" = 1 ] || exit 1
		return 0
	fi
	case "$scenario" in
		cache_first|cache_last|cache_fresh)
			[ -f "$box/edited" ] && [ "$(cat "$box/delays")" = "$(printf '1\n5')" ] || exit 1 ;;
		failed|noop|mixed) [ "$(cat "$box/delays")" = "$(printf '1\n5\n15')" ] ;;
		locked|pending|pending_pw|edit|late_pending|late_dhcp_pending|read_failed) [ "$(cat "$box/delays")" = "$(printf '1\n5\n15\n30\n60\n120\n240')" ] ;;
		deferred_off) [ ! -e "$box/tmp/.uci/$app" ] || exit 1 ;;
		partial|transient|late_cache|stale_cache|missing|disable|stopped|superseded|late_disable|late_manual|late_commit|late_dhcp|late_off|upgrade_off|retry_off)
			[ "$(cat "$box/delays")" = "$(printf '1\n5')" ] ;;
		empty_field) [ "$(grep -c 'empty automatic DNS address' "$box/log")" = 1 ] &&
			[ "$(cat "$box/delays")" = 1 ] || exit 1 ;;
		failed_fresh) grep -q 'restart returned 1' "$box/log"; [ "$(cat "$box/delays")" = 1 ] ;;
	esac
	case "$scenario" in
		pending|pending_pw|missing|stopped|locked|edit|failed|noop|mixed|late_pending|late_dhcp_pending|read_failed) grep -q 'automatic refresh failed' "$box/log" ;;
		*) if grep -q 'automatic refresh failed' "$box/log"; then exit 1; fi ;;
	esac
}

isp=192.0.2.10#53
agh=127.0.0.1#53335
for app in passwall passwall2; do
	mkdir -p "$box/tmp/etc/$app"
	ln -s "$box/service" "$box/etc/init.d/$app"
	check start '' 53335 "$isp" restart
	check partial 53335 '' "$agh" restart
	check stop 53335 '' "$agh" restart
	# A planned stop holds the integration lock. Never recursively wait
	# for it, or for a worker which itself could be waiting on this lock.
	(
		exec 8>"$box/var/lock/AdGuardHome-integration.lock"
		/usr/bin/flock -xn 8
		check stop 53335 '' "$agh" restart handoff 8>&-
		for skip in off manual pending partial late_off disabled acl; do
			check "$skip" 53335 '' "$agh" 0 handoff 8>&-
		done
		exec 9>"$box/var/lock/AdGuardHome-passwall.lock"
		/usr/bin/flock -xn 9
		check stop 53335 '' "$agh" 0 handoff 8>&- 9>&-
	)
	check off '' 53335 "$isp"
	check off 53335 53335 "$isp"
	check off 53335 53336 "$isp"
	check off 53335 53336 "$agh"
	check off 53335 '' "$agh"
	check uninstalled 53335 '' "$agh"
	check late_off '' 53335 "$isp"
	check late_off 53335 '' "$agh"
	check deferred_off 53335 '' "$agh"
	: >"$box/removing"
	check upgrade_off 53335 '' "$agh"
	check retry_off '' 53335 "$isp" restart
	check deferred_off '' 53335 "$isp"
	check deferred_off 53335 53336 "$agh"
	# A delayed withdrawal may find a newer upstream already installed.
	check new_owner 53335 '' "$agh" restart
	check off_new_owner 53335 '' "$agh"
	check off_new_owner 53335 53337 "$agh"
	check off_new_owner 53335 53337 "$isp"
	check off_new_owner 53336 '' 127.0.0.1#53336
	check port_change 53335 53336 "$agh" restart
	check user_default 53335 53336 "$agh" restart
	check user_default 53335 53336 "$isp"
	check empty_field 53335 53336 "$agh"
	check retained 53335 53336 "$agh"
	check retained 53335 '' "$agh"
	check unchanged 53335 53335 "$agh"
	check heal 53335 53335 "$isp" restart
	check immediate_stop 53335 53336 "$agh" restart
	check matched '' 53335 "$agh"
	check unrelated 53335 '' "$isp"
	check disabled '' 53335 "$isp"
	check read_failed '' 53335 "$isp"
	check manual '' 53335 "$isp"
	check pending '' 53335 "$isp"
	check pending_pw 53335 '' "$agh"
	for edit in late_disable late_manual late_pending late_dhcp_pending; do
		check "$edit" 53335 '' "$agh"
		check "$edit" '' 53335 "$isp"
	done
	check late_commit 53335 '' "$agh" restart
	check late_dhcp '' 53335 "$isp" restart
	check acl 53335 '' "$agh"
	check replaced '' 53335 "$isp"
	check replaced 53335 '' "$agh"
	check missing 53335 '' "$agh" restart
	check transient 53335 '' "$agh" 2
	check transient '' 53335 "$isp" 2
	check stale_cache 53335 '' "$agh" 2
	check cache_first 53335 '' "$agh" restart
	check cache_last 53335 '' "$agh" restart
	check cache_last '' 53335 "$isp" restart
	check cache_fresh 53335 '' "$agh"
	check late_cache 53335 '' "$agh" restart
	check failed_fresh '' 53335 "$isp" restart
	check failed 53335 '' "$agh" 3
	check noop 53335 '' "$agh" 3
	check mixed 53335 '' "$agh" 3
	check stop_during_check '' 53335 "$isp"
	check stopped '' 53335 "$isp" restart
	check superseded '' 53335 "$isp" restart
	check disable '' 53335 "$isp" restart
	check edit '' 53335 "$isp" restart
	(
		exec 6>"$box/var/lock/$app.lock"
		/usr/bin/flock -xn 6
		check locked '' 53335 "$isp"
	)
	check concurrent '' 53335 "$isp" restart
	check concurrent_failure '' 53335 "$isp" 2
	if [ "$app" = passwall ]; then check smartdns '' 53335 "$isp"; fi
	: >"$box/removing"
	check upgrade_off '' 53335 "$isp"
	: >"$box/removing"
	check upgrading '' 53335 "$isp" restart
	[ ! -e "$box/removing" ]
	check busy '' 53335 "$isp" restart
	[ -e "$box/retried" ] || { echo "No delayed retry for $app" >&2; exit 1; }
	rm "$box/retried" "$box/etc/init.d/$app" "$box/tmp/etc/$app/var" "$box/var/lock/$app.lock"
done
echo 'ok - PassWall automatic DNS refresh, ownership, pending settings and retry limits'

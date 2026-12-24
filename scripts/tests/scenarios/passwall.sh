#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Sourced inside target-apk's private OpenWrt root. Simulate both PassWall
# resolver layouts, including the discrepancy between UCI and runtime.
coordinator=/etc/init.d/AdGuardHome
app=$AGH_SCENARIO
pw=/tmp/etc/$app
case "$app" in
	passwall) ram=1; rules="$pw/acl/default/dnsmasq.d" ;;
	passwall2) ram=0; rules="$pw/acl/acl_default_dnsmasq.d" ;;
	*) fail 'Unknown PassWall scenario' ;;
esac
direct=127.0.0.1#53335
isp=127.0.0.3#53

# Synthetic Xray (:15353), AGH upstream (:15453) and ISP (127.0.0.3:53).
# Query logs catch duplicate requests even if the right answer wins.
resolver() {
	local port="$1" host=127.0.0.1
	shift
	[ "$port" != 53 ] || host="${isp%#*}"
	dnsmasq -d -C /dev/null --no-hosts --no-resolv --cache-size=0 --listen-address="$host" \
		--bind-interfaces --port="$port" --log-queries=extra "$@" >"/tmp/$port.log" 2>&1 &
}
resolver 15453 --address=/example.org/192.0.2.9
resolver 53 --address=/example.org/192.0.2.10
echo "nameserver ${isp%#*}" >/tmp/resolv.conf.d/resolv.conf.auto
echo 'server=/direct.example.org/127.0.0.1#53335' >/tmp/direct.conf
resolver 15353 --address=/proxy.example.org/198.18.0.9 --servers-file=/tmp/direct.conf
echo $! >/tmp/xray.pid
sed -i '/^  upstream_dns:$/,/^  upstream_dns_file:/c\
  upstream_dns:\
    - 127.0.0.1:15453\
  upstream_dns_file: ""' /etc/AdGuardHome/AdGuardHome.yaml
uci set 'dhcp.@dnsmasq[0].allservers=1'
uci set 'dhcp.@dnsmasq[0].cachesize=0'
uci set 'dhcp.@dnsmasq[0].rebind_protection=0'
uci add_list 'dhcp.@dnsmasq[0].listen_address=127.0.0.1'
uci commit dhcp
uci set aghmanager.config.enabled=1
uci set aghmanager.luci.run_from_memory="$ram"
uci set aghmanager.luci.redirect=dnsmasq-upstream
uci commit aghmanager
# Use the target's real /lib/config/uci.sh, twice in one shell. A deleted
# enabled flag must not pass a subsequent runtime handoff check.
(
	set +u
	. /lib/functions.sh
	. /etc/init.d/AdGuardHome
	read_settings light && load_runtime_dns_port || exit 1
	runtime_settings_match "$dns_port" "$redirect_mode" "$work_dir" || exit 1
	uci delete aghmanager.config.enabled && uci commit aghmanager || exit 1
	if runtime_settings_match "$dns_port" "$redirect_mode" "$work_dir"; then exit 1; fi
	read_settings light && [ "$service_enabled" = 0 ] || exit 1
	uci set aghmanager.config.enabled=1 && uci commit aghmanager
) || fail 'Stale enabled flag after reloading committed UCI'
"$coordinator" start || fail 'Initial AGH start'
check_storage_mode "$ram" || fail "Unexpected storage mode for $app"
check_answer() {
	local domain="$1" listener="$2" expected="$3" attempt answer
	# procd can accept a restart just before the new dnsmasq binds.
	for attempt in 1 2 3; do
		if answer=$(nslookup -type=A "$domain." "$listener" 2>/dev/null); then
			printf '%s\n' "$answer" | grep -F "$expected" >/dev/null
			return
		fi
		sleep 1
	done
	return 1
}

conf=$(echo /var/etc/dnsmasq.conf.*)
# Before either splitter starts, the system dnsmasq must actually use
# the saved endpoint. A scalar server disappears from its generated file.
core=$(core_pid)
owner=$(uci get 'dhcp.@dnsmasq[0].luci_adguardhome_owner')
# Exclude the periodic repair during setup. Keep the procd service lock
# until both the passive status and a blocked repair have been observed.
exec 8>/var/lock/AdGuardHome-integration.lock
flock -x 8
uci set "dhcp.@dnsmasq[0].server=$direct"
uci commit dhcp
/etc/init.d/dnsmasq restart 8>&-
exec 9>/var/lock/procd_dnsmasq.lock
flock -x 9
exec 8>&-
if grep -Fqx "server=$direct" "$conf"; then fail 'Expected ignored scalar upstream'; fi
if "$coordinator" reconcile 9>&-; then fail 'Repaired during a dnsmasq action'; fi
uci export dhcp | grep -q '^[[:space:]]*option server ' || fail 'Changed locked dnsmasq'
status=$(ubus -t 5 -S call luci.adguardhome get_overview | jsonfilter -e '@.status.dns_integration')
[ -n "$status" ] && [ "$status" != ready ] || fail 'Missing default reported as ready'
exec 9>&-
"$coordinator" reconcile || fail 'Repair of scalar upstream'
[ -n "$core" ] && [ "$core" = "$(core_pid)" ] && grep -Fqx "server=$direct" "$conf" &&
	[ -n "$owner" ] && [ "$owner" = "$(uci get 'dhcp.@dnsmasq[0].luci_adguardhome_owner')" ] &&
	uci export dhcp | grep -q '^[[:space:]]*list server ' &&
	check_answer scalar.example.org 127.0.0.1 192.0.2.9 || fail 'Lost DNS or restarted core repairing scalar'
echo "ok - $app: scalar default recovered before splitter startup without restarting AGH"

if [ "$ram" = 0 ]; then
	# Stop a local writer with the opposite mode, path and preference staged.
	saved=$(sha256sum /etc/config/aghmanager)
	uci set aghmanager.luci.run_from_memory=1
	uci set aghmanager.luci.passwall_sync=0
	uci set aghmanager.config.work_dir=/mnt/deferred
	uci set aghmanager.config.enabled=0
	staged=$(uci changes aghmanager)
	"$coordinator" stop || fail 'Pending edits blocked local stop'
	[ -z "$(core_pid)" ] && [ -n "$staged" ] &&
		[ "$(uci changes aghmanager)" = "$staged" ] &&
		[ "$(sha256sum /etc/config/aghmanager)" = "$saved" ] &&
		[ ! -e /mnt/deferred ] && ! grep -Fqx "server=$direct" "$conf" ||
		fail 'Local stop used a staged setting or retained the upstream'
	uci revert aghmanager
	"$coordinator" start && "$coordinator" install_check &&
		check_answer restored.example.org 127.0.0.1 192.0.2.9 ||
		fail 'No local DNS after staged edits were reverted'
	echo 'ok - local stop preserved pending edits and restored DNS'
fi

dns_supervisor() {
	ubus -S call service list '{"name":"dnsmasq"}' | jsonfilter -e '@.dnsmasq.instances[*].pid'
}

# These restarts configure the fixture outside AGH. procd can return
# before the previous instance exits or the new one binds both sockets.
# Synchronize on the replacement, never retry an incorrect DNS answer.
restart_fixture_dnsmasq() (
	local before current
	before=$(dns_supervisor)
	[ -n "$before" ] || exit 1
	/etc/init.d/dnsmasq restart || exit 1
	for delay in 0 1 1 1; do
		[ "$delay" = 0 ] || sleep "$delay"
		current=$(dns_supervisor || :)
		[ -n "$current" ] && [ "$current" != "$before" ] && [ ! -d "/proc/$before" ] || continue
		set +u
		. /lib/functions.sh
		. /etc/init.d/AdGuardHome
		config_load dhcp && wait_for_dnsmasq_frontend "${conf##*.}"
		exit $?
	done
	exit 1
)

# This file adds a conditional rule, not a second default. Keep it
# through the shared-mode APK and external restart tests below.
echo 'server=/conditional.example.org/127.0.0.3#53' >/tmp/conditional.servers
uci set 'dhcp.@dnsmasq[0].serversfile=/tmp/conditional.servers'
uci commit dhcp
restart_fixture_dnsmasq || fail 'External dnsmasq replacement did not become ready'
check_answer standalone.conditional.example.org 127.0.0.1 192.0.2.10 &&
	check_answer standalone.other.example.org 127.0.0.1 192.0.2.9 &&
	"$coordinator" install_check || fail 'Conditional servers file disrupted ordinary DNS'

dir=$(sed -n 's/^conf-dir=//p' "$conf" | head -1)
[ -d "$dir" ] || fail 'No dnsmasq conf-dir'
mkdir -p "$rules"
uci add_list "dhcp.@dnsmasq[0].addnmount=$rules"
uci commit dhcp
cat >"/etc/config/$app" <<'EOF'
config global
	option enabled '1'
	option dns_redirect '0'
EOF
if [ "$app" = passwall ]; then
	uci set 'passwall.@global[0].dns_mode=xray'
	uci set 'passwall.@global[0].dns_shunt=dnsmasq'
	uci commit passwall
fi
cat >"$dir/dnsmasq-$app.conf" <<EOF
conf-dir=$rules
server=127.0.0.1#15353
all-servers
no-resolv
EOF
# In shared mode PassWall removes the default server while regenerating
# dnsmasq.conf, then restores UCI without regenerating the file again.
cat >"/etc/init.d/$app" <<'SCRIPT'
#!/bin/sh
set -eu
case "$1" in start|restart|reload) ;; *) exit 1;; esac
exec 9>"/var/lock/${0##*/}.lock"
/usr/bin/flock -xn 9 || exit 0
echo "$1" >>/tmp/pw.calls
[ ! -f /tmp/pw.stall ] || exit 0
pw=/tmp/etc/${0##*/}
saved=$(uci -q get 'dhcp.@dnsmasq[0].server' || :)
# UCI quotes list items containing spaces. Both native selectors remove
# those quotes before splitting the list and skipping domain-only entries.
dns=$(printf '%s\n' "$saved" | tr -d "'" | tr ' ' '\n' | grep -v / | head -n 1)
dns=${dns:-$(awk '/^nameserver / {print $2 "#53"; exit}' /tmp/resolv.conf.d/resolv.conf.auto)}
[ -n "$dns" ] || exit 1
# A planned shutdown must keep serving the previous automatic endpoint
# until the splitter has been given its replacement.
if [ -f /tmp/pw.expect-live ] && [ "$dns" = 127.0.0.3#53 ]; then
	nslookup -type=A handoff.direct.example.org. 127.0.0.1:53335 2>/dev/null |
		grep -F 192.0.2.9 >/dev/null && touch /tmp/pw.saw-live
fi
echo "server=/direct.example.org/$dns" >/tmp/direct.conf
kill -HUP "$(cat /tmp/xray.pid)"
if [ "$(uci get "${0##*/}.@global[0].dns_redirect")" = 0 ]; then
	uci -q delete 'dhcp.@dnsmasq[0].server' || :
	uci commit dhcp
	/etc/init.d/dnsmasq restart
	if [ -n "$saved" ]; then
		uci add_list "dhcp.@dnsmasq[0].server=$saved"
		uci commit dhcp
	fi
fi
case "${0##*/}" in
	passwall) printf "ENABLED_DEFAULT_ACL='1'\nLOCAL_DNS='%s'\nDEFAULT_DNS='%s'\n" "$dns" "$dns" ;;
	passwall2) printf 'ENABLED_DEFAULT_ACL="1"\nDIRECT_DNS="%s"\nDEFAULT_DNS="%s"\n' "$dns" "$dns" ;;
esac >"$pw/var.new"
mv "$pw/var.new" "$pw/var"
SCRIPT
chmod +x "/etc/init.d/$app"

check_route() {
	local phase="$1" target="$2" listener="${3:-127.0.0.1}" address=192.0.2.9 n=24
	while ! grep -Fq "$target" "$pw/var"; do
		n=$((n - 1))
		[ "$n" -gt 0 ] || fail "Stale direct DNS after $phase"
		sleep 1
	done
	[ "$target" != "$isp" ] || address=192.0.2.10
	if [ "${4:-}" = manual-stop ]; then
		[ -z "$(dns_supervisor)" ] || fail "Manually stopped dnsmasq was started after $phase"
	elif [ "$listener" != 127.0.0.1 ]; then
		if [ "$target" = "$direct" ]; then
			grep -Fqx "server=$direct" "$conf" || fail "Missing system upstream after $phase"
		elif grep -q '^server=127' "$conf"; then
			fail "Stale system upstream after $phase"
		fi
		check_answer "$phase.system.example.org" 127.0.0.1 "$address" || fail "Lost system DNS after $phase"
	elif grep -q '^server=127' "$conf"; then
		fail "Unexpected default server after $phase"
	fi
	check_answer "$phase.proxy.example.org" "$listener" 198.18.0.9 ||
		fail "FakeDNS probe failed after $phase"
	check_answer "$phase.direct.example.org" "$listener" "$address" ||
		fail "Direct DNS probe failed after $phase"
	if grep -Fq "$phase.proxy.example.org" /tmp/15453.log /tmp/53.log; then
		fail "Proxy query leaked after $phase"
	fi
	echo "ok - $phase: proxy via Xray only, direct via $target"
}

# Simulate a dead core after procd has exhausted its respawn attempts.
check_core_loss() {
	local prefix="${1:-}" listener="${2:-127.0.0.1}"
	/usr/share/luci-app-adguardhome/aghmanager stop
	check_route "${prefix}crashed" "$isp" "$listener"
	"$coordinator" restart || fail 'Restore after lost core'
	check_route "${prefix}recovered" "$direct" "$listener"
}

"/etc/init.d/$app" start
sleep 1
check_route initial "$direct"
check_answer shared.conditional.example.org 127.0.0.1 192.0.2.10 &&
	"$coordinator" install_check || fail 'Conditional servers file disrupted split DNS'

# Exercise the cached worker path, including the actual jailed child.
expect_overview() {
	local got n=4
	while [ "$n" -gt 0 ]; do
		got=$(ubus -t 5 -S call luci.adguardhome get_overview '{"poll":true}' | jsonfilter -e '@.status.dns_integration')
		[ "$got" != "$1" ] || return 0
		[ "$got" = unknown ] || break
		n=$((n - 1))
		ucode -e 'sleep(250)'
	done
	fail "Expected DNS status $1, got $got"
}
(
	parent=$(dns_supervisor)
	worker=
	for p in $(pidof dnsmasq); do
		[ "/proc/$p/exe" -ef /usr/sbin/dnsmasq ] || continue
		if [ "$p" = "$parent" ] || [ "$(awk '{print $4}' "/proc/$p/stat")" = "$parent" ]; then
			worker=$p
			break
		fi
	done
	[ -n "$worker" ] || fail 'No supervised DNS frontend'
	trap 'kill -CONT "$worker" 2>/dev/null || :' EXIT
	expect_overview ready
	kill -STOP "$worker"
	expect_overview pending
	kill -CONT "$worker"
	expect_overview ready
)
echo "ok - $app: paused dnsmasq invalidates the overview cache"

# A force-apply deletes the old monitors while retaining the integration lock.
# The discarded monitor must neither delay deletion nor change DNS on release.
(
	pid=$(ubus -S call service list '{"name":"AdGuardHome"}' | jsonfilter -e '@.AdGuardHome.instances.monitor.pid')
	core=$(core_pid)
	[ -n "$pid" ] && [ -n "$core" ] && [ "/proc/$core/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] || fail 'Missing supervised processes'
	exec 9>/var/lock/AdGuardHome-integration.lock
	/usr/bin/flock -x 9
	trap 'kill -CONT "$core" 2>/dev/null || :' EXIT
	kill -STOP "$core"
	waiter=
	for attempt in 1 2 3 4 5; do
		sleep 1
		for child in $(awk -v p="$pid" '$4 == p { print $1 }' /proc/[0-9]*/stat 2>/dev/null); do
			for fd in /proc/"$child"/fd/*; do
				[ "$fd" -ef /proc/self/fd/9 ] || continue
				waiter=$child
				break 3
			done
		done
	done
	[ -n "$waiter" ] || fail 'Monitor did not wait on the integration lock'
	ubus call service delete '{"name":"AdGuardHome"}' >/dev/null
	for attempt in 1 2 3; do
		[ -d "/proc/$pid" ] || [ -d "/proc/$waiter" ] || break
		sleep 1
	done
	[ ! -d "/proc/$pid" ] && [ ! -d "/proc/$waiter" ] || fail 'Monitor or lock waiter survived service deletion'
	exec 9>&-
	sleep 2
	[ "$(uci -q get 'dhcp.@dnsmasq[0].server')" = "$direct" ] || fail 'Retired monitor changed DNS after unlock'
)
"$coordinator" start || fail 'Restart after monitor cancellation'
"$coordinator" install_check || fail 'Health after monitor cancellation'
check_route cancellation "$direct"

frontend=$(dns_supervisor)

# PassWall holds this lock while its startup code hides the saved server.
# The AGH monitor must defer without rewriting the temporary UCI view.
(
	exec 9>"/var/lock/$app.lock"
	/usr/bin/flock -x 9
	[ "$(uci get 'dhcp.@dnsmasq[0].server')" = "$direct" ] || fail 'Missing saved upstream'
	uci delete 'dhcp.@dnsmasq[0].server'
	uci commit dhcp
	state=$(sha256sum /etc/config/dhcp /etc/config/aghmanager)
	core=$(ubus -S call service list '{"name":"aghmanager"}' | jsonfilter -e '@.aghmanager.instances.adguardhome.pid')
	if "$coordinator" reconcile 9>&-; then fail 'Reconciled during PassWall restart'; fi
	[ "$state" = "$(sha256sum /etc/config/dhcp /etc/config/aghmanager)" ] &&
		[ -z "$(uci -q changes)" ] && [ "$frontend" = "$(dns_supervisor)" ] &&
		[ -n "$core" ] && [ -d "/proc/$core" ] && [ "$(cat /tmp/pw.calls)" = start ] ||
		fail 'Changed ownership, upstream or resolver during PassWall restart'
	uci add_list "dhcp.@dnsmasq[0].server=$direct"
	uci commit dhcp
)
"$coordinator" reconcile || fail 'Reconciliation after PassWall released its lock'
check_route unlocked "$direct"

"$coordinator" restart || fail 'AGH restart'
sleep 4
check_route restart "$direct"
[ -n "$frontend" ] && [ "$frontend" = "$(dns_supervisor)" ] || fail 'Unnecessary dnsmasq restart'
[ "$(cat /tmp/pw.calls)" = start ] || fail 'Unnecessary PassWall restart'

# A package pre-stop is temporary. Avoid restarting the proxy while APK
# replaces a RAM writer. A short concurrent service lock must be tolerated.
if [ "$ram" = 1 ]; then
	for package in luci-app-adguardhome-manager; do
		if [ "$package" = luci-app-adguardhome-manager ]; then
			# A worker from before the switch existed cannot re-read it.
			# Record any old dispatch before APK installs the fresh worker.
			worker=/usr/share/luci-app-adguardhome/passwall.sh
			cp "$worker" /tmp/pw.installed
			printf '%s\n' '#!/bin/sh' ': >/tmp/pw.legacy' >"$worker"
		fi
		(
			exec 9>"/var/lock/$app.lock"
			/usr/bin/flock -x 9
			: >/tmp/pw.locked
			sleep 4
		) &
		locker=$!
		while [ ! -f /tmp/pw.locked ]; do sleep 1; done
		before_upgrade=$(core_pid)
		apk --allow-untrusted --network=no --repositories-file /dev/null \
			--repository /test/packages.adb --sync=no fix --reinstall "$package" >/tmp/combined.log 2>&1 ||
			fail "Failed to reinstall $package with active PassWall"
		wait "$locker"
		rm /tmp/pw.locked
		if grep -Eq 'exited with error|^ERROR:' /tmp/combined.log; then fail "$package hook failed"; fi
		[ -n "$before_upgrade" ] && [ "$(core_pid)" = "$before_upgrade" ] ||
			fail 'Compatible APK replacement interrupted the active resolver'
		"$coordinator" install_check || fail "Health check after $package replacement"
		if [ "$package" = luci-app-adguardhome-manager ]; then
			cmp -s "$worker" /tmp/pw.installed || fail 'Worker was not replaced'
			[ ! -e /tmp/pw.legacy ] || fail 'Old worker escaped pre-upgrade'
			[ ! -e /var/run/luci-app-adguardhome-yaml/passwall-retired ] || fail 'Unclaimed DNS handoff'
		fi
		check_route "apk-$package" "$direct"
		[ "$(cat /tmp/pw.calls)" = start ] || fail "Extra PassWall restart during $package transaction"
	done
fi

/etc/init.d/dnsmasq restart
grep -Fqx "server=$direct" "$conf" || fail 'External restart did not reproduce the conflict'
status=$(ubus -t 5 -S call luci.adguardhome get_overview | jsonfilter -e '@.status.dns_integration')
[ -n "$status" ] && [ "$status" != ready ] || fail 'Conflict reported as healthy'
"$coordinator" reconcile || fail 'Reconciliation after external dnsmasq restart'
check_route repaired "$direct"

check_core_loss

"$coordinator" stop || fail 'AGH stop'
check_route stopped "$isp"
# Simulate a successful restart that did not refresh the live cache. The
# page must report the discrepancy even on a warm overview cache hit.
: >/tmp/pw.stall
"$coordinator" start || fail 'Start with stalled direct DNS'
sleep 2
stalled=$(ubus -t 5 -S call luci.adguardhome get_overview '{"poll":true}')
[ "$(jsonfilter -s "$stalled" -e '@.status.passwall_pending')" = true ] &&
	[ "$(jsonfilter -s "$stalled" -e '@.status.dns_integration')" != ready ] ||
	fail 'Stalled direct DNS was reported as ready'
rm /tmp/pw.stall
core=$(core_pid)
apply_luci_settings false
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] && [ "$(core_pid)" = "$core" ] ||
	fail 'DNS retry replaced a healthy writer'
check_route retry "$direct"

# An external splitter start can miss a valid saved default without an
# outstanding AGH receipt. The UI must notice a warm cache change, and an
# explicit operation must repair it without stopping the writer.
receipt=/var/run/luci-app-adguardhome/$app-pending
for event in network_ready reconcile apply; do
	for n in 1 2 3; do [ -e "$receipt" ] || break; sleep 1; done
	[ ! -e "$receipt" ] || fail 'Prior handoff still pending'
	expect_overview ready
	sed 's/127\.0\.0\.1#53335/127.0.0.3#53/g' "$pw/var" >/tmp/missed
	cat /tmp/missed >"$pw/var"
	echo "server=/direct.example.org/$isp" >/tmp/direct.conf
	kill -HUP "$(cat /tmp/xray.pid)"
	before=$(wc -l </tmp/pw.calls)
	check_route "missed-$event" "$isp"
	expect_overview pending
	[ ! -e "$receipt" ] && [ "$(wc -l </tmp/pw.calls)" = "$before" ] ||
		fail 'Read-only overview attempted to change direct DNS'
	if [ "$event" = apply ]; then
		apply_luci_settings false
		[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] || fail 'Apply with stale direct DNS'
	else
		"$coordinator" "$event" || fail "$event with stale direct DNS"
	fi
	check_route "healed-$event" "$direct"
	[ "$(core_pid)" = "$core" ] && [ "$(wc -l </tmp/pw.calls)" = $((before + 1)) ] ||
		fail 'Stale direct DNS repair replaced the core or restarted the splitter twice'
done

# The active flag can appear before the endpoint in a rewritten cache.
# Preserve a withdrawal until it is safe to determine the saved policy.
cp "$pw/var" /tmp/complete
sed -i '/^DIRECT_DNS=/d; /^LOCAL_DNS=/d' "$pw/var"
"$coordinator" stop || fail 'Stop after DNS retry'
sleep 2
[ -s "$receipt" ] || fail 'Withdrawal was lost on a partial splitter cache'
cp /tmp/complete "$pw/var"
check_route retry-stop "$isp"

# An opt-out leaves a running resolver on its native path even though AGH
# is again published as the system upstream. Opting back in must refresh it
# without replacing a healthy writer. With sync off even a withdrawn port
# remains the user's responsibility. Verify passively until manual refresh.
uci set aghmanager.luci.passwall_sync=0
uci commit aghmanager
"$coordinator" start || fail 'AGH start'
core=$(core_pid)
[ -n "$core" ] && [ "$(uci get 'dhcp.@dnsmasq[0].server')" = "$direct" ] ||
	fail 'Opting out changed the system upstream'
check_route sync-off "$isp"
for state in true false true; do
	apply_luci_settings false "$state"
	[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
		[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = false ] &&
		[ "$core" = "$(core_pid)" ] || fail "Unnecessary restart changing sync to $state"
	case "$state" in true) saved=1 ;; false) saved=0 ;; esac
	[ "$(uci get aghmanager.luci.passwall_sync)" = "$saved" ] || fail 'Sync preference not saved'
	if [ "$state" = false ]; then
		check_route sync-retained "$direct"
		# A single server may be saved as a scalar. On stop the second
		# config_load in the same process must see its deletion.
		uci set "dhcp.@dnsmasq[0].server=$direct"
		uci commit dhcp
		uci export dhcp | grep -q '^[[:space:]]*option server ' || fail 'Expected scalar upstream'
		before=$(wc -l </tmp/pw.calls)
		"$coordinator" stop || fail 'AGH stop with sync off'
		[ -z "$(core_pid)" ] || fail 'AGH still running after scalar withdrawal'
		if uci -q get aghmanager.luci.managed_dnsmasq_upstream >/dev/null; then
			fail 'Stale scalar recovery marker'
		fi
		sleep 3
		[ "$(wc -l </tmp/pw.calls)" = "$before" ] && grep -Fq "$direct" "$pw/var" ||
			fail 'Restarted PassWall or changed its cache with sync off'
		if uci -q get 'dhcp.@dnsmasq[0].server' | grep -Fq "$direct"; then
			fail 'Sync preference prevented normal dnsmasq withdrawal'
		fi
		"/etc/init.d/$app" restart || fail 'Manual restart after opt-out'
		check_route sync-manual "$isp"
		"$coordinator" start || fail 'AGH start with sync off'
		core=$(core_pid)
		check_route sync-restart "$isp"
	else
		check_route "sync-enabled-$core" "$direct"
	fi
done
check_route resumed "$direct"
"$coordinator" install_check || fail 'Health check after PassWall handoff'

# Simulate an interrupted PassWall uninstall. Neither init script remains
# and the running dnsmasq was never restarted to reload the saved upstream.
# One layout retains the dynamic file. The other has no custom forwarders.
if [ "$ram" = 1 ]; then
	uci delete 'dhcp.@dnsmasq[0].serversfile'
	uci commit dhcp
	"/etc/init.d/$app" restart
	check_route before-removal "$direct"
	if grep -q '^servers-file=' "$conf"; then fail 'Stale servers file'; fi
fi
exec 9>/var/lock/procd_dnsmasq.lock
flock -x 9
expect_overview ready
front=$(dns_supervisor)
core=$(core_pid)
mv "/etc/init.d/$app" /tmp/uninstalled
if grep -Fqx "server=$direct" "$conf"; then fail 'Expected hidden upstream before PassWall exit'; fi
uci set "$app.@global[0].enabled=0"
uci commit "$app"
rm "$dir/dnsmasq-$app.conf" "$pw/var"
uci del_list "dhcp.@dnsmasq[0].addnmount=$rules"
uci commit dhcp
expect_overview pending
if "$coordinator" reconcile 9>&-; then fail 'Ignored dnsmasq service lock after uninstall'; fi
[ -n "$front" ] && [ "$front" = "$(dns_supervisor)" ] || fail 'Replaced locked frontend'
exec 9>&-
"$coordinator" reconcile || fail 'Reconciliation after incomplete PassWall uninstall'
expect_overview ready
[ "$front" != "$(dns_supervisor)" ] && [ "$core" = "$(core_pid)" ] &&
	grep -Fqx "server=$direct" "$conf" &&
	check_answer final.proxy.example.org 127.0.0.1 192.0.2.9 ||
	fail 'Ordinary upstream did not recover without PassWall'
"$coordinator" install_check || fail 'Health check without PassWall'
if [ "$ram" = 0 ]; then
	check_answer after.conditional.example.org 127.0.0.1 192.0.2.10 || fail 'Lost conditional rule'
	# A custom default can have a familiar filename with no shared instance.
	# Flag the conflict in the overview without blocking stop or upgrade.
	# Leave the init script installed but disabled. Its presence must
	# not turn a hand-written forwarder into an active shared instance.
	cp -p /tmp/uninstalled "/etc/init.d/$app"
	frag="$dir/dnsmasq-$app.conf"
	printf 'server=127.0.0.3#53\nno-resolv\n' >"$frag"
	saved=$(sha256sum "$frag")
	restart_fixture_dnsmasq || fail 'External dnsmasq replacement did not become ready'
	check_answer custom.conditional.example.org 127.0.0.1 192.0.2.10 || fail 'Missing custom resolver'
	expect_overview pending
	front=$(dns_supervisor)
	"$coordinator" install_check && "$coordinator" reconcile &&
		[ "$front" = "$(dns_supervisor)" ] || fail 'Interfered with a custom default'
	"$coordinator" stop && check_answer custom.example.org 127.0.0.1 192.0.2.10 &&
		"$coordinator" start && "$coordinator" install_check &&
		[ "$saved" = "$(sha256sum "$frag")" ] || fail 'Could not stop and resume with custom DNS'
	rm "$frag"
	uci delete 'dhcp.@dnsmasq[0].serversfile'
	uci commit dhcp
	restart_fixture_dnsmasq || fail 'External dnsmasq replacement did not become ready'
	check_answer ordinary.example.org 127.0.0.1 192.0.2.9 || fail 'Missing ordinary upstream'
fi
mv /tmp/uninstalled "/etc/init.d/$app"
echo 'ok - normal DNS service restored after PassWall removal'

# Redirect mode uses a separate listener. Send queries directly to it so
# this scenario has no dependency on the host's nftables kernel modules.
uci set "$app.@global[0].enabled=1"
uci set "$app.@global[0].dns_redirect=1"
uci commit "$app"
resolver 11400 --server=127.0.0.1#15353
standalone=127.0.0.1:11400
: >/tmp/pw.calls
"/etc/init.d/$app" start
sleep 1
check_route separate "$direct" "$standalone"
frontend=$(dns_supervisor)
route=$(sha256sum /etc/config/dhcp)
"$coordinator" restart || fail 'AGH restart with separate listener'
apply_luci_settings true
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = true ] ||
	fail 'Force Apply with separate listener'
[ -n "$frontend" ] && [ "$frontend" = "$(dns_supervisor)" ] &&
	[ "$route" = "$(sha256sum /etc/config/dhcp)" ] ||
	fail 'Restart or Force Apply replaced the verified same-port system resolver'
check_route separate-restart "$direct" "$standalone"
[ "$(cat /tmp/pw.calls)" = start ] || fail 'Unnecessary PassWall restart in redirect mode'

# Exercise the same RPCs as LuCI with the actual core, once in RAM and
# once on disk. Every route probe uses a fresh name to avoid cache hits.
(
	yaml=/etc/AdGuardHome/AdGuardHome.yaml
	runtime=/var/run/luci-app-adguardhome
	split=$(sha256sum "$conf" "$pw/var" /tmp/direct.conf /etc/config/aghmanager)
	check_yaml_route() {
		check_route "$1" "$direct" "$standalone"
		[ "$frontend" = "$(dns_supervisor)" ] && [ "$route" = "$(sha256sum /etc/config/dhcp)" ] &&
			[ "$split" = "$(sha256sum "$conf" "$pw/var" /tmp/direct.conf /etc/config/aghmanager)" ] &&
			[ "$(cat /tmp/pw.calls)" = start ] || fail "Changed DNS routing during $1"
		[ -n "$pid" ] && [ "$pid" = "$(core_pid)" ] &&
			grep -q "^$pid:" "$runtime/querylog-runtime" && [ ! -e "$runtime/querylog-paused" ] ||
			fail "Lost the writer or its query log guard during $1"
	}
	pid=$(core_pid)
	check_yaml_route before-yaml
	for changed in true false; do
		before=$pid
		exec 182<"$yaml"
		request=$(ubus -S call luci.adguardhome get_yaml | ucode -e '
			let y = json(require("fs").stdin.read("all"));
			if (!y.content || !y.sha256) exit(1);
			let content = y.content;
			if (ARGV[0] == "true") {
				content = replace(content, /\n  cache_ttl_max: \d+\n/, "\n  cache_ttl_max: 3541\n");
				if (content == y.content) exit(1);
			}
			printf("%J", { content, sha256: y.sha256 });
		' "$changed") || fail 'Cannot prepare same-port YAML'
		job=$(ubus -S call luci.adguardhome set_yaml "$request" | jsonfilter -e '@.token') ||
			fail 'Same-port YAML job rejected'
		for attempt in $(seq 1 30); do
			reply=$(ubus -S call luci.adguardhome get_yaml_update "{\"token\":\"$job\"}") ||
				fail 'Unable to poll YAML job'
			[ "$(jsonfilter -s "$reply" -e '@.state')" != done ] || break
			sleep 1
		done
		[ "$(jsonfilter -s "$reply" -e '@.ok')" = true ] &&
			[ "$(jsonfilter -s "$reply" -e '@.restarted')" = "$changed" ] &&
			grep -qx '  cache_ttl_max: 3541' "$yaml" || fail "Unexpected YAML result: $reply"
		pid=$(core_pid)
		if [ "$changed" = true ]; then
			[ "$before" != "$pid" ] || fail 'Changed YAML did not replace the writer'
		else
			[ "$before" = "$pid" ] && [ /proc/self/fd/182 -ef "$yaml" ] ||
				fail 'Identical YAML replaced the writer or the file'
		fi
		exec 182<&-
		check_yaml_route "yaml-changed-$changed"
	done

	# Model an SSH edit which passes the port probe but fails --check-config.
	# Check the still-serving writer before putting the good bytes back.
	cp -p "$yaml" /tmp/yaml-good
	sed 's/^  cache_ttl_max: 3541$/  cache_ttl_max: [/' /tmp/yaml-good >"$yaml"
	grep -Fqx '  port: 53335' "$yaml" && grep -Fqx '  cache_ttl_max: [' "$yaml" ||
		fail 'Invalid YAML fixture did not retain the DNS port'
	if "$coordinator" restart; then fail 'Restart accepted malformed YAML'; fi
	check_yaml_route yaml-rejected
	cat /tmp/yaml-good >"$yaml"
	cmp -s /tmp/yaml-good "$yaml" && "$coordinator" install_check || fail 'YAML restoration failed'
	check_yaml_route yaml-restored
)
check_core_loss separate- "$standalone"

# A frozen core still owns its sockets. Stop only the real executable,
# not its supervising jail, and require recovery without replacing the PID.
frozen=$(core_pid)
[ -n "$frozen" ] && [ "/proc/$frozen/exe" -ef /usr/libexec/agh-manager/AdGuardHome ] || fail 'Expected one real core'
kill -STOP "$frozen"
check_route frozen "$isp" "$standalone"
kill -CONT "$frozen"
check_route thawed "$direct" "$standalone"
[ "$(core_pid)" = "$frozen" ] || fail 'Replaced the paused core'

# Hold the real advisory lock through the first early check. A single
# bounded follow-up must repair the handoff without manual reconciliation.
(
	exec 9>"/var/lock/$app.lock"
	/usr/bin/flock -x 9
	kill -STOP "$frozen"
	sleep 5
	grep -Fq "$direct" "$pw/var" || fail 'Changed upstream under the PassWall lock'
)
check_route blocked-pause "$isp" "$standalone"
kill -CONT "$frozen"
check_route blocked-restore "$direct" "$standalone"

# A staged plugin edit must not strand the direct branch on a suspended
# writer. The marker stays committed until the edit is resolved.
uci set aghmanager.luci.memory_writeback_interval=137
pending=$(uci changes aghmanager)
revision=$(sha256sum /etc/config/aghmanager)
kill -STOP "$frozen"
check_route pending-pause "$isp" "$standalone"
[ "$(uci changes aghmanager)" = "$pending" ] &&
	[ "$(sha256sum /etc/config/aghmanager)" = "$revision" ] || fail 'Consumed a pending plugin edit'
kill -CONT "$frozen"
uci revert aghmanager
"$coordinator" reconcile || fail 'Reconciliation after discarding a staged edit'
check_route pending-restored "$direct" "$standalone"
[ "$(core_pid)" = "$frozen" ] || fail 'Replaced the writer after staged edit'

touch /tmp/pw.expect-live
"$coordinator" stop || fail 'AGH stop with separate listener'
[ -f /tmp/pw.saw-live ] || fail 'Stopped AGH before handing off direct DNS'
rm /tmp/pw.expect-live /tmp/pw.saw-live
check_route separate-stop "$isp" "$standalone"
"$coordinator" start || fail 'AGH start with separate listener'
check_route separate-start "$direct" "$standalone"

# The separate listener still needs its own fallback when an administrator
# deliberately stopped system dnsmasq. Only the administrator may restore it.
previous=$(dns_supervisor)
[ -n "$previous" ] || fail 'Missing system dnsmasq before manual stop'
/etc/init.d/dnsmasq stop
# procd can acknowledge deletion before the supervised process has exited.
# Wait only for the original PID, never accept a replacement instance.
for attempt in 1 2 3 4 5 6; do
	state=$(ubus -S call service list '{"name":"dnsmasq"}') || fail 'Lost procd during stop'
	current=$(printf '%s' "$state" | jsonfilter -e '@.dnsmasq.instances[*].pid' || :)
	[ -z "$current" ] && [ ! -d "/proc/$previous" ] && break
	[ -z "$current" ] || [ "$current" = "$previous" ] || fail 'System dnsmasq was restarted'
	[ "$attempt" -lt 6 ] || fail 'System dnsmasq did not stop'
	sleep 1
done
"$coordinator" stop || fail 'AGH stop with system dnsmasq off'
check_route system-off "$isp" "$standalone" manual-stop
/etc/init.d/dnsmasq start
check_route system-restored "$isp" "$standalone"
"$coordinator" start || fail 'AGH restart after manual dnsmasq restoration'
check_route all-restored "$direct" "$standalone"
"$coordinator" install_check || fail 'Health check with separate listener'

# Use the actual LuCI job, not the coordinator's lighter CLI restart.
# service set can return success just before an instance exits. A listening
# core is not evidence either background monitor can perform its job.
guard=/usr/share/luci-app-adguardhome/monitor.sh
[ "$app" = passwall ] || guard=/usr/share/luci-app-adguardhome/querylog-monitor.sh
mv "$guard" "$guard.original"
printf '#!/bin/sh\nexit 42\n' >"$guard"
apply_luci_settings true
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = false ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.indeterminate')" = true ] ||
	fail 'Success with a failed monitor'
degraded=$(ubus -S call luci.adguardhome get_overview '{"poll":true}')
[ "$(jsonfilter -s "$degraded" -e '@.status.monitor_unavailable')" = true ] &&
	[ "$(jsonfilter -s "$degraded" -e '@.status.running')" = true ] ||
	fail 'Missing monitor warning or lost resolver'
if "$coordinator" install_check >/dev/null 2>&1; then fail 'Unhealthy installation passed'; fi
check_route missing-monitor "$direct" "$standalone"
mv "$guard.original" "$guard"
apply_luci_settings true
[ "$(jsonfilter -s "$settings_result" -e '@.ok')" = true ] &&
	[ "$(jsonfilter -s "$settings_result" -e '@.restarted')" = true ] ||
	fail 'Unable to recover monitors with Force Apply'
"$coordinator" install_check || fail 'Monitor health after Force Apply'
healthy=$(ubus -S call luci.adguardhome get_overview '{"poll":true}')
[ "$(jsonfilter -s "$healthy" -e '@.status.running')" = true ] &&
	[ -z "$(jsonfilter -s "$healthy" -e '@.status.monitor_unavailable' || :)" ] ||
	fail 'Stale monitor warning after recovery'
check_route recovered-monitor "$direct" "$standalone"

# After the final force-apply notification settles, change the policy between
# the installed worker's UCI snapshot and the last committed owner check.
sleep 2
cp "/etc/config/$app" /test/pw-saved
cp /etc/config/dhcp /test/dhcp-saved
case "$app" in
	passwall) mode_key=direct_dns_mode ;;
	passwall2) mode_key=direct_dns_protocol ;;
esac
calls=$(wc -l </tmp/pw.calls)
cp "$pw/var" /tmp/before-edit
sed 's/127\.0\.0\.1#53335/127.0.0.3#53/g' /tmp/before-edit >"$pw/var"
(
	set +e
	set -- '' 53335
	sleep() { :; }
	uci() {
		local rc=0
		/sbin/uci "$@" || rc=$?
		case "$*" in
			*managed_dnsmasq_upstream)
				/sbin/uci set "$app.@global[0].$mode_key=udp" &&
					/sbin/uci commit "$app" || return 2 ;;
		esac
		return "$rc"
	}
	. /usr/share/luci-app-adguardhome/passwall.sh
)
[ "$(uci -q get "$app.@global[0].$mode_key")" = udp ] || fail 'Missing concurrent manual DNS edit'
[ "$(wc -l </tmp/pw.calls)" = "$calls" ] || fail 'Restarted after manual DNS selection'
mv /tmp/before-edit "$pw/var"
uci delete "$app.@global[0].$mode_key"
uci commit "$app"
check_route concurrent-edit "$direct" "$standalone"

# A CLI revert does not reload the service. Several notifications can
# arrive while the cache still contains the endpoint from the first one.
worker=/usr/share/luci-app-adguardhome/passwall.sh
lease="/var/lock/AdGuardHome-$app.edit"
uci set "$app.@global[0].test_pending=1"
sed -i 's/127\.0\.0\.1#53335/127.0.0.1#53334/g' "$pw/var"
/bin/sh "$worker" 53334 53336 &
first=$!
for i in 1 2 3 4 5; do
	[ -f "$lease" ] && [ "$(cat "$lease")" = 53334 ] && break
	sleep 1
done
[ -f "$lease" ] && [ "$(cat "$lease")" = 53334 ] || fail 'Missing pending DNS handoff'
/bin/sh "$worker" 53336 53335 &
second=$!
sleep 3
kill -0 "$first" && ! kill -0 "$second" 2>/dev/null || fail 'Did not coalesce pending edits'
wait "$second" || fail 'Could not join pending handoff'
[ "$(wc -l </tmp/pw.calls)" = "$calls" ] || fail 'Restarted with a pending edit'
[ "$(uci -q get "$app.@global[0].test_pending")" = 1 ] || fail 'Lost pending edit'
/usr/bin/flock -xn 7 7>/var/lock/AdGuardHome-passwall.lock || fail 'Held service lock during wait'
/usr/bin/flock -x -w 1 8 8</var/lock/AdGuardHome-integration.lock || fail 'Held coordinator lock during wait'
uci revert "$app.@global[0].test_pending"
check_route reverted-edit "$direct" "$standalone"
wait "$first" || fail 'Pending worker failed'
[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'Expected one DNS handoff'
/usr/bin/flock -xn 4 4<>"$lease" || fail 'Leaked edit lock'

# DHCP edits can preserve the owner while replacing the actual default.
# Stop just the isolated coordinator monitors so they cannot reconcile the
# deliberately changed configuration before this worker has inspected it.
ubus call service delete '{"name":"AdGuardHome"}' >/dev/null
calls=$(wc -l </tmp/pw.calls)
uci delete 'dhcp.@dnsmasq[0].server'
uci add_list 'dhcp.@dnsmasq[0].server=127.0.0.8#10553'
uci commit dhcp
[ -n "$(uci get 'dhcp.@dnsmasq[0].luci_adguardhome_owner')" ] || fail 'Missing owner fixture'
sed -i 's/127\.0\.0\.1#53335/127.0.0.1#53334/g' "$pw/var"
run_changed_default() (
	set +e
	set -- "${1-53334}" "${2-53335}"
	sleep() { :; }
	. "$worker"
)
# Even a queued withdrawal must be canceled when the user turns off
# synchronization. Do not wait for an unrelated pending edit to finish.
: >"$lease"
uci set "$app.@global[0].test_pending=1"
/bin/sh "$worker" 53334 '' &
first=$!
for i in 1 2 3 4 5; do
	[ "$(cat "$lease")" = 53334 ] && break
	sleep 1
done
[ "$(cat "$lease")" = 53334 ] && kill -0 "$first" || fail 'No queued withdrawal'
uci set aghmanager.luci.passwall_sync=0
uci commit aghmanager
for i in 1 2 3 4 5 6 7 8; do
	kill -0 "$first" 2>/dev/null || break
	sleep 1
done
if kill -0 "$first" 2>/dev/null; then fail 'Disabled worker kept waiting'; fi
wait "$first" || fail 'Canceling the old handoff failed'
[ "$(uci get "$app.@global[0].test_pending")" = 1 ] || fail 'Disabling sync consumed an edit'
uci revert "$app.@global[0].test_pending"
# A staged re-enable is not permission to refresh either.
uci set aghmanager.luci.passwall_sync=1
run_changed_default 53334 ''
[ "$(wc -l </tmp/pw.calls)" = "$calls" ] || fail 'Restarted after sync was disabled'
uci commit aghmanager
echo "ok - $app cancels pending withdrawals and ignores staged opt-in"
run_changed_default
grep -Fq '127.0.0.8#10553' "$pw/var" &&
	[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'Failed to retire only the old address'
run_changed_default
[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'Restarted after adopting a user default'
uci add_list 'dhcp.@dnsmasq[0].server=127.0.0.1#53335'
uci commit dhcp
run_changed_default
[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'A secondary server superseded the first default'
# PassWall splits on spaces before skipping domain-only entries.
uci delete 'dhcp.@dnsmasq[0].server'
uci add_list 'dhcp.@dnsmasq[0].server=/lan/127.0.0.2#53'
uci add_list 'dhcp.@dnsmasq[0].server=127.0.0.1#53334 '
uci add_list 'dhcp.@dnsmasq[0].server=127.0.0.1#53335'
uci commit dhcp
sed -i 's/127\.0\.0\.8#10553/127.0.0.1#53334/g' "$pw/var"
run_changed_default
[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'Restarted while user retained the old endpoint'
# A leading space would leave PassWall with an empty automatic address.
uci delete 'dhcp.@dnsmasq[0].server'
uci add_list 'dhcp.@dnsmasq[0].server= 127.0.0.1#53335'
uci commit dhcp
run_changed_default
[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] &&
	grep -Fq '127.0.0.1#53334' "$pw/var" || fail 'Reloaded with an empty automatic address'
# A lone space after a domain-only entry leaves PassWall with no
# default, but PassWall2 would generate a bare port without an address.
uci delete 'dhcp.@dnsmasq[0].server'
uci add_list 'dhcp.@dnsmasq[0].server=/lan/127.0.0.2#53 '
uci commit dhcp
run_changed_default
if [ "$app" = passwall ]; then
	[ "$(wc -l </tmp/pw.calls)" = "$((calls + 2))" ] &&
		grep -Fq "$isp" "$pw/var" || fail 'Skipped valid automatic fallback'
else
	[ "$(wc -l </tmp/pw.calls)" = "$((calls + 1))" ] || fail 'Accepted a bare port'
fi
echo "ok - $app respects a changed DHCP default even with a matching owner"

# The monitors are gone. Exercise the installed worker against the other
# native default-instance cache layouts with the existing restart recorder.
check_handoff() {
	local count
	uci commit "$app"
	cp /tmp/pw.prior "$pw/var"
	count=$(wc -l </tmp/pw.calls)
	run_changed_default "${3-}" "${4-53335}"
	[ "$(wc -l </tmp/pw.calls)" = "$((count + $1))" ] || fail "Unexpected restart count for $2"
}
uci delete 'dhcp.@dnsmasq[0].server'
uci add_list "dhcp.@dnsmasq[0].server=$direct"
uci commit dhcp
uci set "$app.@global[0].direct_dns=192.0.2.100:5353"
if [ "$app" = passwall ]; then
	printf "ENABLED_DEFAULT_ACL='1'\nLOCAL_DNS='192.0.2.53#53'\n" >/tmp/pw.prior
	uci set 'passwall.@global[0].dns_shunt=chinadns-ng'
	check_handoff 1 china-auto
	uci set 'passwall.@global[0].direct_dns_mode=tcp'
	check_handoff 0 china-pinned
	uci set 'passwall.@global[0].dns_shunt=smartdns'
	mkdir -p "$pw/bin"
	ln -s /bin/true "$pw/bin/smartdns"
	check_handoff 1 smart-auto
	uci add_list 'passwall.@global[0].smartdns_direct_dns=192.0.2.99:53'
	check_handoff 0 smart-pinned
	rm "$pw/bin/smartdns"
	if ! command -v smartdns >/dev/null; then
		uci delete 'passwall.@global[0].direct_dns_mode'
		check_handoff 1 smart-missing-auto
		uci set 'passwall.@global[0].direct_dns_mode=tcp'
		check_handoff 0 smart-missing-pinned
	fi

	# These shared fragments have no conf-dir. Check the listener and
	# ownership, including the caller's open descriptors on both paths.
	(
		set +u
		. /lib/functions.sh
		. "$coordinator"
		DNSMASQ_SECTION=split
		mkdir /tmp/dnsmasq.split.d
		fragment=/tmp/dnsmasq.split.d/dnsmasq-passwall.conf
		printf "GLOBAL_DNSMASQ_CONF='%s'\n" "$fragment" >>"$pw/var"
		for helper in chinadns_ng smartdns; do
			listener="$pw/acl/default/$helper.conf"
			case "$helper" in
				chinadns_ng) port=1153; printf 'bind-addr ::\nbind-port 1153\n' >"$listener" ;;
				smartdns) port=11400; printf 'bind [::]:11400@lo\nbind-tcp [::]:11400@lo\n' >"$listener" ;;
			esac
			printf 'server=127.0.0.1#%s\nserver=::1#%s\nall-servers\nno-poll\nno-resolv\n' "$port" "$port" >"$fragment"
			{
				passwall_shared_dns && [ "$PW_SHARED" = passwall ] || fail "Missed shared $helper"
				if [ "$helper" = chinadns_ng ]; then
					sed -i '1i verbose' "$listener"
					passwall_shared_dns || fail 'Missed shared ChinaDNS-NG with logging'
				fi
				sed -i "s/#$port/#12345/g" "$fragment"
				if passwall_shared_dns; then fail "Accepted unrelated $helper port"; fi
				IFS= read -r line && [ "$line" = "server=127.0.0.1#$port" ] &&
					[ "$pw/var" -ef /proc/self/fd/5 ] || fail "Lost caller descriptors for $helper"
			} <"$fragment" 5<"$pw/var"
			rm "$listener"
		done
	)
else
	# TCP pins Xray. The generated node-only file uses every automatic
	# server, while DIRECT_DNS holds only the first one, without an added #53.
	printf 'ENABLED_DEFAULT_ACL="1"\nDIRECT_DNS="192.0.2.53"\nDEFAULT_DNS="192.0.2.53,192.0.2.54"\n' >/tmp/pw.prior
	nodes="$rules/001-server.conf"
	uci set 'passwall2.@global[0].direct_dns_protocol=tcp'
	check_handoff 0 tcp-no-nodes
	echo 'server=/.node.example.org/192.0.2.53#5353' >"$nodes"
	check_handoff 0 tcp-different-target
	printf 'server=/.node.example.org/%s\n' 192.0.2.53 192.0.2.54 >"$nodes"
	check_handoff 1 tcp-auto-nodes
	uci set 'passwall2.@global[0].direct_dns_protocol=udp'
	check_handoff 0 udp-pinned
	uci set 'passwall2.@global[0].direct_dns_protocol=tcp'
	uci delete 'dhcp.@dnsmasq[0].server'
	uci delete 'dhcp.@dnsmasq[0].luci_adguardhome_owner'
	uci commit dhcp
	printf 'ENABLED_DEFAULT_ACL="1"\nDIRECT_DNS="%s"\n' "$direct" >/tmp/pw.prior
	echo "server=/.node.example.org/$direct" >"$nodes"
	check_handoff 1 tcp-nodes-withdrawal 53335 ''
fi
echo "ok - $app refreshes only the default branches using automatic DNS"

# Restore the live automatic layout before removing the manager. APK
# removes its flock dependency too, so a deferred worker alone is unsafe.
cp /test/pw-saved "/etc/config/$app"
cp /test/dhcp-saved /etc/config/dhcp
"/etc/init.d/$app" restart
check_route before-delete "$direct" "$standalone"
[ "$app" != passwall2 ] || "$coordinator" stop
apk --allow-untrusted --network=no --repositories-file /dev/null --repository /test/packages.adb \
	--sync=no del luci-i18n-adguardhome-manager-zh-cn luci-app-adguardhome-manager >/tmp/pw-delete.log 2>&1 ||
	fail 'APK removal with automatic direct DNS'
check_route after-delete "$isp" "$standalone"
if grep -Eq 'exited with error|^ERROR:|Automatic refresh is incomplete' /tmp/pw-delete.log; then
	fail 'Incomplete DNS handoff during APK removal'
fi

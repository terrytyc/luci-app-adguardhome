#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# PassWall builds the automatic direct resolver into the proxy configuration.
# Both init scripts implement reload as a full restart. Run only on a change.

old="$1" new="$2" dispatch="${3:-}"
case "$dispatch" in
	'') case "$old$new" in ''|*[!0-9]*) exit 1 ;; esac ;;
	handoff) [ -z "$new" ] || exit 1; case "$old" in ''|*[!0-9]*) exit 1 ;; esac ;;
	event|switch|retry|remove|probe) ;;
	*) exit 1 ;;
esac

read_direct() {
	local line active=0
	direct=""
	[ -f "$cache" ] && [ ! -L "$cache" ] || return 1
	# These runtime files contain shell assignments. Never source or eval them.
	{
		while IFS= read -r line || [ -n "$line" ]; do
			case "$line" in
				"ENABLED_DEFAULT_ACL='1'"|'ENABLED_DEFAULT_ACL="1"') active=1 ;;
				"$key="*) direct="${line#*=}" ;;
			esac
		done
		# A replacement may only change an unrelated field. Recheck it
		# under the same bounded retry policy as a concurrent UCI edit.
		[ "$cache" -ef /proc/self/fd/0 ] || return 2
	} <"$cache" || return 1
	# An active default ACL can be published before its direct endpoint.
	# Do not acknowledge a withdrawal during that partial rewrite.
	[ "$active" = 1 ] || return 1
	case "$direct" in
		\'*\') direct="${direct#\'}"; direct="${direct%\'}" ;;
		\"*\") direct="${direct#\"}"; direct="${direct%\"}" ;;
		*) direct="" ;;
	esac
	[ -n "$direct" ] || return 2
}

stale_direct() {
	if [ -n "$target" ]; then
		[ "$direct" != "127.0.0.1#$target" ]
	else
		[ -n "$old" ] && [ "$direct" = "127.0.0.1#$old" ]
	fi
}

# 0 = stale, 1 = no action, 2 = temporarily unsafe, 3 = unverified result.
# 4 = an actual saved UCI delta prevents the helper from committing safely.
# 5 = PassWall would select an empty automatic resolver.
# 6 = superseded or delegated to the worker waiting for saved edits.
# Never start a disabled, stopped, ACL-only or manually pinned service.
needs_refresh() {
	local mode transaction result=0 config=/etc/config/aghmanager
	target="$new"
	if [ -n "$dispatch" ] && [ "$dispatch" != probe ] && [ "$dispatch" != handoff ]; then
		if [ ! "$receipt" -ef /proc/self/fd/6 ]; then
			# A sleeping edit owner inherits the merged request. Its
			# target is determined below from the committed owner.
			[ "$deferred" = 1 ] && [ -s "$receipt" ] || return 6
			exec 6<"$receipt"
		fi
		[ "$dispatch" = remove ] || [ ! -e /var/run/luci-app-adguardhome-yaml/removing ] || return 6
	fi
	[ -x "$service" ] || return 1
	# PassWall removes its cache while restarting. Probe its lock without
	# holding it across the service call or delaying the coordinator.
	# A read-only probe may observe the old generation. Only the worker can
	# act on it, after obtaining this lock and reading the endpoints again.
	[ "$dispatch" = probe ] || [ ! -f "$lock" ] || /usr/bin/flock -s -n 9 9<"$lock" || return 2
	if read_direct; then
		[ "$deferred" = 1 ] || stale_direct || return 1
	elif [ "$?" != 2 ]; then
		[ "$attempts" = 0 ] && return 1
		return 3
	elif [ -n "$direct" ]; then
		# Replaced inode, possibly containing a new owner.
		return 2
	else
		# Check the saved policy before waiting on a missing field. A
		# manual resolver or disabled app should not leave a pending event.
		# The final read below always requires a real endpoint to act.
		[ -z "$old" ] || direct="127.0.0.1#$old"
	fi
	[ "$dispatch" = remove ] || [ ! -e /var/run/luci-app-adguardhome-yaml/removing ] || return 2
	# A core-only APK transaction has its own pre-stop gate. A stale marker
	# from an interrupted transaction must not suppress fallback forever.
	if [ "$dispatch" != remove ] && [ -f /var/run/luci-app-adguardhome/apk-core-before ] &&
	   IFS=: read -r mode transaction </var/run/luci-app-adguardhome/apk-core-before &&
	   [ "$mode" = restore ]; then
		case "$transaction" in ''|*[!0-9]*) ;; *) [ ! -d "/proc/$transaction" ] || return 2 ;; esac
	fi
	# A UCI commit replaces the file. Pin the inodes across the reads so
	# a late commit (including an equal-size edit) invalidates the decision.
	# These are read-only descriptors, not locks. Close them before restart.
	[ -f "/etc/config/$pw" ] && [ -f /etc/config/dhcp ] || return 2
	[ -f "$config" ] && [ ! -L "$config" ] || return 1
	{
		config_allows_refresh || result=$?
		[ "$result" != 4 ] || return 4
		# Stop or replacement can remove the runtime cache during UCI reads.
		if [ "$result" = 0 ]; then
			read_direct || return
			stale_direct || return 1
		fi
		[ "/etc/config/$pw" -ef /proc/self/fd/5 ] &&
			[ /etc/config/dhcp -ef /proc/self/fd/6 ] &&
			[ "$config" -ef /proc/self/fd/9 ] &&
			! edits_pending || return 2
	} 5<"/etc/config/$pw" 6</etc/config/dhcp 9<"$config" || return 2
	return "$result"
}

config_allows_refresh() {
	local allowed owner committed changes package port first smartdns=0
	# The helper can commit both packages while regenerating the resolver.
	# Leave edits in other, unrelated UCI packages alone.
	for package in "$pw" dhcp; do
		changes="$(uci -q changes "$package")" || return 2
		if [ -n "$changes" ]; then
			[ ! -s "/tmp/.uci/$package" ] || return 4
			return 2
		fi
	done
	# PW falls back to dnsmasq if first_type cannot find SmartDNS.
	if [ "$pw" = passwall ] && { [ -x /tmp/etc/passwall/bin/smartdns ] || command -v smartdns >/dev/null; }; then
		smartdns=1
	fi
	# Read the optional settings and the owner from successfully loaded
	# packages. Never treat a read failure as auto mode or a withdrawal.
	allowed="$(/usr/bin/ucode -e '
		import { cursor } from "uci";
		let u = cursor(), app = ARGV[0], section = "@global[0]";
		// Recheck the saved switch even on stop, when DHCP has no owner.
		// Only a valid legacy section with an absent option defaults to on.
		if (!u.load("/etc/config/aghmanager")) exit(2);
		if (u.get("aghmanager", "luci") != "luci") exit(0);
		let sync = u.get("aghmanager", "luci", "passwall_sync") ?? "1";
		if (index(["1", "on", "true", "yes", "enabled"], sync) < 0) exit(0);
		if (!u.load(app) || !u.load("dhcp")) exit(2);
		let mode = u.get(app, section, ARGV[1]);
		if (u.get(app, section, "enabled") !== "1") exit(0);
		if (app == "passwall") {
			let shunt = u.get(app, section, "dns_shunt") ?? "dnsmasq";
			if (shunt == "smartdns" && ARGV[2] != "1") shunt = "dnsmasq";
			if (shunt == "smartdns") {
				// SmartDNS has its own list and ignores direct_dns_mode.
				let list = u.get(app, section, "smartdns_direct_dns") ?? "";
				list = trim(type(list) == "array" ? join(" ", list) : list);
				if (list != "" && list != "nil") exit(0);
				mode = "auto";
			} else if (shunt != "dnsmasq" && shunt != "chinadns-ng") exit(0);
		}
		let nodes = app == "passwall2" && mode == "tcp";
		if (!nodes && mode !== null && mode !== "" && mode !== "auto") exit(0);
		let owner = u.get("dhcp", "@dnsmasq[0]", "luci_adguardhome_owner") ?? "";
		if (type(owner) != "string") exit(2);
		// Both apps use the first server without a domain selector.
		// A DHCP edit can change that server without clearing our marker.
		function first_server(servers) {
			let blank = false;
			for (let item in type(servers) == "array" ? servers : [servers]) {
				for (let server in split(item, " ")) {
					if (index(server, "/") >= 0) continue;
					if (blank) return "";
					if (length(server) || app == "passwall2") return server;
					// PassWall treats a lone empty field as no default.
					// PassWall2 appends #53 even to an empty address.
					blank = true;
				}
			}
			return null;
		}
		let first = first_server(u.get("dhcp", "@dnsmasq[0]", "server") ?? []);
		// No default lets PassWall fall back normally. A leading space
		// instead produces an empty first field, even before a valid IP.
		if (first !== null && (!length(first) || index(first, ",") == 0)) {
			print("empty");
			exit(0);
		}
		let local = match(first ?? "", /^127\.0\.0\.1(#([0-9]+))?(,|$)/);
		let port = local ? (local[2] ?? "53") : "";
		print(nodes ? "nodes:" : "auto:", port, ":", owner);
	' "$pw" "$option" "$smartdns")" || return 2
	case "$allowed" in
		auto:*:*) ;;
		nodes:*:*)
			# PW2 pins the core to TCP but resolves node names using AUTO_DNS.
			# Refresh only when the generated node list uses this endpoint.
			local file=/tmp/etc/passwall2/acl/acl_default_dnsmasq.d/001-server.conf line match=0
			[ -f "$file" ] && [ ! -L "$file" ] || return 1
			while IFS= read -r line; do
				case "$line" in server=/.?*/"$direct") match=1; break ;; esac
			done <"$file"
			[ "$match" = 1 ] || return 1
			;;
		empty) return 5 ;;
		*) return 1 ;;
	esac
	allowed="${allowed#*:}"
	first="${allowed%%:*}"
	owner="${allowed#*:}"
	if [ -n "$owner" ]; then
		# Absolute tuples see committed state even if LuCI is editing AGH.
		committed="$(uci -q get /etc/config/aghmanager.luci.managed_dnsmasq_owner)" || return 2
		[ "$owner" = "$committed" ] || return 1
		port="$(uci -q get /etc/config/aghmanager.luci.managed_dnsmasq_upstream)" || return 2
		case "$port" in ''|*[!0-9]*) return 2 ;; esac
		# Several changes may have joined a wait. Use the current port
		# only after verifying that the committed owner is still ours.
		[ "$deferred" = 0 ] || target="$port"
		if [ "$target" = "$port" ] && [ "$first" = "$port" ]; then return 0; fi
	fi
	# A delayed withdrawal can find a new owner. Retire only the old
	# endpoint and only if it is no longer the selected resolver.
	target=""
	[ "$first" != "$old" ] && stale_direct
}

edits_pending() {
	[ -s "/tmp/.uci/$pw" ] || [ -s /tmp/.uci/dhcp ]
}

# Only confirmed saved edits can outlast the ordinary retry budget. Keep
# one sleeping ash per affected app. No helper may commit someone else's
# changes. A CLI revert need not generate a service event.
wait_uci_delta() {
	local status=0 timer="$lease.$$" before after rest warned=0
	/usr/bin/flock -x -n -E 75 4 || status=$?
	case "$status" in 0|75) ;; *) return 2 ;; esac
	# Lock 7 serializes registration and handoff. Remember the endpoint
	# actually being retired, even across A -> B -> stop while editing.
	if [ -n "$old" ] && [ "$direct" = "127.0.0.1#$old" ]; then
		printf '%s\n' "$old" >"$lease" || return 2
	elif [ "$status" = 0 ]; then
		: >"$lease" || return 2
	fi
	[ "$status" = 0 ] || return 6
	# Check once per committed config, not every five seconds. An editor
	# may keep an unrelated pending change open after sync is disabled.
	case "$(uci -q get /etc/config/aghmanager.luci.passwall_sync)" in
		0|off|false|no|disabled) return 1 ;;
	esac
	mkfifo -m 600 "$timer" || return 2
	{
		rm -f "$timer" || return 2
		deferred=1
		exec 7>&-
		while edits_pending; do
			[ -x "$service" ] && [ -f "$0" ] || return 1
			[ -s "$cache" ] && [ /etc/config/aghmanager -ef /proc/self/fd/9 ] || break
			read -r before rest </proc/uptime || return 2
			IFS= read -r -t 5 rest <&3 || :
			read -r after rest </proc/uptime || return 2
			[ $((${after%%.*} - ${before%%.*})) -ge 5 ] || return 2
			if [ "$warned" = 0 ] && edits_pending; then
				logger -t AdGuardHome "Waiting for pending $pw or DHCP edits before checking direct DNS" 4>&- 3>&-
				warned=1
			fi
		done
	} 3<>"$timer" || return 2
	# Keep the edit lock across contention from a slow service restart.
	# Return with lock 7 held to recheck the merged request without a gap.
	exec 7>/var/lock/AdGuardHome-passwall.lock
	/usr/bin/flock -x -w 120 7 || return 2
	[ -f "$0" ] || return 1
	IFS= read -r old <"$lease" || old=""
}

sync_direct() {
	local pw="$1" service="/etc/init.d/$1" cache="/tmp/etc/$1/var" lock="/var/lock/$1.lock"
	local delay option key direct target rc restart_pid attempts=0 wait_limit=30 limit=3
	local delays="0 5 15 30 60 120 240"
	case "$dispatch" in event|switch) limit=4 ;; esac
	[ "$dispatch" != remove ] || { delays="0 1 2"; wait_limit=2; }
	local old="$old" deferred=0 lease="/var/lock/AdGuardHome-$1.edit"
	case "$pw" in
		passwall) key=LOCAL_DNS option=direct_dns_mode ;;
		passwall2) key=DIRECT_DNS option=direct_dns_protocol ;;
	esac
	# The caller still owns the write lock and the old listener. Never
	# queue for the worker lock here: another refresh can be waiting on
	# that same writer. Authorize once and let a slow restart finish in
	# the detached session, serialized with the regular receipt worker.
	if [ "$dispatch" = handoff ]; then
		[ -s "$cache" ] || return 0
		exec 7>/var/lock/AdGuardHome-passwall.lock
		/usr/bin/flock -x -n 7 && needs_refresh || return 0
		( "$service" restart 7>&-; logger -t AdGuardHome "Requested $pw direct DNS refresh before stop" 7>&- ) &
		restart_pid=$!
		/usr/bin/ucode -e 'sleep(180);'
		if kill -0 "$restart_pid" 2>/dev/null; then sleep 1; fi
		return 0
	fi
	# A one-shot read under the coordinator's existing integration lock.
	# No writes, waits or service calls, even on an indeterminate read.
	if [ "$dispatch" = probe ]; then
		needs_refresh && return 0
		case "$?" in 2|4|5) return 0 ;; *) return 1 ;; esac
	fi
	# Wait out maintenance or pending edits without blocking newer events.
	# One shared budget covers failures and successful no-ops.
	for delay in $delays; do
		exec 7>&-
		[ "$delay" = 0 ] || sleep "$delay"
		exec 7>/var/lock/AdGuardHome-passwall.lock
		/usr/bin/flock -x -w "$wait_limit" 7 || continue
		while :; do
			# Dispatch under the read lock so a settings commit cannot
			# slip between the authorization and the fork. The child
			# closes both locks. Never wait on a service under lock 8.
			exec 8</var/lock/AdGuardHome-integration.lock
			rc=0
			if /usr/bin/flock -s -w "$wait_limit" 8; then
				needs_refresh || rc=$?
			else
				rc=2
			fi
			if [ "$rc" = 0 ]; then
				"$service" restart 6<&- 7>&- 8<&- &
				restart_pid=$!
			fi
			exec 8<&-
			[ "$rc" = 4 ] || break
			[ "$dispatch" != remove ] || return 1
			rc=0
			[ ! -L "$lease" ] || { rc=2; break; }
			{ wait_uci_delta || rc=$?; } 4<>"$lease" 9</etc/config/aghmanager || rc=2
			[ "$rc" = 0 ] || break
		done
		case "$rc" in
			1) return 0 ;;
			2) continue ;;
			3) return 1 ;;
			6) return 6 ;;
			5)
				logger -t AdGuardHome "Skipped $pw restart: empty automatic DNS address. Check spacing in dhcp.@dnsmasq[0].server." 7>&-
				[ -n "$dispatch" ] || return 0
				return 1 ;;
		esac
		attempts=$((attempts + 1))
		wait "$restart_pid" || rc=$?
		logger -t AdGuardHome "Requested $pw restart after the automatic direct DNS upstream changed"
		# Success can mean busy, and a failure can leave a fresh cache.
		# Revalidate all gates after backoff, even if the cache vanished.
		if read_direct && ! stale_direct; then
			[ "$rc" = 0 ] || logger -t AdGuardHome "$pw restart returned $rc after updating direct DNS. Check the service."
			return 0
		fi
		# One last delayed recovery also covers a stopped coordinator
		# with no further monitoring events. No persistent polling.
		[ "$attempts" -lt "$limit" ] || return 1
	done
	return 1
}

process_receipt() {
	local old new rc=0
	read -r old new <&6 || return 1
	case "$old$new" in ''|*[!0-9]*) return 1 ;; esac
	[ "$old" != 0 ] || old=""
	[ "$new" != 0 ] || new=""
	# Pin before delaying. An earlier event must not shorten a subsequent
	# managed switch's grace period or repeat an already completed handoff.
	case "$dispatch" in
		switch) sleep 6 ;;
		event|retry) sleep 1 ;;
	esac
	[ "$receipt" -ef /proc/self/fd/6 ] || return 0
	sync_direct "$1" || rc=$?
	[ "$rc" != 6 ] || return 0
	[ "$rc" = 0 ] || return 1
	# The coordinator publishes replacements only under the write lock.
	# Do not acknowledge another operation that arrived during restart.
	{
		/usr/bin/flock -s -w 3 8 || return 1
		[ ! "$receipt" -ef /proc/self/fd/6 ] || rm -f "$receipt"
	} 8</var/lock/AdGuardHome-integration.lock
}

refresh_running() {
	local receipt="/var/run/luci-app-adguardhome/$1-pending"
	if [ -n "$dispatch" ]; then
		[ -s "$receipt" ] && [ ! -L "$receipt" ] || return 0
		process_receipt "$1" 6<"$receipt" && return 0
	else
		[ -s "/tmp/etc/$1/var" ] || [ -f "/var/lock/$1.lock" ] || return 0
		sync_direct "$1" && return 0
	fi
	logger -t AdGuardHome "Check $1 direct DNS, automatic refresh failed or changes are pending"
	[ "$dispatch" != remove ]
}

case "$dispatch" in
	handoff)
		sync_direct passwall 7>&-
		sync_direct passwall2 7>&-
		exit 0 ;;
	probe)
		[ -n "$new" ] || exit 1
		sync_direct passwall || sync_direct passwall2
		exit $? ;;
	remove)
		result=0
		refresh_running passwall || result=1
		refresh_running passwall2 || result=1
		exit "$result" ;;
	'') sleep 1 ;;
esac
if [ -s /tmp/etc/passwall/var ] && [ -s /tmp/etc/passwall2/var ]; then
	refresh_running passwall &
else
	refresh_running passwall
fi
refresh_running passwall2

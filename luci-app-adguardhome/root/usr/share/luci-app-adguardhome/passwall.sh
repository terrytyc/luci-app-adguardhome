#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# PassWall builds the automatic direct resolver into the proxy configuration.
# Both init scripts implement reload as a full restart. Run only on a change.

old="$1" new="$2"
case "$old$new" in ''|*[!0-9]*) exit 1 ;; esac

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
	case "$direct" in
		\'*\') direct="${direct#\'}"; direct="${direct%\'}" ;;
		\"*\") direct="${direct#\"}"; direct="${direct%\"}" ;;
		*) return 1 ;;
	esac
	[ "$active" = 1 ] && [ -n "$direct" ]
}

stale_direct() {
	if [ -n "$target" ]; then
		[ "$direct" != "127.0.0.1#$target" ]
	else
		[ -n "$old" ] && [ "$direct" = "127.0.0.1#$old" ]
	fi
}

# 0 = stale, 1 = no action, 2 = temporarily unsafe, 3 = unverified result.
# Never start a disabled, stopped, ACL-only or manually pinned service.
needs_refresh() {
	local mode transaction result=0
	target="$new"
	[ -x "$service" ] || return 1
	# PassWall removes its cache while restarting. Probe its lock without
	# holding it across the service call or delaying the coordinator.
	[ ! -f "$lock" ] || /usr/bin/flock -s -n 9 9<"$lock" || return 2
	read_direct || {
		[ "$?" != 2 ] || return 2
		[ "$attempts" = 0 ] && return 1
		return 3
	}
	stale_direct || return 1
	[ ! -e /var/run/luci-app-adguardhome-yaml/removing ] || return 2
	# A core-only APK transaction has its own pre-stop gate. A stale marker
	# from an interrupted transaction must not suppress fallback forever.
	if [ -f /var/run/luci-app-adguardhome/apk-core-before ] &&
	   IFS=: read -r mode transaction </var/run/luci-app-adguardhome/apk-core-before &&
	   [ "$mode" = restore ]; then
		case "$transaction" in ''|*[!0-9]*) ;; *) [ ! -d "/proc/$transaction" ] || return 2 ;; esac
	fi
	# A UCI commit replaces the file. Pin both inodes across the reads so
	# a late commit (including an equal-size edit) invalidates the decision.
	# These are read-only descriptors, not locks. Close them before restart.
	[ -f "/etc/config/$pw" ] && [ -f /etc/config/dhcp ] || return 2
	{
		config_allows_refresh || result=$?
		# Stop or replacement can remove the runtime cache during UCI reads.
		if [ "$result" = 0 ]; then
			read_direct || return
			stale_direct || return 1
		fi
		[ "/etc/config/$pw" -ef /proc/self/fd/5 ] &&
			[ /etc/config/dhcp -ef /proc/self/fd/6 ] &&
			[ ! -s "/tmp/.uci/$pw" ] && [ ! -s /tmp/.uci/dhcp ] || return 2
	} 5<"/etc/config/$pw" 6</etc/config/dhcp || return 2
	return "$result"
}

config_allows_refresh() {
	local allowed owner changes package
	# The helper can commit both packages while regenerating the resolver.
	# Leave edits in other, unrelated UCI packages alone.
	for package in "$pw" dhcp; do
		changes="$(uci -q changes "$package")" && [ -z "$changes" ] || return 2
	done
	# Read the optional settings and the owner from successfully loaded
	# packages. Never treat a read failure as auto mode or a withdrawal.
	allowed="$(/usr/bin/ucode -e '
		import { cursor } from "uci";
		let u = cursor(), app = ARGV[0], section = "@global[0]";
		if (!u.load(app) || !u.load("dhcp")) exit(2);
		let mode = u.get(app, section, ARGV[1]);
		if (u.get(app, section, "enabled") !== "1" ||
		    (mode !== null && mode !== "" && mode !== "auto") ||
		    (app == "passwall" && (u.get(app, section, "dns_shunt") ?? "dnsmasq") !== "dnsmasq"))
			exit(0);
		let owner = u.get("dhcp", "@dnsmasq[0]", "luci_adguardhome_owner") ?? "";
		if (type(owner) != "string") exit(2);
		print("auto:", owner);
	' "$pw" "$option")" || return 2
	case "$allowed" in auto:*) owner="${allowed#auto:}" ;; *) return 1 ;; esac
	if [ -n "$owner" ]; then
		# Absolute tuples see committed state even if LuCI is editing AGH.
		[ -n "$new" ] && [ "$owner" = "$(uci -q get /etc/config/adguardhome.luci.managed_dnsmasq_owner)" ] &&
			[ "$new" = "$(uci -q get /etc/config/adguardhome.luci.managed_dnsmasq_upstream)" ] || return 1
	else
		# A port change followed immediately by stop can leave the first
		# port in the cache. Only withdraw an endpoint owned by this event.
		target=""
		stale_direct || return 1
	fi
}

sync_direct() {
	local pw="$1" service="/etc/init.d/$1" cache="/tmp/etc/$1/var" lock="/var/lock/$1.lock"
	local delay option key direct target rc attempts=0
	case "$pw" in
		passwall) key=LOCAL_DNS option=direct_dns_mode ;;
		passwall2) key=DIRECT_DNS option=direct_dns_protocol ;;
	esac
	# Wait out maintenance or pending edits without blocking newer events.
	# One shared budget covers failures and successful no-ops.
	for delay in 0 5 15 30 60 120 240; do
		exec 7>&-
		[ "$delay" = 0 ] || sleep "$delay"
		exec 7>/var/lock/AdGuardHome-passwall.lock
		/usr/bin/flock -x -w 30 7 || continue
		# Serialize the final check against the coordinator, but never hold
		# its lock while calling another service.
		exec 8</var/lock/AdGuardHome-integration.lock
		/usr/bin/flock -s -w 30 8 || { exec 8<&-; continue; }
		rc=0
		needs_refresh || rc=$?
		exec 8<&-
		case "$rc" in
			1) return 0 ;;
			2) continue ;;
			3) return 1 ;;
		esac
		attempts=$((attempts + 1))
		"$service" restart 7>&- || rc=$?
		logger -t AdGuardHome "Requested $pw restart after the automatic direct DNS upstream changed"
		# Success can mean busy, and a failure can leave a fresh cache.
		# Revalidate all gates after backoff, even if the cache vanished.
		if read_direct && ! stale_direct; then
			[ "$rc" = 0 ] || logger -t AdGuardHome "$pw restart returned $rc after updating direct DNS. Check the service."
			return 0
		fi
		[ "$attempts" -lt 3 ] || return 1
	done
	return 1
}

# Debounce quick stop/start pairs, and serialize overlapping notifications.
sleep 1
for name in passwall passwall2; do
	[ -s "/tmp/etc/$name/var" ] || [ -f "/var/lock/$name.lock" ] || continue
	sync_direct "$name" || logger -t AdGuardHome "Check $name direct DNS, automatic refresh failed or changes are pending"
done

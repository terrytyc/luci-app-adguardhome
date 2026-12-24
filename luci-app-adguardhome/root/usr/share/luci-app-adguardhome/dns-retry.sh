#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Short same-port restarts only. Never change the system resolver, PassWall,
# WAN policy or cached answers. No secondary upstream, even on timeout.
set -eu
umask 077
port=$1
case "$port" in ''|0*|*[!0-9]*) exit 1 ;; esac
[ "$port" -gt 0 ] && [ "$port" -le 65535 ] || exit 1
command -v nft >/dev/null || exit 1
# Serialize across a killed coordinator and its successor. The deadline
# process inherits the lock until both directions are inactive.
exec 9>>/var/lock/AdGuardHome-dns-retry.lock
# A second restart can arrive while the last replies are draining. The
# caller still has a running core here. Never wait behind a stuck helper.
/usr/bin/flock -w 1 -x 9 || exit 1
listen=$((20000 + $$ % 10000))
source=$((listen + 1))
[ "$port" != "$listen" ] && [ "$port" != "$source" ] || exit 1
# Keep both ports out of the ephemeral range, and refuse any occupied pair.
read -r low _ <<-EOF
	$(cat /proc/sys/net/ipv4/ip_local_port_range)
EOF
[ "$source" -lt "$low" ] || exit 1
pattern="$(printf ':(%04X|%04X) ' "$listen" "$source")"
if grep -Eq "$pattern" /proc/net/udp /proc/net/tcp; then exit 1; else [ "$?" = 1 ] || exit 1; fi

dir="$(mktemp -d /tmp/agh-dns-retry.XXXXXX)"
cd "$dir"
table="agh_dns_retry_${dir##*.}"
child="" armed=0 timer=""
cleanup() {
	trap - EXIT
	exec >/dev/null
	trap '' HUP INT TERM
	# Never leave an active rule pointing to a port we just closed.
	if [ "$armed" = 1 ] && ! nft delete table ip "$table"; then
		sleep 3
	fi
	if [ -n "$child" ]; then
		kill "$child" 2>/dev/null || :
		wait "$child" || :
	fi
	if [ -n "$timer" ]; then
		printf 'cancel\n' >&7
		wait "$timer" || :
	fi
	rm -f pid done clock
	rmdir "$dir" || :
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkfifo -m 600 done clock
exec 8<>done 7<>clock
# The launcher placed us in a new session. A stuck nft, KILL of this
# shell or a stuck forwarder must not orphan the sockets. Never signal
# a process group unless we are its session leader.
read -r _ _ _ _ pgid sid _ </proc/$$/stat
[ "$pgid:$sid" = "$$:$$" ] || exit 1
(
	trap '' HUP INT TERM
	if IFS= read -r -t 1 state <&7; then
		[ "$state" = armed ] || exit 0
		IFS= read -r -t 8 state <&7 && exit 0
	fi
	# Keep the session alive through the last signal. Even a wedged
	# ruleset command must not block the process-group deadline.
	(nft delete table ip "$table" || :; rm -f pid done clock; rmdir "$dir") &
	ucode -e 'sleep(150);'
	kill -KILL "-$$"
) 8>&- >/dev/null 2>&1 &
timer=$!
# Use separate loopback-only sockets. The fixed upstream source is exempt
# from the request rewrite. A missing/busy port disables this optimization.
/usr/sbin/dnsmasq -k -C /dev/null --no-resolv --no-hosts --cache-size=0 \
	--bind-interfaces --listen-address=127.0.0.1 --port="$listen" \
	--server="127.0.0.1#$port@127.0.0.1#$source" --fast-dns-retry=100,3800 \
	--pid-file="$dir/pid" --log-facility=- 7>&- 8>&- 9>&- >/dev/null 2>&1 &
child=$!
for ms in 10 30 60; do
	[ ! -s pid ] || break
	ucode -e 'sleep(int(ARGV[0]));' "$ms"
done
read -r pid <pid
[ "$pid" = "$child" ] && kill -0 "$child" || exit 1
# Stateless port rewrites before conntrack avoid sticky redirects after the
# job. Both directions expire in-kernel even if this process is killed.
armed=1
nft -f - 9>&- <<-EOF
	create table ip $table
	add set ip $table ports { type inet_service; flags timeout; }
	add element ip $table ports { $port timeout 2500ms, $listen timeout 7s }
	add chain ip $table loop { type filter hook output priority -310; policy accept; }
	add rule ip $table loop oifname lo ip saddr 127.0.0.1 ip daddr 127.0.0.1 udp sport != $source udp dport $port udp dport @ports udp dport set $listen
	add rule ip $table loop oifname lo ip saddr 127.0.0.1 ip daddr 127.0.0.1 udp sport $listen udp sport @ports udp sport set $port
EOF
printf 'armed\n' >&7
printf '%s\n' "$dir"
exec >/dev/null
# Listener readiness does not imply that upstream replies have arrived.
# Stop redirecting new requests, but let the old socket and reply mapping
# drain asynchronously within the original seven-second kernel lifetime.
if IFS= read -r -t 6 state <&8 && [ "$state" = done ]; then
	# The request element may already have expired after 2.5 seconds.
	nft delete element ip "$table" ports "{ $port }" 9>&- 2>/dev/null || :
	IFS= read -r -t 1 ignored <&8 || :
else
	# No coordinator, or a late signal. Keep the last second of replies.
	sleep 1
fi

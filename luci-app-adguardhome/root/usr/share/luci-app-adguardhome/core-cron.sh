#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# install/remove are package hooks. Only the serialized core manager changes
# the policy. Recheck it even for a job already queued by crond.
umask 077
set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
BASE=/etc/luci-app-adguardhome-core
TAB=/etc/crontabs/root
CRON=/etc/init.d/cron
ENTRY='* * * /bin/sh /usr/share/luci-app-adguardhome/core-manager.sh scheduled # luci-app-adguardhome'

valid_time() {
	case "$1" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) return 0 ;; *) return 1 ;; esac
}
policy() {
	MODE=auto_on AT=04:00
	if [ -e "$BASE/no-auto" ] || [ -L "$BASE/no-auto" ]; then MODE=auto_off; return 0; fi
	if [ -e "$BASE/schedule" ] || [ -L "$BASE/schedule" ]; then
		# Match the RPC's private-file checks and reject a torn record.
		set -- $(ls -ldn "$BASE/schedule")
		[ "$1:$2:$3:$4" = "-rw-------:1:0:0" ] && [ "$5" -le 18 ] &&
			IFS= read -r raw <"$BASE/schedule" && [ "$5" -eq "$((${#raw}+1))" ] || return 1
		MODE=${raw%% *} AT=${raw#* }
		valid_time "$AT" || return 1
		case "$MODE" in auto_on|auto_update) ;; *) return 1 ;; esac
	fi
}
clock_fields() {
	# Force decimal even for 08 and 09 in BusyBox ash.
	H=$((1${AT%:*}-100)) M=$((1${AT#*:}-100))
}
window() {
	[ "$MODE" != auto_off ] || return 1
	clock_fields
	set -- $(date '+%s %H %M %S')
	[ "$#" = 4 ] || return 1
	delta=$(( ((1$2-100-H)*60 + 1$3-100-M + 1440) % 1440 ))
	[ "$delta" -lt 60 ] || return 1
	# A manual check never consumes this window. Identify a window by its
	# start, including one spanning midnight.
	echo "$MODE $AT $(($1-delta*60-(1$4-100)))"
}
line() {
	clock_fields
	hours=$H
	[ "$M" -lt 20 ] || hours="$H,$(((H+1)%24))"
	echo "$M,$(((M+20)%60)),$(((M+40)%60)) $hours $ENTRY"
}
reconcile() (
	local desired="" file="$TAB" tmp
	if [ "$MODE" = auto_off ]; then
		[ -e "$TAB" ] || [ -L "$TAB" ] || return 0
	else
		desired=$(line)
		[ -d "${TAB%/*}" ] || mkdir -m 0755 "${TAB%/*}" || return 1
	fi
	[ ! -L "${TAB%/*}" ] && [ ! -L "$TAB" ] || return 1
	exec 6<"${TAB%/*}" || return 1
	flock -xn 6 || return 1
	if [ -e "$TAB" ]; then
		[ -f "$TAB" ] || return 1
	else
		file=/dev/null
	fi
	# A normal reinstall, or switching between checking and updating at
	# the same hour, must not even stage a copy of the root crontab.
	awk -v entry="$ENTRY" -v desired="$desired" '
		{ cmd=$0; sub(/^[0-9,]+ [0-9,]+ /, "", cmd)
		  if (cmd == entry) { count++; if ($0 == desired) found=1 } }
		END { exit desired == "" ? count != 0 : !(count == 1 && found) }
	' "$file" && return 0
	# Restrict replacement to the exact command and marker we own. Stream
	# through cat so a full flash cannot publish a partial crontab.
	tmp=$(mktemp "${TAB%/*}/.agh.XXXXXX") || return 1
	trap 'rm -f "$tmp"' EXIT
	awk -v entry="$ENTRY" -v desired="$desired" '
		{ cmd=$0; sub(/^[0-9,]+ [0-9,]+ /, "", cmd); if (cmd != entry) print }
		END { if (desired != "") print desired }
	' "$file" | cat >"$tmp" || return 1
	mv -f "$tmp" "$TAB" || return 1
	# BusyBox observes directory mtime. Notify it explicitly too, in
	# case two edits fall within a single filesystem timestamp tick.
	if pidof crond >/dev/null && [ ! -L "${TAB%/*}/cron.update" ] &&
	   { [ ! -e "${TAB%/*}/cron.update" ] || [ -f "${TAB%/*}/cron.update" ]; }; then
		echo root >>"${TAB%/*}/cron.update" || :
	fi
	return 0
)
stage=
case "$1" in
	window) policy && window; exit $? ;;
	install) policy || exit 1 ;;
	remove) MODE=auto_off ;;
	set)
		current=
		if policy; then current="$MODE $AT"; fi
		MODE=$2 AT=$3
		valid_time "$AT" || exit 1
		case "$MODE" in
			auto_off)
				# Disarm even a stale, already queued job before touching the
				# shared file. Keep the previous clock for re-enabling.
				[ -f "$BASE/no-auto" ] || (set -C; : >"$BASE/no-auto") || exit 1 ;;
			auto_on|auto_update)
				if [ "$current" != "$MODE $AT" ]; then
					stage=$(mktemp "$BASE/.schedule.XXXXXX") || exit 1
					trap 'rm -f "$stage"' EXIT
					printf '%s %s\n' "$MODE" "$AT" >"$stage" || exit 1
					# Revoking installation permission wins even if editing
					# the table later fails. New permission is granted last.
					if [ "$MODE" = auto_on ]; then
						mv -f "$stage" "$BASE/schedule" || exit 1
						stage=
						trap - EXIT
					fi
				fi ;;
			*) exit 1 ;;
		esac ;;
	*) exit 1 ;;
esac
reconcile || exit 1
if [ "$1" = set ] && [ "$MODE" != auto_off ]; then
	[ -z "$stage" ] || mv -f "$stage" "$BASE/schedule" || exit 1
	rm -f "$BASE/no-auto" || exit 1
fi
# OpenWrt skips crond at boot when no crontabs exist. Start it only if
# enabled by the administrator. Never restart it or stop other cron jobs.
if [ "$MODE" != auto_off ] && [ -x "$CRON" ] && ! pidof crond >/dev/null &&
   "$CRON" enabled; then
	"$CRON" start 8>&- 9>&- || :
fi
exit 0

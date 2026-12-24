#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail
source_dir=$(cd -- "$(dirname -- "$0")"/../../luci-app-adguardhome/root/usr/share && pwd -P)
share=$source_dir/luci-app-adguardhome
t=$(mktemp -d /tmp/agh-cron-test.XXXXXX)
trap 'rm -rf -- "$t"' EXIT
export FIXTURE=$t
mkdir -m 0700 "$t/base" "$t/run" "$t/tools"
mkdir "$t/etc"
tab=$t/etc/crontabs/root
cron() { busybox ash "$t/core-cron.sh" "$@"; }
clock() { echo "$*" >"$t/clock"; }
# Only local copies use a synthetic clock, init script and release transport.
for script in core-cron.sh core-manager.sh core-snapshot.uc core-trust.uc ram-runtime.uc; do
	sed -e "s|/etc/luci-app-adguardhome-core|$t/base|g" \
	    -e "s|/etc/crontabs/root|$tab|g" -e "s|/etc/init.d/cron|$t/etc/cron|g" \
	    -e "s|/var/run/luci-app-adguardhome-core|$t/run|g" \
	    -e "s|/var/run/luci-app-adguardhome|$t/other|g" \
	    -e "s|/tmp/luci-app-adguardhome-memory|$t/memory|g" \
	    -e "s|/usr/libexec/agh-manager|$t/managed|g" \
	    -e "s|/etc/init.d/AdGuardHome|$t/service|g" \
	    -e "s|/usr/bin/ucode|$t/tools/ucode|g" \
	    -e "s|-rw-------:1:0:0|-rw-------:1:$EUID:$(id -g)|g" \
	    -e "s|mktemp |$t/tools/mktemp |g" \
	    -e "s|pidof crond|$t/tools/pidof crond|g" -e "s|date +|$t/tools/date +|g" \
	    -e "s|date '+|$t/tools/date '+|g" -e "s|uci -q|$t/tools/uci -q|g" \
	    -e "s|logger -t|$t/tools/logger -t|g" -e "s|\\<sync\\>|$t/tools/sync|g" \
	    -e "s|/usr/share/luci-app-adguardhome|$t|g" \
	    -e 's|/bin/sh "$CRON"|busybox ash "$CRON"|g' \
	    "$share/$script" >"$t/$script"
done
cat >"$t/tools/mktemp" <<'SH'
#!/bin/sh
if [ -e "$FIXTURE/full" ]; then
	case "$1" in
		"$FIXTURE"/etc/crontabs/*)
			name="$FIXTURE/etc/crontabs/.agh.full"
			ln -s /dev/full "$name" || exit 1
			echo "$name"
			exit ;;
	esac
fi
exec /usr/bin/mktemp "$@"
SH
cat >"$t/tools/date" <<'SH'
#!/bin/sh
exec /bin/date -u -d "$(cat "$FIXTURE/clock")" "$@"
SH
cat >"$t/tools/pidof" <<'SH'
#!/bin/sh
test -f "$FIXTURE/crond"
SH
cat >"$t/etc/cron" <<'SH'
#!/bin/sh
case "$1" in
	enabled) test -e "$FIXTURE/enabled" ;;
	start) echo start >>"$FIXTURE/crond" ;;
	*) touch "$FIXTURE/unexpected"; exit 1 ;;
esac
SH
chmod +x "$t/tools/"* "$t/etc/cron"
cron remove
[[ ! -e $tab ]]
touch "$t/base/no-auto"
cron install
[[ ! -e $tab ]]
rm "$t/base/no-auto"
cron install
grep -q '^0,20,40 4 ' "$tab"
[[ ! -e $t/crond ]]
cp "$tab" "$t/entry"
cat >"$t/other-jobs" <<'TABLE'
# root jobs
0 5 * * * service example run

20 4 * * * echo scheduled # luci-app-adguardhome
TABLE
cat "$t/other-jobs" "$t/entry" "$t/entry" >"$tab"
touch "$t/enabled"
cron install
cron install
cmp "$tab" <(cat "$t/other-jobs" "$t/entry")
[[ $(cat "$t/crond") = start && ! -e $t/unexpected ]]
for invalid in 9:45 24:00 23:60 08:8 '04:00 *' $'04:00\n'; do
	if cron set auto_update "$invalid"; then exit 1; fi
done
[[ ! -e $t/base/schedule ]]
cron set auto_update 09:08
grep -q '^8,28,48 9 ' "$tab"
clock '2026-01-01 09:08:00'
printf 'auto_update 09:08' >"$t/base/schedule"
if cron window; then exit 1; fi
printf 'auto_update 09:08\nignored\n' >"$t/base/schedule"
if cron window; then exit 1; fi
cron set auto_update 09:08
chmod 0644 "$t/base/schedule"
if cron window; then exit 1; fi
cron set auto_update 09:08
[[ $(cron window) = 'auto_update 09:08 '* ]]
touch "$t/full"
cp "$tab" "$t/before"
cron install
cron set auto_on 09:08
cron set auto_update 09:08
if cron set auto_update 09:09 2>/dev/null; then exit 1; fi
[[ $(cron window) = 'auto_update 09:08 '* ]]
if cron set auto_on 09:09 2>/dev/null; then exit 1; fi
clock '2026-01-01 09:09:00'
[[ $(cron window) = 'auto_on 09:09 '* ]]
if cron set auto_off 09:09 2>/dev/null; then exit 1; fi
if cron window; then exit 1; fi
cmp "$tab" "$t/before"
[[ ! -L $t/etc/crontabs/.agh.full && -e $t/base/no-auto ]]
rm "$t/full"
echo 'ok - torn policy, full flash, no-op repairs and revocation despite a stale crontab'
cron set auto_update 23:59
grep -q '^59,19,39 23,0 ' "$tab"
clock '2026-01-01 23:58:59'
if cron window; then exit 1; fi
clock '2026-01-01 23:59:05'
window=$(cron window)
clock '2026-01-02 00:39:07'
[[ $(cron window) = "$window" && $window = 'auto_update 23:59 '* ]]
clock '2026-01-02 00:59:00'
if cron window; then exit 1; fi
cron set auto_off 23:59
cron install
cmp "$tab" "$t/other-jobs"
cron set auto_on 04:00
cron remove
cmp "$tab" "$t/other-jobs"
rm "$tab"
ln -s "$t/other-jobs" "$tab"
if cron install; then exit 1; fi
rm "$tab"
echo 'ok - cron install, repair, disabled service, opt-out, midnight window and unrelated jobs'

if [[ -z ${UCODE:-} || $EUID != 0 ]] || ! command -v rsync >/dev/null; then
	echo 'SKIP scheduled core switches (need target ucode, rsync and root)'
	exit 0
fi
mkdir -p "$t/work/data" "$t/managed"
echo 'version: fixture' >"$t/work/AdGuardHome.yaml"
echo preserved >"$t/work/data/sentinel"
printf '#!/bin/sh\nexec %q --library-path %q %q -L %q "$@"\n' \
	"$UCODE_LOADER" "$UCODE_LIBRARY_PATH" "$UCODE" "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" >"$t/tools/ucode"
cat >"$t/tools/uci" <<'SH'
#!/bin/sh
case "$*" in
	'-q changes') ;;
	'-q get aghmanager.config.work_dir') echo "$FIXTURE/work" ;;
	'-q get aghmanager.config.config_file') echo "$FIXTURE/work/AdGuardHome.yaml" ;;
	*) exit 1 ;;
esac
SH
cat >"$t/service" <<'SH'
#!/bin/sh
case "$1" in
	isrunning) test -f "$FIXTURE/running" ;;
	start) touch "$FIXTURE/running" ;;
	stop) rm -f "$FIXTURE/running" ;;
	check_config|install_check) ! grep -q ' 1.0.3$' "$FIXTURE/base/active" ;;
	check_work_dir) ;;
	*) exit 1 ;;
esac
SH
cat >"$t/core-release.sh" <<'SH'
#!/bin/sh
tag=$(cat "$FIXTURE/tag")
echo "$1" >>"$FIXTURE/calls"
if [ -e "$FIXTURE/offline" ]; then echo network >&2; exit 1; fi
if [ "$1" = stage ]; then
	[ "$2" = "v$tag" ] || exit 1
	printf '#!/bin/sh\necho "AdGuard Home, version v%s"\n' "$tag" >"$3/AdGuardHome"
	chmod 0755 "$3/AdGuardHome"
	if [ -e "$FIXTURE/revoke" ]; then touch "$FIXTURE/base/no-auto"; fi
fi
echo "v$tag"
SH
for tool in logger sync; do printf '#!/bin/sh\nexit 0\n' >"$t/tools/$tool"; done
chmod +x "$t/tools/"* "$t/service"
manager() { busybox ash "$t/core-manager.sh" "$@"; }
tomorrow() { rm -f "$t/run/scheduled"; : >"$t/calls"; }
clock '2026-01-02 09:08:01'
manager auto_on '' 09:08
# Check that both implementations agree about the generated line.
{
	echo "import { stat, lstat, readfile } from 'fs';"
	echo "const MANAGER_COMMAND = '$t/core-manager.sh';"
	sed -n '/^function maintenance_time(/,/^}/p; /^function cron_installed(/,/^}/p' \
		"$source_dir/rpcd/ucode/luci.adguardhome" |
		sed -e "s|/etc/crontabs/root|$tab|g" -e "s|/etc/rc.d/S50cron|$t/enabled|g"
	echo 'if (!maintenance_time("09:08") || maintenance_time("24:00") || !cron_installed("09:08") || cron_installed("09:09")) exit(1);'
} >"$t/cron-rpc.uc"
"$t/tools/ucode" "$t/cron-rpc.uc"
echo 1.0.1 >"$t/tag"
touch "$t/offline"
if manager scheduled; then exit 1; fi
[[ ! -e $t/run/scheduled ]]
rm "$t/offline"
clock '2026-01-02 09:28:00'
manager scheduled
manager scheduled
[[ $(cat "$t/calls") = $'check\ncheck' ]]
manager auto_update '' 09:08
tomorrow
manager scheduled
bin=$t/managed/AdGuardHome
[[ ! -e $bin && $(cat "$t/calls") = check ]]
printf '#!/bin/sh\ntouch "%s/ran"\n' "$t" >"$bin"
chmod 0755 "$bin"
tomorrow
manager scheduled
[[ ! -e $t/ran && ! -e $t/base/active && $(cat "$t/calls") = check ]]
rm "$bin"
manager install 1.0.1
[[ $(manager version) = 1.0.1 && ! -e $t/running ]]
echo 'ok - schedule status, offline retry, dedupe and refusal to install or adopt missing/untrusted cores'
echo 1.0.2 >"$t/tag"
touch "$t/revoke"
tomorrow
if manager scheduled; then exit 1; fi
[[ $(manager version) = 1.0.1 && ! -e $t/running ]]
rm "$t/base/no-auto" "$t/revoke"
tomorrow
manager scheduled
[[ $(manager version) = 1.0.2 && ! -e $t/running ]]
manager rollback 1.0.1
[[ $(manager version) = 1.0.1 && $(cat "$t/base/hold") = 1.0.2 ]]
tomorrow
manager scheduled
[[ $(cat "$t/calls") = check ]]
touch "$t/running"
manager install 1.0.2
[[ $(manager version) = 1.0.2 && -e $t/running && ! -e $t/base/hold ]]
echo 1.0.3 >"$t/tag"
tomorrow
if manager scheduled; then exit 1; fi
[[ $(manager version) = 1.0.2 && -e $t/running && $(cat "$t/base/hold") = 1.0.3 ]]
tomorrow
manager scheduled
[[ $(cat "$t/calls") = check ]]
echo 1.0.4 >"$t/tag"
tomorrow
manager scheduled
[[ $(manager version) = 1.0.4 && -e $t/running && ! -e $t/base/hold ]]
[[ $(cat "$t/work/data/sentinel") = preserved && ! -e $t/base/transaction ]]
manager auto_off
tomorrow
manager scheduled
[[ ! -s $t/calls && ! -s $tab ]]
echo 'ok - automatic update, cancellation, service intent, failed activation, manual rollback and version hold'

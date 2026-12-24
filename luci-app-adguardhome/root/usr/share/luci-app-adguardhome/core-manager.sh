#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# One writer. The release helper handles networking and authentication, never
# service state. A persistent pre-image is published before the first rename.
umask 077
set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C GOMAXPROCS=1
BASE=/etc/luci-app-adguardhome-core
RUN=/var/run/luci-app-adguardhome-core
JOBS=/var/run/luci-app-adguardhome-yaml
RELEASE=/usr/share/luci-app-adguardhome/core-release.sh
APP=/etc/init.d/AdGuardHome
BIN=/usr/libexec/agh-manager/AdGuardHome
RAM=/tmp/luci-app-adguardhome-memory
NEXT="$BASE/pending"
PREV="$BASE/previous"
MARK="$BASE/transaction"
ACTION="$1"
WANT="$2"
STAGE=""
RESUME=0
RESULT=failed
trust() {
	/usr/bin/ucode /usr/share/luci-app-adguardhome/core-trust.uc
}
if [ "$ACTION" = trusted ]; then
	trust >/dev/null
	exit $?
fi
if [ "$ACTION" = version ]; then
	trust
	exit $?
fi
register() {
	local digest
	digest=$(sha256sum "$BIN") && publish "$BASE/active" "${digest%% *} $1" &&
		[ "$(trust)" = "$1" ]
}

private() {
	[ -d "$1" ] || mkdir -m 0700 "$1" 2>/dev/null || [ -d "$1" ] || return 1
	[ ! -L "$1" ] && [ "$(ls -ldn "$1" | awk '{print $1,$3,$4}')" = "drwx------ 0 0" ]
}

version_ok() {
	printf '%s\n' "$1" | grep -Eq '^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$'
}
version_of() {
	local v
	[ -f "$1" ] && [ ! -L "$1" ] &&
		[ "$(ls -ln "$1" | awk '{print $1,$2,$3,$4}')" = "-rwxr-xr-x 1 0 0" ] || return 1
	v=$("$1" --version 2>/dev/null) || return 1
	v=${v#AdGuard Home, version v}
	version_ok "$v" && echo "$v"
}
newer() {
	awk -v a="$1" -v b="$2" 'BEGIN{
		split(a,x,".");split(b,y,".")
		for(i=1;i<=3;i++) if(x[i]+0!=y[i]+0) exit !(x[i]+0>y[i]+0)
		exit 1
	}'
}
publish() {
	printf '%s\n' "$2" >"$1.new" && mv -f "$1.new" "$1"
}
phase() {
	publish "$RUN/state" "$$ $ACTION $1 -"
}
finish() {
	trap - EXIT HUP INT TERM
	case "$STAGE" in /usr/libexec/agh-manager/.agh-new.??????) rm -rf "$STAGE" ;; esac
	if [ "$RESULT" != ok ]; then
		logger -t AdGuardHome "Managed core $ACTION: $RESULT"
	fi
	publish "$RUN/state" "0 $ACTION idle $RESULT" || exit 1
	[ "$RESULT" = ok ] && exit 0
	exit 1
}
fail() { RESULT="$1"; exit 1; }
release() {
	local out code
	if out=$(/bin/sh "$RELEASE" "$@" 2>"$RUN/release.err"); then
		[ "$out" = "v${out#v}" ] && version_ok "${out#v}" || return 1
		TAG=${out#v}
		return 0
	fi
	code=$(tail -n 1 "$RUN/release.err")
	case "$code" in
		unsupported|network|signature|stale|space|config|unavailable) RESULT="$code" ;;
		*) RESULT=failed ;;
	esac
	return 1
}

# Keep the binary, trust material and rollback snapshots outside the
# unprivileged core's writable jail. Never follow a changed workdir on restore.
paths() {
	WD=$(uci -q get aghmanager.config.work_dir) || return 1
	YAML="$WD/AdGuardHome.yaml"
	[ "$(uci -q get aghmanager.config.config_file)" = "$YAML" ] || return 1
	svc check_work_dir "$WD" && /usr/bin/ucode /usr/share/luci-app-adguardhome/ram-runtime.uc official "$WD" &&
	[ "$(cd -P "$WD" && pwd -P)" = "$WD" ] && [ ! -L "$WD/data" ] &&
		[ -s "$YAML" ] && [ ! -L "$YAML" ] &&
		[ "$(ls -ln "$YAML" | awk '{print $2}')" = 1 ] &&
		{ [ ! -e "$WD/data" ] || [ -d "$WD/data" ]; }
}
svc() {
	AGH_CORE_TRANSACTION=1 "$APP" "$@" 7>&- 8>&- 9>&- >/dev/null 2>&1
}
stopped() {
	local rc=0
	svc isrunning || rc=$?
	{ [ "$rc" = 1 ] || [ "$rc" = 2 ]; } && [ ! -e "$RAM" ]
}
start_again() {
	if [ "$RESUME" = 1 ]; then
		svc start && svc install_check && svc isrunning
	else
		stopped
	fi
}
copy_data() {
	[ ! -L "$2" ] && { [ -d "$2" ] || mkdir -m 0700 "$2"; } &&
		rsync -ac --delete --no-devices --no-specials -- "$1/" "$2/"
}
capture() {
	mkdir -m 0700 "$NEXT" "$NEXT/data" &&
		printf '%s\n' "$WD" >"$NEXT/path" &&
		cp -p "$YAML" "$NEXT/yaml" || return 1
	cp -p "$BIN" "$NEXT/core" && cmp -s "$BIN" "$NEXT/core" &&
		cp -p "$BASE/active" "$NEXT/active" &&
		printf '%s\n' "$OLD" >"$NEXT/version" || return 1
	if [ -d "$WD/data" ]; then
		copy_data "$WD/data" "$NEXT/data" || return 1
	else
		chown 853:853 "$NEXT/data" || return 1
	fi
	(cd "$NEXT" && sha256sum path yaml core active version >sums &&
		find data -type f -print0 | xargs -0 -r sha256sum >>sums)
}
snapshot_ok() {
	[ -d "$1" ] && [ ! -L "$1" ] && [ -s "$1/sums" ] &&
		[ -s "$1/version" ] && [ -d "$1/data" ] && [ ! -L "$1/data" ] &&
		/usr/bin/ucode /usr/share/luci-app-adguardhome/ram-runtime.uc official "$1" &&
		[ "$(cat "$1/path")" = "$WD" ] && (cd "$1" && sha256sum -c sums >/dev/null)
}
restore() {
	local from="$1" tmp
	snapshot_ok "$from" && stopped && paths &&
		[ "$(cat "$from/path")" = "$WD" ] || return 1
	tmp=$(mktemp /usr/libexec/agh-manager/.agh-restore.XXXXXX) || return 1
	cp -p "$from/core" "$tmp" && cmp -s "$from/core" "$tmp" &&
		mv -f "$tmp" "$BIN" || { rm -f "$tmp"; return 1; }
	publish "$BASE/active" "$(cat "$from/active")" && trust >/dev/null || return 1
	tmp=$(mktemp "$WD/.agh-restore.XXXXXX") || return 1
	cp -p "$from/yaml" "$tmp" && mv -f "$tmp" "$YAML" || { rm -f "$tmp"; return 1; }
	copy_data "$from/data" "$WD/data"
}

# Writers, the APK hook and the service share the existing maintenance gate.
# Never hold the configuration lock while waiting on GitHub.
writer_lock() {
	private "$JOBS" && [ ! -L "$JOBS/update.lock" ] || return 1
	exec 8>>"$JOBS/update.lock" || return 1
	flock -xn 8 && [ ! -e "$JOBS/removing" ] && [ ! -e "$JOBS/install-incomplete" ]
}
clean_config() {
	local changes
	changes=$(uci -q changes) && [ -z "$changes" ]
}
space_for_copy() {
	local required free data=0 source="$WD/data"
	[ ! -d "$RAM/work/data" ] || source="$RAM/work/data"
	if [ -d "$source" ]; then
		data=$(du -sk "$source" | awk '{print $1}') || return 1
		[ -n "$data" ] || return 1
	fi
	# Keep room for one atomic temporary binary on a failed switch.
	local size
	size=$(du -k "$BIN" | awk '{print $1}') && [ -n "$size" ] || return 1
	required=$((data+8192+2*size))
	free=$(df -k "$BASE" | awk 'END{print $(NF-2)}')
	[ "$free" -gt "$required" ]
}
cleanup_pending() {
	[ ! -e "$MARK" ] || return 1
	rm -rf "$NEXT" "$BASE/retired"
}
undo() {
	phase restoring || :
	if ! stopped; then svc stop && stopped || return 1; fi
	restore "$NEXT" && sync && start_again && rm -f "$MARK" && sync &&
		cleanup_pending
}
activate() {
	if [ "$ACTION" = rollback ]; then
		restore "$PREV" || return 1
	else
		mv -f "$STAGE/AdGuardHome" "$BIN" && register "$WANT" || return 1
	fi
	[ "$(version_of "$BIN")" = "$WANT" ] || return 1
	phase starting || return 1
	start_again
}
commit() {
	# Moving pending is the commit point. A subsequent crash before the
	# marker is removed can be distinguished from an uncommitted switch.
	[ ! -e "$PREV" ] || mv "$PREV" "$BASE/retired" || return 1
	mv "$NEXT" "$PREV" || return 1
	sync && rm -f "$MARK" && sync && cleanup_pending
}
switch_core() {
	exec 7>>"$RUN/switch.lock"
	flock -xn 7 || fail busy
	writer_lock || fail busy
	clean_config || fail pending
	[ ! -e "$MARK" ] || fail recovery_required
	if [ -e "$BIN" ] || [ -L "$BIN" ]; then
		if ! OLD=$(trust); then
			# Verify-and-adopt is non-destructive. Never run an untrusted file.
			[ "$ACTION" = install ] && [ -f "$BIN" ] && [ ! -L "$BIN" ] &&
				[ "$(ls -ln "$BIN" | awk '{print $1,$2,$3,$4}')" = "-rwxr-xr-x 1 0 0" ] &&
				cmp -s "$BIN" "$STAGE/AdGuardHome" && stopped || fail unmanaged
			register "$WANT" || fail failed
			RESULT=ok
			return
		fi
	else
		# No previous writer or core to roll back. Publish without opening
		# the user's work directory, even if the data disk is not mounted.
		[ "$ACTION" = install ] || fail stale
		stopped || fail recovery_required
		mv -f "$STAGE/AdGuardHome" "$BIN" && register "$WANT" || fail failed
		RESULT=ok
		return
	fi
	paths || fail config
	case "$ACTION" in
		rollback)
			snapshot_ok "$PREV" &&
				[ "$(cat "$PREV/version")" = "$WANT" ] || fail stale ;;
		install)
			newer "$WANT" "$OLD" || fail stale ;;
	esac
	local rc=0
	svc isrunning || rc=$?
	case "$rc" in
		0) RESUME=1; svc install_check || fail config ;;
		1|2) stopped || fail recovery_required ;;
		*) fail unavailable ;;
	esac
	phase preparing || fail failed
	cleanup_pending && space_for_copy || fail space
	if [ "$RESUME" = 1 ]; then
		svc stop && stopped || fail recovery_required
	fi
	if ! capture || ! snapshot_ok "$NEXT" || ! sync ||
	   ! publish "$MARK" "$ACTION" || ! sync; then
		[ ! -e "$MARK" ] || rm -f "$MARK" || fail recovery_required
		start_again || fail recovery_required
		fail space
	fi
	phase switching || :
	if activate && commit; then
		RESULT=ok
	elif [ -d "$NEXT" ] && undo; then
		RESULT=recovered
	else
		fail recovery_required
	fi
}

case "$ACTION" in
	check|auto_on|auto_off|recover|scheduled) ;;
	install|rollback) version_ok "$WANT" || exit 1 ;;
	*) exit 1 ;;
esac
private "$RUN" || exit 1
exec 9>>"$RUN/worker.lock"
flock -xn 9 || exit 1
if [ "$ACTION" = scheduled ]; then
	[ ! -e "$BASE/no-auto" ] || exit 0
	if read -r when _ <"$RUN/check" 2>/dev/null; then
		[ $(($(date +%s)-when)) -ge 86400 ] || exit 0
	fi
	ACTION=check
fi
trap finish EXIT
trap 'fail interrupted' HUP INT TERM
phase preparing || fail failed
private "$BASE" || fail config
if [ "$ACTION" = recover ]; then
	[ -e "$MARK" ] || { RESULT=ok; exit 0; }
	exec 7>>"$RUN/switch.lock"
	flock -xn 7 && writer_lock || fail busy
	# Called before service start. Never touch an active writer or RAM tree.
	paths && stopped || fail recovery_required
	if [ -e "$NEXT" ]; then
		restore "$NEXT" || fail recovery_required
	else
		[ -d "$PREV" ] || [ -d "$BASE/retired" ] || fail recovery_required
	fi
	sync && rm -f "$MARK" && sync && cleanup_pending || fail recovery_required
	RESULT=ok
	exit 0
fi
[ ! -e "$MARK" ] || fail recovery_required
case "$ACTION" in
	auto_on) rm -f "$BASE/no-auto" && RESULT=ok ;;
	auto_off) publish "$BASE/no-auto" 1 && RESULT=ok ;;
	check)
		phase checking || fail failed
		TAG=-
		if release check; then RESULT=ok; fi
		publish "$RUN/check" "$(date +%s) $RESULT $TAG" || fail failed ;;
	install)
		read -r when status tag <"$RUN/check" && [ "$status:$tag" = "ok:$WANT" ] || fail stale
		clean_config || fail pending
		phase downloading || fail failed
		[ -d "${BIN%/*}" ] || mkdir -m 0755 "${BIN%/*}" || fail space
		[ "$(cd -P "${BIN%/*}" && pwd -P)" = "${BIN%/*}" ] &&
			[ "$(ls -ldn "${BIN%/*}" | awk '{print $1,$3,$4}')" = "drwxr-xr-x 0 0" ] || fail config
		# No other installer can be active while worker.lock is held.
		for old in "${BIN%/*}"/.agh-new.??????; do
			[ ! -d "$old" ] || { private "$old" && rm -rf "$old"; } || fail config
		done
		STAGE=$(mktemp -d /usr/libexec/agh-manager/.agh-new.XXXXXX) || fail space
		release stage "v$WANT" "$STAGE" || exit 1
		phase verifying || fail failed
		[ "$TAG" = "$WANT" ] && [ "$(version_of "$STAGE/AdGuardHome")" = "$WANT" ] || fail signature
		switch_core ;;
	rollback) switch_core ;;
esac
exit 0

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
CRON=/usr/share/luci-app-adguardhome/core-cron.sh
APP=/etc/init.d/AdGuardHome
BIN=/usr/libexec/agh-manager/AdGuardHome
RAM=/tmp/luci-app-adguardhome-memory
NEXT="$BASE/pending"
PREV="$BASE/previous"
MARK="$BASE/transaction"
SNAPSHOT=/usr/share/luci-app-adguardhome/core-snapshot.uc
TARGET=""
SEED=""
IN_SWITCH=0
ACTION="$1"
WANT="$2"
AT="${3:-04:00}"
WINDOW=""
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
job_identity() {
	local line
	read -r line <"/proc/$$/stat" && read -r JOB </proc/sys/kernel/random/uuid || return 1
	set -- ${line##*) }
	START=${20}
	[ -n "$START" ] && [ -n "$JOB" ]
}
phase() {
	publish "$RUN/state" "$$ $ACTION $1 - ${AGH_CORE_TOKEN:--} $START $JOB"
}
finish() {
	trap - EXIT
	trap '' HUP INT TERM
	# A signal can arrive after stop but before the pre-image is complete.
	# Still holding all three locks, restore the previous running intent.
	if [ "$IN_SWITCH" = 1 ] && [ -f "$MARK" ] && [ "$RESULT" = interrupted ]; then
		recover_checked || :
	fi
	case "$STAGE" in /usr/libexec/agh-manager/.agh-new.??????) rm -rf "$STAGE" ;; esac
	if [ "$RESULT" != ok ]; then
		logger -t AdGuardHome "Managed core $ACTION: $RESULT"
	fi
	publish "$RUN/state" "0 $ACTION idle $RESULT ${AGH_CORE_TOKEN:--} 0 $JOB" || exit 1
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
anchor() {
	/usr/bin/ucode "$SNAPSHOT" anchor "$WD" ${1:+"$1"} && return 0
	logger -t AdGuardHome "Cannot verify storage generation. Check the original data directory, mount and .agh-core-generation before retrying."
	return 1
}
paths() {
	WD=$(uci -q get aghmanager.config.work_dir) || return 1
	YAML="$WD/AdGuardHome.yaml"
	[ "$(uci -q get aghmanager.config.config_file)" = "$YAML" ] &&
		[ -d "$WD" ] && [ "$(cd -P "$WD" && pwd -P)" = "$WD" ] &&
		[ ! -L "$WD/data" ] && { [ ! -e "$WD/data" ] || [ -d "$WD/data" ]; } &&
		[ ! -L "$YAML" ] && { [ ! -e "$YAML" ] || [ -f "$YAML" ]; } &&
		/usr/bin/ucode /usr/share/luci-app-adguardhome/ram-runtime.uc official "$WD" || return 1
	# Interrupted restores can lack a readable YAML. The journal's target is
	# mandatory here; re-run the normal path checks after restoring the YAML.
	if [ "$1" = recover ]; then
		[ -n "$TARGET" ] && anchor "$TARGET" >/dev/null
	else
		svc check_work_dir "$WD" && [ -s "$YAML" ]
	fi
}
svc() (
	# ash can temporarily move the parent's redirected descriptors while
	# waiting. Keep fd 9 visible to the RPC observer for the entire job.
	export AGH_CORE_TRANSACTION=1 AGH_CORE_PREFLIGHT="${AGH_CORE_PREFLIGHT:-0}"
	exec "$APP" "$@" 7>&- 8>&- 9>&- >/dev/null 2>&1
)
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
	local from="$1" to="$2" rescue="$3"
	[ -d "$to" ] && [ ! -L "$to" ] || return 1
	set --
	[ "$to" = "$NEXT/data" ] || set -- --checksum --exclude=/.agh-core-generation
	[ -z "$rescue" ] || set -- "$@" --backup --backup-dir="$rescue/data"
	rsync -a --sparse "$@" --delete-after --no-devices --no-specials -- "$from/" "$to/"
}
# Build the same sorted manifest in both directions. A checksum verifier
# alone accepts a truncated file and follows unverified paths from it.
manifest() {
	sha256sum path target yaml core active version membership &&
		/usr/bin/ucode "$SNAPSHOT" files | xargs -0 -r sha256sum
}
capture() {
	mkdir -m 0700 "$NEXT" "$NEXT/data" &&
		printf '%s\n' "$WD" >"$NEXT/path" &&
		anchor "$TARGET" >"$NEXT/target" &&
		cp -p "$YAML" "$NEXT/yaml" &&
		cp -p "$BIN" "$NEXT/core" &&
		cp -p "$BASE/active" "$NEXT/active" &&
		printf '%s\n' "$OLD" >"$NEXT/version" &&
		copy_data "$WD/data" "$NEXT/data" || return 1
	(cd "$NEXT" && /usr/bin/ucode "$SNAPSHOT" membership >membership &&
		manifest >sums &&
		[ "$(awk 'NR==4 && $2=="core"{print $1; exit}' sums) $OLD" = "$(cat active)" ])
}
matches_target() {
	local saved
	[ "$(cat "$1/path")" = "$WD" ] && read -r saved <"$1/target" &&
		[ -n "$saved" ] && anchor "$saved" >/dev/null
}
snapshot_ok() {
	local members
	[ -d "$1" ] && [ ! -L "$1" ] && [ -s "$1/sums" ] &&
		[ -s "$1/version" ] && [ -s "$1/yaml" ] &&
		[ -d "$1/data" ] && [ ! -L "$1/data" ] &&
		/usr/bin/ucode /usr/share/luci-app-adguardhome/ram-runtime.uc official "$1" &&
		matches_target "$1" && (cd "$1" &&
			members=$(/usr/bin/ucode "$SNAPSHOT" membership) &&
			[ "$members" = "$(cat membership)" ] && manifest | cmp -s sums -) && return 0
	logger -t AdGuardHome "Core snapshot check failed. Preserve both the live directory and snapshot. Verify the target, file list and checksums."
	return 1
}
restore() {
	local from="$1" tmp rescue=""
	stopped && paths recover && snapshot_ok "$from" || return 1
	# Manual rollback already captured the outgoing data in pending. On
	# replay after an interruption, retain any later changes separately.
	if [ "$ACTION" = recover ]; then
		rescue=$(mktemp -d "$BASE/rescued.XXXXXX") || return 1
		if [ -f "$YAML" ] && ! cmp -s "$from/yaml" "$YAML"; then
			cp -p "$YAML" "$rescue/yaml" || return 1
		fi
	fi
	# Restartable same-directory rename. Only the recorded transaction owns
	# this name. Refuse symlinks, hardlinks and files from another user.
	tmp="$WD/.agh-restore.$TX"
	if [ -e "$tmp" ] || [ -L "$tmp" ]; then
		[ "$(ls -ln "$tmp" | awk '{print $1,$2,$3,$4}')" = "-rw------- 1 0 0" ] &&
			rm -f "$tmp" || return 1
	fi
	(umask 077; set -C; cat "$from/yaml" >"$tmp") &&
		cmp -s "$from/yaml" "$tmp" && matches_target "$from" &&
		mv -f "$tmp" "$YAML" && svc check_work_dir "$WD" || return 1
	tmp="${BIN%/*}/.agh-restore.$TX"
	rm -f "$tmp" && cp -p "$from/core" "$tmp" && mv -f "$tmp" "$BIN" &&
		publish "$BASE/active" "$(cat "$from/active")" &&
		[ "$(trust)" = "$(cat "$from/version")" ] &&
		matches_target "$from" && copy_data "$from/data" "$WD/data" "$rescue" || return 1
	if [ -n "$rescue" ]; then
		rmdir "$rescue/data" 2>/dev/null || :
		rmdir "$rescue" 2>/dev/null ||
			logger -t AdGuardHome "Recovery retained displaced files in $rescue"
	fi
	return 0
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
	local source="$WD/data"
	[ ! -d "$RAM/work/data" ] || source="$RAM/work/data"
	/usr/bin/ucode "$SNAPSHOT" space "$source" "$WD" "$ACTION"
}
cleanup_pending() {
	[ ! -e "$MARK" ] || return 1
	rm -rf "$NEXT" "$BASE/retired"
}
journal() {
	publish "$MARK" "$1 $RESUME $OLD $WANT $TARGET $TX" && sync
}
complete() {
	sync && rm -f "$MARK" && sync || return 1
	# The transaction is durable. Retry leftover snapshots before the next
	# switch, never attempt another restore without a journal.
	cleanup_pending || logger -t AdGuardHome "Core snapshot cleanup deferred until the next switch" || :
}
complete_commit() {
	local held
	complete || return 1
	if [ -f "$BASE/hold" ] && read -r held <"$BASE/hold" && [ "$held" = "$WANT" ]; then
		rm -f "$BASE/hold" || :
	fi
	RESULT=ok
}
resume_checked() {
	# The boot/start caller of recover performs startup itself. A failed or
	# interrupted update in this process must bring the original writer back.
	if [ "$RESUME" = 1 ] && svc isrunning; then
		svc install_check
	elif [ "$ACTION" = recover ] && [ ! -s "$RAM/state" ]; then
		stopped
	else
		start_again
	fi
}
recover_switch() {
	local stage extra
	read -r stage RESUME OLD WANT TARGET TX extra <"$MARK" || return 1
	case "$RESUME:$TX" in 0:????????-????-????-????-????????????|1:????????-????-????-????-????????????) ;; *) return 1 ;; esac
	case "$TX" in *[!0-9a-f-]*) return 1 ;; esac
	[ -z "$extra" ] && version_ok "$OLD" && version_ok "$WANT" &&
		paths recover || return 1
	case "$stage" in
		preparing)
			# No replacement was attempted. Discard torn copies before
			# attempting to restart with the remaining free space.
			[ "$(trust)" = "$OLD" ] && rm -rf "$NEXT" &&
				resume_checked && complete
			return ;;
		switching) ;;
		*) return 1 ;;
	esac
	# A killed manager may have left a fully started healthy candidate.
	# Commit only the verified new pair, without disturbing its RAM writer.
	if [ "$ACTION" = recover ] && [ "$RESUME" = 1 ] && [ -d "$NEXT" ] &&
	   [ "$(trust)" = "$WANT" ] && svc isrunning && svc install_check; then
		[ "$(cat "$NEXT/version")" = "$OLD" ] && snapshot_ok "$NEXT" && commit
		return
	fi
	if [ ! -d "$NEXT" ]; then
		# The second snapshot rename commits the switch. Require both the
		# new active pair and an intact previous generation before clearing.
		[ -d "$PREV" ] && [ "$(cat "$PREV/version")" = "$OLD" ] &&
			snapshot_ok "$PREV" || return 1
		if [ "$(trust)" = "$WANT" ] && [ -s "$YAML" ]; then
			resume_checked && complete_commit
			return
		fi
		mv "$PREV" "$NEXT" || return 1
	fi
	phase restoring || :
	if ! stopped; then
		# The coordinator authenticates any RAM generation and performs the
		# write-back. Never write a snapshot over a live or unknown writer.
		[ "$RESUME" = 1 ] && svc stop && stopped || return 1
	fi
	[ "$(cat "$NEXT/version")" = "$OLD" ] && restore "$NEXT" || return 1
	if [ -d "$BASE/retired" ]; then
		[ ! -e "$PREV" ] && mv "$BASE/retired" "$PREV" || return 1
	fi
	resume_checked && complete
}
recover_checked() {
	[ -e "$MARK" ] && recover_switch && return 0
	# A failed final sync is still an error, but there is no journal to replay.
	RESULT=failed
	[ ! -e "$MARK" ] || RESULT=recovery_required
	return 1
}
check_inactive_yaml() (
	# The live file may be owned by either root or the service account.
	# Reuse the coordinator's bounded checker and allow a schema migration
	# only inside its uid-853 jail, on a disposable root-private copy.
	dir=/var/run/luci-app-adguardhome
	private "$dir" || exit 1
	check_path=$(mktemp "$dir/yaml-migration.XXXXXX") || exit 1
	trap 'rm -f "$check_path"' EXIT
	dd if="$YAML" of="$check_path" bs=4096 count=129 2>/dev/null &&
		cmp -s "$YAML" "$check_path" || exit 1
	svc check_config "$check_path" "$WD" && exit 0
	[ "$?" = 3 ] && svc normalize_config "$check_path" "$WD"
)
activate() {
	if [ "$ACTION" = rollback ]; then
		restore "$PREV" || return 1
	else
		mv -f "$STAGE/AdGuardHome" "$BIN" && register "$WANT" || return 1
	fi
	[ "$(version_of "$BIN")" = "$WANT" ] || return 1
	phase starting || return 1
	# An inactive installation still needs the new executable to check a
	# disposable copy of the user's YAML under the service account.
	if [ "$RESUME" = 0 ]; then
		check_inactive_yaml || return 1
	fi
	start_again
}
commit() {
	[ ! -e "$PREV" ] || mv "$PREV" "$BASE/retired" || return 1
	mv "$NEXT" "$PREV" && complete_commit
}

install_candidate() {
	local held
	newer "$WANT" "$1" || return 1
	if [ -n "$WINDOW" ] && [ -e "$BASE/hold" ]; then
		read -r held <"$BASE/hold" && version_ok "$held" && newer "$WANT" "$held" || return 1
	fi
}

# Keep the rejected release across restarts. Mark it before the durable
# switch journal, including a manual rollback away from this release.
hold_release() {
	local rejected="$WANT" held
	if [ "$ACTION" = rollback ]; then
		newer "$OLD" "$WANT" || return 0
		rejected=$OLD
	fi
	if [ -f "$BASE/hold" ] && read -r held <"$BASE/hold" && version_ok "$held" &&
	   ! newer "$rejected" "$held"; then return 0; fi
	publish "$BASE/hold" "$rejected"
}

switch_core() {
	exec 7>>"$RUN/switch.lock"
	flock -xn 7 || fail busy
	writer_lock || fail busy
	clean_config || fail pending
	[ ! -e "$MARK" ] || fail recovery_required
	if [ -n "$WINDOW" ]; then
		# A download can outlast the maintenance window or a policy change.
		[ "$WINDOW" = "$(/bin/sh "$CRON" window)" ] || fail stale
	fi
	if [ -e "$BIN" ] || [ -L "$BIN" ]; then
		if ! OLD=$(trust); then
			# A first install can be interrupted between the binary rename
			# and receipt creation. Only the verified identical file may be
			# registered. Never replace an unknown binary or an invalid receipt.
			[ -z "$WINDOW" ] || fail unmanaged
			if [ -n "$SEED" ]; then
				[ ! -e "$BASE/active" ] && [ ! -L "$BASE/active" ] || fail unmanaged
			fi
			# Verify-and-adopt is non-destructive. Never run an untrusted file.
			[ "$ACTION" = install ] && [ -f "$BIN" ] && [ ! -L "$BIN" ] &&
				[ "$(ls -ln "$BIN" | awk '{print $1,$2,$3,$4}')" = "-rwxr-xr-x 1 0 0" ] &&
				cmp -s "$BIN" "$STAGE/AdGuardHome" && stopped || fail unmanaged
			register "$WANT" || fail failed
			RESULT=ok
			return
		fi
		if [ -n "$SEED" ]; then
			RESULT=ok
			return
		fi
	else
		# No previous writer or core to roll back. Publish without opening
		# the user's work directory, even if the data disk is not mounted.
		[ "$ACTION" = install ] && [ -z "$WINDOW" ] || fail stale
		stopped || fail recovery_required
		mv -f "$STAGE/AdGuardHome" "$BIN" && register "$WANT" || fail failed
		RESULT=ok
		return
	fi
	paths || fail config
	case "$ACTION" in
		rollback)
			local previous
			snapshot_ok "$PREV" && read -r previous <"$PREV/version" || fail snapshot
			[ "$previous" = "$WANT" ] || fail stale ;;
		install)
			install_candidate "$OLD" || fail stale ;;
	esac
	local rc=0
	svc isrunning || rc=$?
	case "$rc" in
		0) RESUME=1; svc install_check || fail config ;;
		1|2) stopped || fail recovery_required ;;
		*) fail unavailable ;;
	esac
	phase preparing || fail failed
	if [ ! -d "$WD/data" ]; then
		stopped && mkdir -m 0700 "$WD/data" && chown 853:853 "$WD/data" || fail config
	fi
	cleanup_pending && space_for_copy || fail space
	TARGET=$(anchor) && read -r TX </proc/sys/kernel/random/uuid || fail config
	IN_SWITCH=1
	if ! journal preparing; then
		[ ! -e "$MARK" ] || recover_checked || exit 1
		fail space
	fi
	if [ "$RESUME" = 1 ]; then
		rc=0
		AGH_CORE_PREFLIGHT=1 svc stop || rc=$?
		if [ "$rc" != 0 ] || ! stopped; then
			recover_checked || exit 1
			case "$rc" in 3|5) fail space ;; esac
			fail failed
		fi
	fi
	if ! paths || ! capture || ! snapshot_ok "$NEXT" || ! hold_release || ! journal switching; then
		recover_checked || exit 1
		fail space
	fi
	phase switching || :
	if ! activate || ! commit; then
		# Replaying an already renamed and verified candidate sets RESULT=ok.
		RESULT=recovered
		recover_checked || exit 1
	fi
}

case "$ACTION" in
	check|auto_on|auto_off|auto_update|recover) ;;
	scheduled)
		[ ! -e "$BASE/no-auto" ] && [ ! -e "$JOBS/removing" ] &&
			[ ! -e "$JOBS/install-incomplete" ] && [ ! -e "$MARK" ] || exit 0 ;;
	seed)
		case "$WANT" in /*) SEED="$WANT" ;; *) exit 1 ;; esac
		# Reinstalling the plugin must not contend with a read-only
		# scheduled check or publish a new task for a verified core.
		if [ -e "$BIN" ] && [ ! -e "$MARK" ] && trust >/dev/null; then
			exit 0
		fi
		ACTION=install WANT=1.0.3 ;;
	install|rollback) version_ok "$WANT" || exit 1 ;;
	*) exit 1 ;;
esac
private "$RUN" || exit 1
exec 9>>"$RUN/worker.lock"
flock -xn 9 || exit 75
if [ "$ACTION" = scheduled ]; then
	WINDOW=$(/bin/sh "$CRON" window) || exit 0
	if [ -f "$RUN/scheduled" ] && read -r done_window <"$RUN/scheduled" && [ "$done_window" = "$WINDOW" ]; then
		exit 0
	fi
	ACTION=check
fi
job_identity || exit 1
trap finish EXIT
trap 'fail interrupted' HUP INT TERM
phase preparing || fail failed
private "$BASE" || fail config
if [ "$ACTION" = recover ]; then
	[ -e "$MARK" ] || { RESULT=ok; exit 0; }
	exec 7>>"$RUN/switch.lock"
	flock -xn 7 && writer_lock || fail busy
	recover_checked || exit 1
	RESULT=ok
	exit 0
fi
[ ! -e "$MARK" ] || fail recovery_required
case "$ACTION" in
	auto_on|auto_off|auto_update)
		writer_lock || fail busy
		/bin/sh "$CRON" set "$ACTION" "$AT" && RESULT=ok ;;
	check)
		phase checking || fail failed
		TAG=-
		if release check; then RESULT=ok; fi
		publish "$RUN/check" "$(date +%s) $RESULT $TAG" || fail failed
		[ "$RESULT" = ok ] && [ -n "$WINDOW" ] || exit 0
		publish "$RUN/scheduled" "$WINDOW" || fail failed
		[ "${WINDOW%% *}" = auto_update ] || exit 0
		WANT=$TAG
		current=$(trust) && install_candidate "$current" || exit 0
		ACTION=install RESULT=failed ;;
esac
case "$ACTION" in
	install)
		if [ -n "$SEED" ]; then
			if [ -e "$BIN" ] && trust >/dev/null; then
				RESULT=ok
				exit 0
			fi
		else
			read -r when status tag <"$RUN/check" && [ "$status:$tag" = "ok:$WANT" ] || fail stale
		fi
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
		if [ -n "$SEED" ]; then
			release offline "v$WANT" "$STAGE" "$SEED" || exit 1
		else
			if ! release stage "v$WANT" "$STAGE"; then
				if [ -n "$WINDOW" ]; then
					case "$RESULT" in
						network) rm -f "$RUN/scheduled" ;;
						signature|config) publish "$BASE/hold" "$WANT" || fail space ;;
					esac
				fi
				exit 1
			fi
		fi
		phase verifying || fail failed
		[ "$TAG" = "$WANT" ] && [ "$(version_of "$STAGE/AdGuardHome")" = "$WANT" ] || fail signature
		switch_core ;;
	rollback) switch_core ;;
esac
exit 0

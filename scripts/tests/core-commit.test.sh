#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -Eeuo pipefail
share=$(cd -- "$(dirname -- "$0")"/../../luci-app-adguardhome/root/usr/share/luci-app-adguardhome && pwd -P)
t=$(mktemp -d /tmp/agh-commit-test.XXXXXX)
trap 'rm -rf -- "$t"' EXIT
# Use the real rename, commit and replay functions without running the manager.
sed -n '/^[a-z_]*() {$/,/^}$/p' "$share/core-manager.sh" >"$t/functions"
cd "$t"
busybox ash -eu <<'ASH'
. ./functions
prepare() {
	BASE=$PWD/$1
	PREV=$BASE/previous NEXT=$BASE/pending MARK=$BASE/transaction YAML=$BASE/yaml
	ACTION=install OLD=1.0.1 WANT=1.0.2 RESULT=failed
	barrier=0 fail_at=0 blocked=0
	mkdir -p "$PREV" "$NEXT"
	echo 1.0.0 >"$PREV/version"
	echo "$OLD" >"$NEXT/version"
	echo "$WANT" >"$BASE/hold"
	echo "switching 0 $OLD $WANT target 00000000-0000-0000-0000-000000000000" >"$MARK"
	echo fixture >"$YAML"
}
sync() { barrier=$((barrier+1)); [ "$barrier" != "$fail_at" ]; }
rm() {
	[ "$1" != -rf ] || [ "$blocked" = 0 ] || return 1
	command rm "$@"
}
logger() { echo "$*" >>"$BASE/log"; return 1; }
paths() { [ "$1" = recover ]; }
snapshot_ok() { [ "$1" = "$PREV" ]; }
trust() { echo "$WANT"; }
resume_checked() { return 0; }

prepare deferred
blocked=1
commit
[ "$RESULT" = ok ] && [ "$barrier" = 2 ] && [ ! -e "$MARK" ] && [ ! -e "$BASE/hold" ] || exit 1
[ "$(cat "$PREV/version")" = "$OLD" ] && [ -d "$BASE/retired" ] && [ -s "$BASE/log" ] || exit 1
if cleanup_pending; then exit 1; fi
blocked=0
cleanup_pending
[ ! -e "$BASE/retired" ] && [ "$(cat "$PREV/version")" = "$OLD" ] || exit 1

# Reverting a failed activation keeps its version hold. A pending snapshot
# can also be cleaned later after the old writer was restored.
prepare restored
phase() { [ "$1" = restoring ]; }
stopped() { return 0; }
restore() { [ "$1" = "$NEXT" ]; }
blocked=1 RESULT=recovered
recover_checked
[ "$RESULT" = recovered ] && [ ! -e "$MARK" ] && [ -d "$NEXT" ] && [ -f "$BASE/hold" ] || exit 1

# A rename can precede a failed barrier. Retry against the authenticated
# committed pair without reporting that the old release was restored.
prepare replay
fail_at=1
if commit; then exit 1; fi
[ -f "$MARK" ] && [ -d "$BASE/retired" ] && [ -f "$BASE/hold" ] || exit 1
RESULT=recovered
recover_checked
[ "$RESULT" = ok ] && [ ! -e "$MARK" ] && [ ! -e "$BASE/hold" ] && [ ! -e "$BASE/retired" ] || exit 1

# Neither a persistent sync failure nor a lost final barrier may be ignored.
for n in 1 2; do
	prepare "barrier-$n"
	fail_at=$n
	if commit; then exit 1; fi
	fail_at=$((barrier+1))
	if recover_checked; then exit 1; fi
	if [ "$n" = 1 ]; then
		[ -f "$MARK" ] && [ "$RESULT" = recovery_required ] || exit 1
	else
		[ ! -e "$MARK" ] && [ "$RESULT" = failed ] || exit 1
	fi
	[ -d "$BASE/retired" ] && [ -f "$BASE/hold" ] || exit 1
done
echo 'ok - deferred core cleanup, post-rename replay and both durability barriers'
ASH

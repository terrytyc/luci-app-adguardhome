#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# check | stage VERSION DIRECTORY | offline VERSION DIRECTORY ARCHIVE
# Only the coordinator publishes the result. Never examine a live YAML here.
umask 077
export PATH=/usr/bin:/bin LC_ALL=C

fail() {
	printf '%s\n' "$1" >&2
	exit 1
}

[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || fail unsupported
[ -x /usr/bin/ucode ] && [ -x /usr/bin/curl ] || fail unavailable
case "$1:$#" in
	check:1) parent=/tmp ;;
	stage:3|offline:4)
		[ -x /usr/bin/gpgv2 ] || fail unavailable
		parent=$3
		case "$parent" in /*) ;; *) fail failed ;; esac
		cd -P "$parent" && [ "$(pwd -P)" = "$parent" ] &&
			/usr/bin/ucode -e '
				import { lstat, lsdir } from "fs";
				let s = lstat("."), files = lsdir(".");
				if (!s || s.uid || s.gid || s.mode != 0700 || !files || length(files))
					exit(1);
			' || fail failed
		;;
	*) fail failed ;;
esac

# The archive and candidate stay on the destination filesystem, even on
# small routers with a memory-backed /tmp. Only metadata checks use /tmp.
scratch=$(mktemp -d "$parent/.agh-release.XXXXXX") || fail space
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM
cd "$scratch" || fail failed
/usr/bin/env -i PATH="$PATH" LC_ALL=C HOME="$scratch" \
	/usr/bin/ucode /usr/share/luci-app-adguardhome/core-release.uc "$1" "$2" "${4:-}"

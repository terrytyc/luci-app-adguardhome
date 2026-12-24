#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
eval "$(init_source "$script_dir/../root/etc/init.d/AdGuardHome")"
base="$(mktemp -d /tmp/agh-work-recovery.XXXXXX)"
trap 'rm -rf "$base"' EXIT
work_dir="$base/work"
config_file="$work_dir/AdGuardHome.yaml"
mkdir -p "$work_dir/data/filters"
printf 'dns:\n  port: 5353\n' >"$config_file"
cp "$config_file" "$base/saved"
log_error() { :; }
querylog_guard() { :; }
validate_work_dir_mount_dependency() { :; }
fake_official() { [ "$1" = start_disk ] && echo start >>"$base/calls"; }
OFFICIAL_SERVICE=fake_official
MEMORY_ACTIVE=0
run_bounded() {
	[ "$3:$4:$5" = "/usr/bin/ucode:$RAM_RUNTIME_HELPER:official" ] || return 1
	shift 4
	if [ -n "${UCODE:-}" ]; then
		"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
			-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" \
			"$script_dir/../root/usr/share/luci-app-adguardhome/ram-runtime.uc" "$@"
	else
		# No SDK in --light. Exercise the stage logic with a host walker.
		/usr/bin/find "$2" ! \( -type f -links 1 -o -type d \) -exec false {} +
	fi
}

# Only a serialized start may consume a private, single-link stage. Reject
# lookalikes without handing their parent directory to the recursive chown.
stage="$config_file.install.123.0"
for bad in "$config_file.install.1.10" "$config_file.install.a.1" "$config_file.install.1.2.3" "$stage"; do
	: >"$bad"
	chmod 0600 "$bad"
	[ "$bad" != "$stage" ] || chmod 0666 "$bad"
	if start_official_core; then exit 1; fi
	[ -f "$bad" ] && [ ! -e "$base/calls" ]
	rm "$bad"
done
if [ "$(id -u)" = 0 ]; then
	printf 'incomplete\n' >"$stage"
	chmod 0600 "$stage"
	validate_dedicated_work_dir "$work_dir" install
	[ -f "$stage" ]
	start_official_core
	[ ! -e "$stage" ] && [ -s "$base/calls" ]
	cmp "$config_file" "$base/saved"
fi
: >"$base/calls"
chmod 0600 "$base/saved"
for entry in "$stage" "$work_dir/cert.pem" "$work_dir/data/filters/1.txt"; do
	ln "$base/saved" "$entry"
	if start_official_core; then exit 1; fi
	[ -f "$entry" ] && [ ! -s "$base/calls" ]
	rm "$entry"
done
ln -s "$base/saved" "$work_dir/data/unknown"
if start_official_core; then exit 1; fi
[ ! -s "$base/calls" ]
rm "$work_dir/data/unknown"
start_official_core
[ -s "$base/calls" ]
cmp "$config_file" "$base/saved"
echo 'ok - interrupted stage recovery and recursive ownership boundaries'

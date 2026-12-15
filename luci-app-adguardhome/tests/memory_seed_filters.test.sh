#!/bin/sh
# Check the same startup exclusions in sizing and the actual local copy.
set -eu
script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/lib/function-body.sh"
for name in memory_source_size_kib memory_copy_data_to_runtime; do
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" "$name")"
done
base="$(mktemp -d)"
trap 'rm -rf "$base"' EXIT
persistent_work_dir="$base/disk"
src="$persistent_work_dir/data"
dst="$base/ram"
mkdir -p "$src/filters/.1.txt2" "$src/nested/filters"
ADGUARD_UID="$(id -u)" ADGUARD_GID="$(id -g)"
RAM_RUNTIME_HELPER="$script_dir/../root/usr/share/luci-app-adguardhome/ram-runtime.uc"
uid853_data_tree_is_writable() { return 0; }
run_bounded() {
	shift 2
	case "$1" in
		/usr/bin/ucode)
			shift
			"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
				-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" "$@"
			;;
		/sbin/start-stop-daemon)
			[ "$6" = AGHMemoryCopy ] && [ "$8" = /usr/bin/rsync ] || return 1
			shift 9
			rsync "$@"
			;;
		*) "$@" ;;
	esac
}
for file in .1.txt2/keep .12x.txt3 .1.txt2x .1.txt2.txt3 .1.txt .txt2 123.txt 123.txt.old; do
	printf 'test\n' >"$src/filters/$file"
done
printf 'keep\n' >"$src/nested/filters/.1.txt2"
printf 'keep\n' >"$src/filters/file with spaces"
[ -z "${UCODE:-}" ] || before="$(memory_source_size_kib)"
dd if=/dev/zero of="$src/filters/.123.txt456" bs=65536 count=64 2>/dev/null
dd if=/dev/null of="$src/filters/.6.txt000" bs=1M seek=64 2>/dev/null
if [ -n "${UCODE:-}" ]; then
	after="$(memory_source_size_kib)"
	[ "$after" -ge "$before" ] && [ "$after" -lt $((before + 128)) ]
	ln "$src/filters/123.txt" "$base/other"
	if memory_source_size_kib >/dev/null; then exit 1; fi
	rm "$base/other"
	ln -s "$base" "$src/filters/alias"
	if memory_source_size_kib >/dev/null; then exit 1; fi
	rm "$src/filters/alias"
fi
dd if=/dev/null of="$src/large.db" bs=1M seek=64 2>/dev/null
if [ -n "${UCODE:-}" ]; then
	size="$(BLOCK_SIZE=1024 LS_BLOCK_SIZE=1024 memory_source_size_kib)"
	[ "$size" -ge 65536 ] && [ "$size" -lt $((65536 + after + 128)) ] || {
		printf 'Incorrect sparse-file estimate: %s KiB\n' "$size" >&2
		exit 1
	}
else
	printf 'skip - RAM capacity scan requires target ucode\n'
fi
memory_copy_data_to_runtime "$src" "$dst"
cmp "$src/large.db" "$dst/large.db"
[ "$(du -k "$dst/large.db" | awk '{ print $1 }')" -lt 1024 ]
[ ! -e "$dst/filters/.123.txt456" ] && [ ! -e "$dst/filters/.6.txt000" ]
[ -f "$src/filters/.123.txt456" ] && [ -f "$src/filters/.6.txt000" ]
for file in .1.txt2/keep .12x.txt3 .1.txt2x .1.txt2.txt3 .1.txt .txt2 123.txt 123.txt.old 'file with spaces'; do
	cmp "$src/filters/$file" "$dst/filters/$file"
done
cmp "$src/nested/filters/.1.txt2" "$dst/nested/filters/.1.txt2"
printf 'ok - RAM seed and capacity ignore only exact rule download files\n'

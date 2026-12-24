#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
for name in path_contains_symlink validate_work_dir validate_managed_work_dir_namespace \
	validate_dedicated_work_dir; do
	eval "$(function_body "$script_dir/../root/etc/init.d/AdGuardHome" "$name")"
done
log_error() { :; }
MAX_WORK_DIR_LENGTH=4040
MAX_WORK_DIR_COMPONENT_LENGTH=255
grep -Fq 'MAX_WORK_DIR_LENGTH=4040' "$script_dir/../root/etc/init.d/AdGuardHome"
grep -Fq 'MAX_WORK_DIR_COMPONENT_LENGTH=255' "$script_dir/../root/etc/init.d/AdGuardHome"

repeat_a() {
	local value=""
	while [ "${#value}" -lt "$1" ]; do value="${value}a"; done
	printf '%s\n' "$value"
}

component255="$(repeat_a 255)"
component256="${component255}a"
validate_work_dir "/opt/${component255}"
! validate_work_dir "/opt/${component256}" || exit 1

max_work_dir=""
count=0
while [ "$count" -lt 15 ]; do
	max_work_dir="${max_work_dir}/${component255}"
	count=$((count + 1))
done
max_work_dir="${max_work_dir}/$(repeat_a 199)"
[ "${#max_work_dir}" = 4040 ]
validate_work_dir "$max_work_dir"
! validate_work_dir "${max_work_dir}a" || exit 1

# These existing host mount points exercise the real /proc/mounts parser.
validate_managed_work_dir_namespace /etc/dns-custom
validate_managed_work_dir_namespace /opt/dns-custom
validate_managed_work_dir_namespace /dns-custom
! validate_managed_work_dir_namespace /dev/shm/dns-custom || exit 1
! validate_managed_work_dir_namespace /proc/dns-custom || exit 1
! validate_managed_work_dir_namespace /etc || exit 1
! validate_managed_work_dir_namespace / || exit 1
for path in /etc/luci-app-adguardhome-core /etc/luci-app-adguardhome-core/transaction \
	/usr /usr/bin /usr/libexec/agh-manager/AdGuardHome /var/run/luci-app-adguardhome-core; do
	! validate_managed_work_dir_namespace "$path" || exit 1
done
! validate_managed_work_dir_namespace /etc/../dns-custom || exit 1
! validate_managed_work_dir_namespace /etc/passwd/dns-custom || exit 1

# The official service recursively changes ownership. Only its own directory
# can enter the service lifecycle, including when a hidden entry is present.
MAX_YAML_SIZE=524288
test_tmp="$(mktemp -d /tmp/agh-workdir-storage.XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT
for directory in /etc/config/other /usr/local/service /etc/ssl/certs /etc/init.d \
	/etc/acme/domains /root/.luci-app-adguardhome/state /overlay/upper; do
	! validate_dedicated_work_dir "$directory" || exit 1
done
validate_dedicated_work_dir "$test_tmp"
for suffix in crt key pem; do
	printf 'other service\n' >"$test_tmp/server.$suffix"
	chmod 0600 "$test_tmp/server.$suffix"
	metadata="$(ls -lidn "$test_tmp/server.$suffix")"
	! validate_dedicated_work_dir "$test_tmp" || exit 1
	[ "$(ls -lidn "$test_tmp/server.$suffix")" = "$metadata" ]
done
mkdir "$test_tmp/data"
! validate_dedicated_work_dir "$test_tmp" || exit 1
printf 'schema_version: 35\ndns:\n  port: 53335\n' >"$test_tmp/legacy.yaml"
validate_dedicated_work_dir "$test_tmp"
mv "$test_tmp/legacy.yaml" "$test_tmp/AdGuardHome.yaml"
validate_dedicated_work_dir "$test_tmp"
for name in shared.db unrelated.yaml .hidden ..settings; do
	printf 'other service\n' >"$test_tmp/$name"
	chmod 0600 "$test_tmp/$name"
	metadata="$(ls -lidn "$test_tmp" "$test_tmp/$name")"
	! validate_dedicated_work_dir "$test_tmp" || exit 1
	[ "$(ls -lidn "$test_tmp" "$test_tmp/$name")" = "$metadata" ]
	rm "$test_tmp/$name"
done
ln -s missing "$test_tmp/broken"
! validate_dedicated_work_dir "$test_tmp" || exit 1

printf 'ok - custom persistent work directories and memory filesystem rejection\n'

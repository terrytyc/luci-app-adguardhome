#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Exercise the actual stop-time cleanup with one more ID than fits in the
# exclusion manifest. The test never runs system services or reads live data.
set -eu
base="$(CDPATH='' cd -- "$(dirname -- "$0")/../../luci-app-adguardhome" && pwd)"
. "$base/tests/lib/function-body.sh"
eval "$(function_body "$base/root/etc/init.d/AdGuardHome" memory_collect_old_rules)"
ADGUARD_UID=853 ADGUARD_GID=853
run_bounded() {
	[ "$8" = AGHOldRules ] && [ "${10}" = /bin/sh ] || return 1
	shift 11
	busybox ash "$@"
}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/filters"
config="$work/AdGuardHome.yaml"
printf 'filters:\n  - id: 200\n' >"$config"

# Each ID is 31 bytes plus its separator. No floating-point conversion.
i=0
for n in 2047 2048 2049; do
	while [ "$i" -lt "$n" ]; do
		i=$((i + 1))
		padded=$((10000 + i))
		id="990000000000000000000000000${padded#1}"
		printf 'rule-%s\n' "$i" >"$work/filters/$id.txt.old"
	done
	list=$(memory_collect_old_rules "$work" "$work" plan)
	case "$n" in 2047) want=65503 ;; *) want=65535 ;; esac
	[ "${#list}" -eq "$want" ]
done

# An error in the second entry must invalidate the whole exclusion plan.
printf 'filters:\n  - id: 200\n  - url: https://example.org/no-id\n' >"$config"
[ -z "$(memory_collect_old_rules "$work" "$work" plan)" ]
if memory_collect_old_rules "$work" "$work" prune "$list"; then exit 1; fi
[ "$(find "$work/filters" -type f | wc -l)" -eq 2049 ]

# Simulate an edit after planning. The last backup was beyond the limit
# and is now referenced. The earlier unreferenced backups can be removed.
printf 'filters:\n  - id: 200\n  - id: %s\n' "$id" >"$config"
memory_collect_old_rules "$work" "$work" prune "$list"
[ "$(cat "$work/filters/$id.txt.old")" = rule-2049 ]
[ "$(find "$work/filters" -type f | wc -l)" -eq 1 ]
echo 'ok - old rule limit, ambiguous YAML and changed tail reference'

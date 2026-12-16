#!/bin/sh
set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
real_uci="$(command -v uci || true)"
# Host regression may use the existing SDK payload without installing a tool.
uci_root="${ADGUARDHOME_TEST_UCI_ROOT:-}"
if [ -z "$real_uci" ] && [ -z "$uci_root" ]; then
	printf 'skip - real UCI unavailable; set ADGUARDHOME_TEST_UCI_ROOT to the SDK rootfs\n'
	exit 0
fi
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
eval "$(init_source "$script_dir/../root/etc/init.d/AdGuardHome")"
# Absolute UCI package tuples cannot contain dots before the section name.
test_tmp="$(mktemp -d /tmp/adguardhome-dns-uci-XXXXXX)"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM
mkdir "$test_tmp/config" "$test_tmp/delta"
UCI_CONFIG_DIRECTORY="$test_tmp/config"
UCI_DELTA_DIRECTORY="$test_tmp/delta"
uci_actual() {
	if [ -n "$uci_root" ]; then
		"$uci_root/lib/ld-musl-x86_64.so.1" --library-path "$uci_root/lib:$uci_root/usr/lib" \
			"$uci_root/sbin/uci" -c "$test_tmp/config" -t "$test_tmp/delta" "$@"
	else
		"$real_uci" -c "$test_tmp/config" -t "$test_tmp/delta" "$@"
	fi
}
uci() { uci_actual "$@"; }
(
	file="$test_tmp/revision"
	printf 'initial\n' >"$file"
	hash="$(yaml_file_hash "$file")"
	[ -n "$hash" ]
	yaml_file_hash "$file" "$hash" >"$file.out"
	[ ! -s "$file.out" ]
	if yaml_file_hash "$file" ""; then exit 1; fi
	if yaml_file_hash "$file" invalid extra; then exit 1; fi
	ln -s "$file" "$file.link"
	if yaml_file_hash "$file.link" "$hash"; then exit 1; fi
	printf 'changed\n' >"$file"
	if yaml_file_hash "$file" "$hash"; then exit 1; fi
	sha256sum() { printf '%s  %s\n' "$hash" "$1"; return 1; }
	if yaml_file_hash "$file" "$hash"; then exit 1; fi
)
# Keep every UCI operation real; only service/snapshot effects and section
# discovery are isolated from the host. Existing DNS tests cover discovery.
config_context=dhcp
config_load() { config_context="$1"; }
config_get() {
	local actual="${4:-}"
	case "$3" in
		server_LENGTH)
			if grep -Eq '^[[:space:]]*list server ' "$test_tmp/config/$config_context"; then
				actual=1
			else
				actual=0
			fi
			;;
		TYPE) actual="$(uci -q get "$config_context.$2" || true)" ;;
		*) actual="$(uci -q get "$config_context.$2.$3" || true)" ;;
	esac
	eval "$1=\$actual"
}
config_list_foreach() {
	local value
	for value in $(uci -q get "$config_context.$1.$2" || true); do
		"$3" "$value"
	done
}
config_foreach() {
	local id
	[ "$2" = dnsmasq ] || return 1
	for id in $(uci -X show dhcp | sed -n 's/^dhcp\.\([^.]*\)=dnsmasq$/\1/p'); do
		"$1" "$id"
	done
}
reload_service_if_present() { :; }
dnsmasq_withdraw_policy() { DNSMASQ_RELOAD=reload; }
wait_for_dnsmasq_frontend() { :; }
refresh_managed_config_snapshot() { [ "${TEST_SNAPSHOT_FAIL:-0}" != 1 ]; }
memory_durability_barrier() { :; }
dns_ipv6_listening() { return 1; }
log_error() { :; }
dns_port=53335

seed_config() {
	printf "config dnsmasq 'main'\n option noresolv '1'\n list server '127.0.0.1#53335'\nconfig dhcp 'lan'\n option start '100'\n" | uci import dhcp
	printf "config luci 'luci'\n option managed_dnsmasq_upstream '53335'\n option managed_dnsmasq_noresolv_present '1'\n option managed_dnsmasq_noresolv_value '1'\n" | uci import adguardhome
	printf "config redirect '%s'\n option name '%s'\nconfig defaults 'defaults'\n option forward 'REJECT'\n" \
		"$FIREWALL_SECTION" "$FIREWALL_OWNER_VALUE" | uci import firewall
}

# Settings and DNS use the same private publisher. Even a late CLI edit
# must stay independent of the plugin's multi-field change.
(
	validate_managed_work_dir_namespace() { [ "$1" = /persistent ]; }
	validate_dedicated_work_dir() { [ "$1" = /persistent ]; }
	validate_loaded_merged_sections() { return 0; }
	# Host-side tests can run as an unprivileged user. Real ownership checks
	# are exercised separately in the OpenWrt installation suite.
	uci_guard_config_file_valid() { [ -f "$1" ] && [ ! -L "$1" ]; }
	uci_private() {
		if [ "$1:$2" = set:adguardhome.config.verbose=1 ]; then
			[ -z "$(uci changes adguardhome)" ] || return 1
			case "$edit" in
				saved) uci set adguardhome.config.enabled=0 && uci commit adguardhome || return 1 ;;
				staged) uci set adguardhome.config.extra=draft || return 1 ;;
			esac
		fi
		uci_actual -q -c "$uci_private_dir" "$1" "$uci_private_dir/$2"
	}
	for edit in saved staged clean; do
		cat >"$test_tmp/config/adguardhome" <<'CONFIG'
config adguardhome 'config'
	option enabled '1'
	option verbose '0'
	option extra 'preserve'
config luci 'luci'
	option redirect 'none'
CONFIG
		SETTINGS_FILE_REVISION="$(uci_config_revision adguardhome)"
		SETTINGS_CONFLICT=0 rc=0
		settings_commit_persistent 1 /persistent 1 dnsmasq-upstream 1 120 || rc=$?
		case "$edit" in
			clean)
				[ "$rc:$SETTINGS_CONFLICT" = 0:0 ]
				[ "$SETTINGS_FILE_REVISION" = "$(uci_config_revision adguardhome)" ]
				settings_persistent_matches 1 /persistent 1 dnsmasq-upstream 1 120 ;;
			saved|staged)
				[ "$rc:$SETTINGS_CONFLICT" = 1:1 ]
				[ "$(uci get adguardhome.config.verbose)" = 0 ]
				[ "$(uci get adguardhome.luci.redirect)" = none ]
				if [ "$edit" = saved ]; then
					[ "$(uci get adguardhome.config.enabled)" = 0 ]
				else
					[ "$(uci get adguardhome.config.extra)" = draft ]
					[ "$(uci changes adguardhome | wc -l)" -eq 1 ]
					uci revert adguardhome
				fi ;;
		esac
		[ -z "$(uci changes adguardhome)" ]
		[ "$(uci get adguardhome.config.extra)" = preserve ]
	done
)

for operation in set_dnsmasq_upstream clear_managed_dnsmasq_upstream \
	set_firewall_redirect clear_firewall_redirect; do
	seed_config
	case "$operation" in
		*dnsmasq*) package=dhcp; change=dhcp.lan.start=222 ;;
		*) package=firewall; change=firewall.defaults.forward=ACCEPT ;;
	esac
	uci set "$change"
	before="$(uci changes "$package")"
	committed="$(cksum <"$test_tmp/config/$package")"
	if "$operation"; then
		printf 'pending CLI delta was accepted by %s\n' "$operation" >&2
		exit 1
	fi
	[ "$(uci changes "$package")" = "$before" ]
	[ "$(cksum <"$test_tmp/config/$package")" = "$committed" ]
	uci revert "$package"
done

# Upstream ownership commits the plugin package too, so protect its CLI delta.
seed_config
uci set adguardhome.luci.redirect=none
before="$(uci changes adguardhome)"
for operation in set_dnsmasq_upstream clear_managed_dnsmasq_upstream; do
	if "$operation"; then exit 1; fi
	[ "$(uci changes adguardhome)" = "$before" ]
	[ -z "$(uci changes dhcp)" ]
done
uci revert adguardhome

# Pending edits must not hide a committed owned firewall rule from cleanup.
for pending_change in delete-section delete-owner rename-section change-owner; do
	seed_config
	case "$pending_change" in
		delete-section) uci delete "firewall.$FIREWALL_SECTION" ;;
		delete-owner) uci delete "firewall.$FIREWALL_SECTION.$FIREWALL_OWNER_OPTION" ;;
		rename-section) uci rename "firewall.$FIREWALL_SECTION=renamed_redirect" ;;
		change-owner) uci set "firewall.$FIREWALL_SECTION.$FIREWALL_OWNER_OPTION=User-owned rule" ;;
	esac
	before="$(uci changes firewall)"
	committed="$(cksum <"$test_tmp/config/firewall")"
	if clear_firewall_redirect; then
		printf 'firewall cleanup accepted a pending ownership change: %s\n' "$pending_change" >&2
		exit 1
	fi
	[ "$(uci changes firewall)" = "$before" ]
	[ "$(cksum <"$test_tmp/config/firewall")" = "$committed" ]
	uci revert firewall
done
printf "config 'unterminated\n" >"$test_tmp/config/firewall"
committed="$(cksum <"$test_tmp/config/firewall")"
if clear_firewall_redirect; then
	printf 'firewall cleanup treated malformed committed UCI as absent ownership\n' >&2
	exit 1
fi
[ "$(cksum <"$test_tmp/config/firewall")" = "$committed" ]

# A pending deletion can hide the marker from ordinary `uci get`; cleanup must
# reject it before treating the managed takeover as absent. Malformed plugin
# UCI is likewise an error, never a successful no-op.
seed_config
uci delete adguardhome.luci.managed_dnsmasq_upstream
before="$(uci changes adguardhome)"
committed="$(cksum <"$test_tmp/config/dhcp")"
if clear_managed_dnsmasq_upstream; then exit 1; fi
[ "$(uci changes adguardhome)" = "$before" ]
[ "$(cksum <"$test_tmp/config/dhcp")" = "$committed" ]
uci revert adguardhome
printf "config 'unterminated\n" >"$test_tmp/config/adguardhome"
if clear_managed_dnsmasq_upstream; then exit 1; fi
[ "$(cksum <"$test_tmp/config/dhcp")" = "$committed" ]
seed_config

# An unrelated pending delta must not block a genuine no-op cleanup.
seed_config
uci delete adguardhome.luci.managed_dnsmasq_upstream
uci commit adguardhome
uci set dhcp.lan.start=222
before="$(uci changes dhcp)"
clear_managed_dnsmasq_upstream || exit 1
[ "$(uci changes dhcp)" = "$before" ]
uci revert dhcp
uci set "firewall.$FIREWALL_SECTION.name=User-owned rule"
uci commit firewall
uci set firewall.defaults.forward=ACCEPT
before="$(uci changes firewall)"
clear_firewall_redirect || exit 1
[ "$(uci changes firewall)" = "$before" ]
uci revert firewall

# Normal clean transactions still apply and remove precisely the owned state.
seed_config
clear_managed_dnsmasq_upstream || exit 1
[ -z "$(uci changes dhcp)" ]
[ -z "$(uci -q get dhcp.main.server || true)" ]
[ "$(uci get dhcp.main.noresolv)" = 1 ]
set_dnsmasq_upstream || exit 1
[ "$(uci get dhcp.main.server)" = '127.0.0.1#53335' ]
[ "$(uci get dhcp.main.noresolv)" = 1 ]
[ "$(uci get adguardhome.luci.managed_dnsmasq_noresolv_present)" = 1 ]
[ "$(uci get adguardhome.luci.managed_dnsmasq_noresolv_value)" = 1 ]
[ -z "$(uci changes dhcp)" ]
uci add_list "firewall.$FIREWALL_SECTION.dest_ip=192.0.2.53"
uci add_list "firewall.$FIREWALL_SECTION.dest_ip=2001:db8::53"
uci set "firewall.$FIREWALL_SECTION.enabled=0"
uci set "firewall.$FIREWALL_SECTION.src_ip=192.0.2.0/24"
uci commit firewall
set_firewall_redirect || exit 1
[ "$(uci get "firewall.$FIREWALL_SECTION.dest_port")" = 53335 ]
for stale_option in dest_ip enabled src_ip; do
	if uci -q get "firewall.$FIREWALL_SECTION.$stale_option"; then
		printf 'managed firewall redirect retained stale option: %s\n' "$stale_option" >&2
		exit 1
	fi
done
[ "$(uci get "firewall.$FIREWALL_SECTION.target")" = DNAT ]
[ "$(uci get "firewall.$FIREWALL_SECTION.src")" = lan ]
[ "$(uci get "firewall.$FIREWALL_SECTION.src_dport")" = 53 ]
[ "$(uci get "firewall.$FIREWALL_SECTION.family")" = ipv4 ]
clear_firewall_redirect || exit 1
if uci -q get "firewall.$FIREWALL_SECTION"; then exit 1; fi
[ -z "$(uci changes firewall)" ]
uci set firewall.defaults.forward=ACCEPT
before="$(uci changes firewall)"
clear_firewall_redirect || exit 1
[ "$(uci changes firewall)" = "$before" ]
uci revert firewall

# Real commits plus injected mutation/reload failures must retain ownership
# until the live rule is disabled. Every failure remains retryable, with no
# transaction delta that could hide the stanza from the next cleanup.
(
	uci_private() {
		case "$*" in
			"set firewall.$FIREWALL_SECTION.enabled=0")
				[ "$TEST_FW_FAILURE" != set ] || return 1 ;;
			"delete firewall.$FIREWALL_SECTION")
				[ "$TEST_FW_FAILURE" != delete ] || return 1 ;;
		esac
		uci_actual -q -c "$uci_private_dir" "$1" "$uci_private_dir/$2"
	}
	mv() {
		[ "$TEST_FW_FAILURE:$TEST_FW_RELOADS" != disable-commit:0 ] &&
			[ "$TEST_FW_FAILURE:$TEST_FW_RELOADS" != delete-commit:1 ] || return 1
		command mv "$@"
	}
	reload_service_if_present() {
		[ "$*" = '/etc/init.d/firewall reload' ] || return 1
		TEST_FW_RELOADS=$((TEST_FW_RELOADS + 1))
		[ "$(uci_actual get "$test_tmp/config/firewall.$FIREWALL_SECTION.enabled")" = 0 ] || return 1
		[ "$TEST_FW_FAILURE" != reload ] || return 1
		TEST_FW_LIVE=0
	}
	for failure in set disable-commit reload delete delete-commit; do
		TEST_FW_FAILURE=""
		seed_config
		TEST_FW_FAILURE="$failure"
		TEST_FW_RELOADS=0 TEST_FW_LIVE=1
		if clear_firewall_redirect; then
			printf 'firewall cleanup ignored %s failure\n' "$failure" >&2
			exit 1
		fi
		[ -z "$(uci_actual changes firewall)" ]
		[ "$(uci_actual get "$test_tmp/config/firewall.$FIREWALL_SECTION.$FIREWALL_OWNER_OPTION")" = "$FIREWALL_OWNER_VALUE" ]
		case "$failure" in
			set|disable-commit)
				[ "$TEST_FW_RELOADS:$TEST_FW_LIVE" = 0:1 ]
				if uci_actual -q get "firewall.$FIREWALL_SECTION.enabled"; then exit 1; fi ;;
			reload)
				[ "$TEST_FW_RELOADS:$TEST_FW_LIVE" = 1:1 ]
				[ "$(uci_actual get "firewall.$FIREWALL_SECTION.enabled")" = 0 ] ;;
			delete|delete-commit)
				[ "$TEST_FW_RELOADS:$TEST_FW_LIVE" = 1:0 ]
				[ "$(uci_actual get "firewall.$FIREWALL_SECTION.enabled")" = 0 ] ;;
		esac
		TEST_FW_FAILURE=""
		clear_firewall_redirect || exit 1
		[ "$TEST_FW_LIVE" = 0 ]
		[ -z "$(uci_actual changes firewall)" ]
		if uci_actual -q get "firewall.$FIREWALL_SECTION"; then exit 1; fi
		previous_reloads="$TEST_FW_RELOADS"
		clear_firewall_redirect || exit 1
		[ "$TEST_FW_RELOADS" = "$previous_reloads" ]
	done
)

# UCI accepts both scalar `option server` and list form. A scalar public
# resolver must block takeover, while an exact scalar managed value can be
# removed without losing its recovery marker prematurely.
printf "config dnsmasq 'main'\n option server '8.8.8.8'\n" | uci import dhcp
printf "config luci 'luci'\n" | uci import adguardhome
if set_dnsmasq_upstream; then
	printf 'scalar public DNS upstream was accepted\n' >&2
	exit 1
fi
[ "$(uci get dhcp.main.server)" = 8.8.8.8 ]
[ -z "$(uci changes dhcp)" ] && [ -z "$(uci changes adguardhome)" ]

printf "config dnsmasq 'main'\n option noresolv '1'\n option server '127.0.0.1#53335'\n" |
	uci import dhcp
printf "config luci 'luci'\n option managed_dnsmasq_upstream '53335'\n option managed_dnsmasq_noresolv_present '1'\n option managed_dnsmasq_noresolv_value '1'\n" |
	uci import adguardhome
clear_managed_dnsmasq_upstream || exit 1
if uci -q get dhcp.main.server ||
   uci -q get adguardhome.luci.managed_dnsmasq_upstream; then
	exit 1
fi
[ "$(uci get dhcp.main.noresolv)" = 1 ]

# AGH followed by a user-added generic upstream must stay first after
# a failed withdrawal. A later edit to either generation blocks rollback.
(
	dnsmasq_withdraw_policy() { DNSMASQ_RELOAD=reload DNSMASQ_ROLLBACK=1; }
	dns_port_listening() { [ "$dns_port" = 53335 ] && [ "$fault" != gone ]; }
	reload_service_if_present() {
		[ ! -e /proc/self/fd/181 ] || exit 1
		reloads=$((reloads + 1))
		[ "$reloads" = 1 ] && [ "$fault" != setup ] || return 0
		case "$fault" in
			old) printf '# changed\n' >>"$test_tmp/pinned" ;;
			new) printf '# changed\n' >>"$test_tmp/config/dhcp" ;;
			delta) uci set dhcp.main.localservice=1 ;;
		esac
		return 1
	}
	for test_fault in fail old new delta gone; do
		fault=setup reloads=0
		printf "config dnsmasq 'main'\n list server '/test.local/192.0.2.1'\n" | uci import dhcp
		printf "config luci 'luci'\n" | uci import adguardhome
		set_dnsmasq_upstream
		uci add_list dhcp.main.server=192.0.2.2
		uci commit dhcp
		printf '# keep formatting\n' >>"$test_tmp/config/dhcp"
		ln -f "$test_tmp/config/dhcp" "$test_tmp/pinned"
		cp "$test_tmp/config/dhcp" "$test_tmp/wanted"
		reloads=0 fault="$test_fault"
		if clear_managed_dnsmasq_upstream; then exit 1; fi
		[ ! -e /proc/self/fd/181 ]
		[ "$(uci get adguardhome.luci.managed_dnsmasq_upstream)" = 53335 ]
		if [ "$fault" = fail ]; then
			[ "$reloads" = 2 ]
			cmp "$test_tmp/config/dhcp" "$test_tmp/wanted"
			[ "$(uci get dhcp.main.server)" = '/test.local/192.0.2.1 127.0.0.1#53335 192.0.2.2' ]
		else
			[ "$reloads" = 1 ]
			[ "$(uci get dhcp.main.server)" = '/test.local/192.0.2.1 192.0.2.2' ]
			case "$fault" in
				new) grep -qx '# changed' "$test_tmp/config/dhcp" ;;
				delta) [ "$(uci get dhcp.main.localservice)" = 1 ]; uci revert dhcp ;;
			esac
		fi
	done
)

# A takeover owns only its temporary noresolv change.  Normal cleanup and a
# post-commit rollback must restore both the old value and option absence.
for previous_noresolv in absent 0 1; do
	if [ "$previous_noresolv" = absent ]; then
		printf "config dnsmasq 'main'\n" | uci import dhcp
	else
		printf "config dnsmasq 'main'\n option noresolv '%s'\n" \
			"$previous_noresolv" | uci import dhcp
	fi
	printf "config luci 'luci'\n" | uci import adguardhome
	set_dnsmasq_upstream || exit 1
	if [ "$previous_noresolv" = absent ]; then
		[ "$(uci get adguardhome.luci.managed_dnsmasq_noresolv_present)" = 0 ]
		if uci -q get adguardhome.luci.managed_dnsmasq_noresolv_value; then exit 1; fi
	else
		[ "$(uci get adguardhome.luci.managed_dnsmasq_noresolv_present)" = 1 ]
		[ "$(uci get adguardhome.luci.managed_dnsmasq_noresolv_value)" = \
			"$previous_noresolv" ]
	fi
	clear_managed_dnsmasq_upstream || exit 1
	if [ "$previous_noresolv" = absent ]; then
		if uci -q get dhcp.main.noresolv; then exit 1; fi
	else
		[ "$(uci get dhcp.main.noresolv)" = "$previous_noresolv" ]
	fi
	if uci -q get adguardhome.luci.managed_dnsmasq_noresolv_present ||
	   uci -q get adguardhome.luci.managed_dnsmasq_noresolv_value; then
		exit 1
	fi
done

printf "config dnsmasq 'main'\n option noresolv '0'\n" | uci import dhcp
printf "config luci 'luci'\n" | uci import adguardhome
TEST_SNAPSHOT_FAIL=1
if set_dnsmasq_upstream; then
	printf 'failed takeover unexpectedly succeeded\n' >&2
	exit 1
fi
TEST_SNAPSHOT_FAIL=0
[ "$(uci get dhcp.main.noresolv)" = 0 ]
if uci -q get dhcp.main.server ||
   uci -q get adguardhome.luci.managed_dnsmasq_upstream ||
   uci -q get adguardhome.luci.managed_dnsmasq_noresolv_present ||
   uci -q get adguardhome.luci.managed_dnsmasq_noresolv_value; then
	exit 1
fi

# OpenWrt config_get reads the last config_load snapshot. A failed restart
# occurs after commit, so rollback must refresh that snapshot before deleting
# its newly-added upstream, then restart with the original resolver settings.
(
	config_load() {
		[ "$1" = dhcp ] || return 1
		loaded_servers="$(uci -q get dhcp.main.server || true)"
	}
	config_get() {
		local actual="${4:-}"
		case "$3" in
			TYPE) actual=dnsmasq ;;
			disabled|port) actual="" ;;
			server_LENGTH) actual=1 ;;
			server) actual="$loaded_servers" ;;
			luci_adguardhome_owner) actual="$(uci -q get dhcp.main.luci_adguardhome_owner || true)" ;;
			*) return 1 ;;
		esac
		eval "$1=\$actual"
	}
	config_list_foreach() {
		local value
		for value in $loaded_servers; do "$3" "$value"; done
	}
	reload_service_if_present() {
		case "$restart_calls:$*" in
			'0:/etc/init.d/dnsmasq restart'|'1:/etc/init.d/dnsmasq restart 53335') ;;
			*) return 1 ;;
		esac
		restart_calls=$((restart_calls + 1))
		[ "$restart_calls" -gt 1 ]
	}
	for previous_noresolv in absent 0 1; do
		printf "config dnsmasq 'main'\n list server '/example.test/192.0.2.53'\n" | uci import dhcp
		if [ "$previous_noresolv" != absent ]; then
			uci set "dhcp.main.noresolv=$previous_noresolv"
			uci commit dhcp
		fi
		printf "config luci 'luci'\n" | uci import adguardhome
		restart_calls=0
		if set_dnsmasq_upstream; then exit 1; fi
		[ "$restart_calls" = 2 ]
		[ "$(uci get dhcp.main.server)" = /example.test/192.0.2.53 ]
		if [ "$previous_noresolv" = absent ]; then
			if uci -q get dhcp.main.noresolv; then exit 1; fi
		else
			[ "$(uci get dhcp.main.noresolv)" = "$previous_noresolv" ]
		fi
		if uci -q get adguardhome.luci.managed_dnsmasq_upstream; then exit 1; fi
		[ -z "$(uci changes dhcp)" ] && [ -z "$(uci changes adguardhome)" ]
	done
)

# A third-party edit arriving after the guard must never be committed or
# reverted. Inject it both inside the private copy and across slower barriers.
(
	for conflict in stage reload replace; do
		seed_config
		uci_private() {
			if [ "$conflict:$1" = stage:set ]; then
				uci set firewall.defaults.forward=ACCEPT
			fi
			uci_actual -q -c "$uci_private_dir" "$1" "$uci_private_dir/$2"
		}
		reload_service_if_present() {
			case "$conflict" in
				reload) uci set firewall.defaults.forward=ACCEPT ;;
				replace)
					uci set "firewall.$FIREWALL_SECTION.name=Foreign"
					uci commit firewall ;;
			esac
		}
		if clear_firewall_redirect; then exit 1; fi
		if [ "$conflict" = replace ]; then
			[ "$(uci get "$UCI_CONFIG_DIRECTORY/firewall.$FIREWALL_SECTION.name")" = Foreign ]
		else
			[ "$(uci get "$UCI_CONFIG_DIRECTORY/firewall.defaults.forward")" = REJECT ]
			[ "$(uci changes firewall)" = "firewall.defaults.forward='ACCEPT'" ]
			uci revert firewall
			conflict=none
			clear_firewall_redirect
		fi
	done
)
(
	seed_config
	clear_managed_dnsmasq_upstream
	memory_durability_barrier() { uci set dhcp.lan.start=222; }
	if set_dnsmasq_upstream; then exit 1; fi
	[ "$(uci changes dhcp)" = "dhcp.lan.start='222'" ]
	[ "$(uci get "$UCI_CONFIG_DIRECTORY/dhcp.lan.start")" = 100 ]
	if uci -q get dhcp.main.server; then exit 1; fi
	uci revert dhcp
	memory_durability_barrier() { :; }
	set_dnsmasq_upstream
	reload_service_if_present() { uci set adguardhome.luci.redirect=none; }
	if clear_managed_dnsmasq_upstream; then exit 1; fi
	[ "$(uci changes adguardhome)" = "adguardhome.luci.redirect='none'" ]
	if uci -q get "$UCI_CONFIG_DIRECTORY/adguardhome.luci.redirect"; then exit 1; fi
	[ "$(uci get adguardhome.luci.managed_dnsmasq_upstream)" = 53335 ]
	uci revert adguardhome
	reload_service_if_present() { :; }
	clear_managed_dnsmasq_upstream
)

# The token follows renamed/reordered instances. Never apply an old noresolv
# value to a replacement, even when it is the only remaining dnsmasq section.
for identity in replacement retry renamed copied-server; do
	printf "config dnsmasq 'main'\n option noresolv '0'\n" | uci import dhcp
	printf "config luci 'luci'\n" | uci import adguardhome
	set_dnsmasq_upstream
	[ "$(uci get dhcp.main.luci_adguardhome_owner)" = "$(uci get adguardhome.luci.managed_dnsmasq_owner)" ]
	case "$identity" in
		replacement|copied-server)
			uci delete dhcp.main
			uci set dhcp.new=dnsmasq
			uci set dhcp.new.noresolv=1
			uci add_list dhcp.new.server=192.0.2.1
			[ "$identity" != copied-server ] || uci add_list 'dhcp.new.server=127.0.0.1#53335'
			uci commit dhcp
			original="$(cksum <"$test_tmp/config/dhcp")"
			if [ "$identity" = replacement ]; then
				clear_managed_dnsmasq_upstream
			else
				if clear_managed_dnsmasq_upstream; then exit 1; fi
				[ "$(uci get adguardhome.luci.managed_dnsmasq_upstream)" = 53335 ]
			fi
			[ "$(cksum <"$test_tmp/config/dhcp")" = "$original" ]
			;;
		retry|renamed)
			uci set dhcp.new=dnsmasq
			uci set dhcp.new.noresolv=1
			uci reorder dhcp.new=0
			uci rename dhcp.main=moved
			uci commit dhcp
			if [ "$identity" = retry ]; then
				reload_service_if_present() { return 1; }
				if clear_managed_dnsmasq_upstream; then exit 1; fi
				if uci -q get dhcp.moved.server; then exit 1; fi
				[ "$(uci get adguardhome.luci.managed_dnsmasq_upstream)" = 53335 ]
			fi
			reload_service_if_present() { :; }
			clear_managed_dnsmasq_upstream
			[ "$(uci get dhcp.new.noresolv)" = 1 ]
			[ "$(uci get dhcp.moved.noresolv)" = 0 ]
			if uci -q get dhcp.moved.luci_adguardhome_owner ||
			   uci -q get adguardhome.luci.managed_dnsmasq_owner ||
			   uci -q get adguardhome.luci.managed_dnsmasq_upstream; then exit 1; fi
			;;
	esac
done

# A pending plugin edit must not keep forwarding to a dead core. Recover
# only an authenticated, committed marker, without publishing the delta.
(
	printf "config dnsmasq 'main'\n option noresolv '0'\n" | uci import dhcp
	printf "config luci 'luci'\n" | uci import adguardhome
	set_dnsmasq_upstream
	uci set adguardhome.luci.memory_writeback_interval=17
	uci set adguardhome.luci.managed_dnsmasq_upstream=1111
	pending="$(uci changes adguardhome)"
	committed="$(cksum <"$test_tmp/config/adguardhome")"
	load_settings() { return 2; }
	official_running() { [ "${TEST_RUNNING:-0}" = 1 ]; }
	ubus() { printf '%s' "${TEST_RESPAWN:-}"; }
	jsonfilter() { cat; }
	sleep() {
		[ "$1" = "${EXPECTED_DELAY:-2}" ] || exit 1
		TEST_RUNNING="${RESTART_DURING_WAIT:-0}"
	}
	clear_firewall_redirect() { :; }
	reload_service_if_present() { printf 'reload\n' >>"$test_tmp/dns-reloads"; }
	TEST_RESPAWN=false EXPECTED_DELAY=6 RESTART_DURING_WAIT=1 reconcile_core_locked
	[ "$(uci get dhcp.main.server)" = '127.0.0.1#53335' ]
	TEST_RUNNING=0
	RESTART_DURING_WAIT=1 reconcile_core_locked
	[ "$(uci get dhcp.main.server)" = '127.0.0.1#53335' ]
	TEST_RUNNING=0
	uci set dhcp.main.port=5053
	if reconcile_core_locked; then exit 1; fi
	[ "$(uci get dhcp.main.server)" = '127.0.0.1#53335' ]
	[ -n "$(uci changes dhcp)" ]
	uci revert dhcp
	reconcile_core_locked
	reconcile_core_locked
	[ "$(cat "$test_tmp/dns-reloads")" = reload ]
	[ "$(uci get dhcp.main.noresolv)" = 0 ]
	if uci -q get dhcp.main.server; then exit 1; fi
	[ "$(uci changes adguardhome)" = "$pending" ]
	[ "$(cksum <"$test_tmp/config/adguardhome")" = "$committed" ]
	uci revert adguardhome
	clear_managed_dnsmasq_upstream
	if uci -q get adguardhome.luci.managed_dnsmasq_upstream; then exit 1; fi
)

# The real settings loader must tell monitoring that an ordinary pending edit
# is busy, without stopping a healthy core or touching DNS/the user's delta.
printf "config adguardhome 'config'\n option enabled '1'\n option work_dir '/etc/AdGuardHome'\nconfig luci 'luci'\n option redirect 'none'\n" | uci import adguardhome
UCI_CONFIG_DIRECTORY="$test_tmp/config"
UCI_DELTA_DIRECTORY="$test_tmp/delta"
OFFICIAL_SERVICE=/bin/true
CORE_RUNNING=1
official_running() { [ "$CORE_RUNNING" = 1 ]; }
CORE_STOPS=0
DNS_CLEANUPS=0
clear_recorded_integration_locked() { DNS_CLEANUPS=$((DNS_CLEANUPS + 1)); }
wait_for_core_stopped() { CORE_RUNNING=0; CORE_STOPS=$((CORE_STOPS + 1)); }
uci set adguardhome.luci.memory_writeback_interval=120
before="$(uci changes adguardhome)"
committed="$(cksum <"$test_tmp/config/adguardhome")"
rc=0
load_settings light || rc=$?
[ "$rc:$MONITOR_SETTINGS_READY" = 2:0 ]
(
	official_running() { return 2; }
	if reconcile_core_locked; then exit 1; fi
	[ "$CORE_RUNNING:$CORE_STOPS:$DNS_CLEANUPS" = 1:0:0 ]
)
reconcile_core_locked
[ "$CORE_RUNNING:$CORE_STOPS:$DNS_CLEANUPS" = 1:0:0 ]
[ "$(uci changes adguardhome)" = "$before" ]
[ "$(cksum <"$test_tmp/config/adguardhome")" = "$committed" ]
uci revert adguardhome
ensure_managed_config_present
[ "$CORE_RUNNING:$CORE_STOPS:$DNS_CLEANUPS" = 1:0:0 ]

# A pending edit must not hide an unsafe committed file, and malformed UCI
# must still fail closed rather than being treated as a harmless busy round.
uci set adguardhome.luci.memory_writeback_interval=120
chmod 0666 "$test_tmp/config/adguardhome"
rc=0
reconcile_core_locked || rc=$?
[ "$rc:$CORE_RUNNING:$CORE_STOPS:$DNS_CLEANUPS" = 1:0:1:1 ]
chmod 0600 "$test_tmp/config/adguardhome"
uci revert adguardhome
printf "config 'unterminated\n" >"$test_tmp/config/adguardhome"
rc=0
reconcile_core_locked || rc=$?
[ "$rc:$CORE_STOPS:$DNS_CLEANUPS" = 1:2:2 ]
printf 'ok - real UCI rejects existing CLI deltas without committing or reverting them\n'

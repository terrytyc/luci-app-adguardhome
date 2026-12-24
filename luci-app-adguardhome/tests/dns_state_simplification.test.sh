#!/bin/sh

set -eu

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
init_file="${script_dir}/../root/etc/init.d/AdGuardHome"

require_text() {
	grep -Fq -- "$2" "$1" || {
		printf 'missing simplified DNS integration contract: %s\n' "$2" >&2
		exit 1
	}
}

reject_text() {
	if grep -Fq -- "$2" "$1"; then
		printf 'obsolete DNS integration state remains: %s\n' "$2" >&2
		exit 1
	fi
}

require_text "$init_file" 'MANAGED_DNSMASQ_UPSTREAM="managed_dnsmasq_upstream"'
for obsolete in \
	dnsmasq_snapshot \
	dnsmasq_active_fingerprint \
	'/var/run/AdGredir' \
	'.old_enabled' \
	'.old_redirect' \
	'.old_port' \
	'clear_exchange_mode()' \
	'exchange) redirect_mode='; do
	reject_text "$init_file" "$obsolete"
done

dns_body="$(sed -n '/^remember_first_dnsmasq() {$/,/^set_firewall_redirect() {$/p' "$init_file")"
printf '%s\n' "$dns_body" | grep -Fq 'add_list "${DNSMASQ_UCI}.server=${upstream}"' || {
	printf 'simplified DNS integration does not add only its exact upstream\n' >&2
	exit 1
}
printf '%s\n' "$dns_body" | grep -Fq 'delete "${DNSMASQ_UCI}.noresolv"' || {
	printf 'simplified DNS cleanup does not remove noresolv\n' >&2
	exit 1
}
if printf '%s\n' "$dns_body" | grep -Fq 'resolvfile'; then
	printf 'simplified DNS integration still modifies resolvfile\n' >&2
	exit 1
fi

# Source the coordinator under plain ash, then replace its OpenWrt interfaces
# with a small deterministic UCI/config model for behavioral coverage.
# shellcheck disable=SC1090
. "$script_dir/lib/function-body.sh"
eval "$(init_source "$init_file")"

test_tmp="$(mktemp -d "${TMPDIR:-/tmp}/luci-agh-dns-state.XXXXXX")"
trap 'rm -rf "$test_tmp"' EXIT HUP INT TERM
uci_log="${test_tmp}/uci.log"
: >"$uci_log"

config_context=aghmanager
config_load() {
	config_context="$1"
	printf 'load:%s\n' "$1" >>"$uci_log"
}
config_get() {
	local actual
	case "$config_context:$2:$3" in
		dhcp:cfg01411c:confdir) actual="$test_tmp" ;;
		dhcp:cfg01411c:serversfile) actual="$test_tmp/dynamic" ;;
		dhcp:cfg01411c:port) actual="${TEST_FRONTEND_PORT:-}" ;;
		dhcp:cfg01411c:disabled) actual="${TEST_FRONTEND_DISABLED:-}" ;;
		dhcp:cfg01411c:luci_adguardhome_owner) actual="${TEST_OWNER:-}" ;;
		dhcp:cfgsecond:luci_adguardhome_owner) actual="" ;;
		dhcp:cfg01411c:noresolv) actual="${TEST_NORESOLV:-}" ;;
		dhcp:cfg01411c:server_LENGTH)
			if [ -n "${TEST_SCALAR_SERVER:-}" ] || [ -z "${TEST_SERVERS:-}" ]; then actual=0; else actual=1; fi ;;
		dhcp:cfgsecond:server_LENGTH)
			if [ -n "${TEST_SECOND_SCALAR_SERVER:-}" ] || [ -z "${TEST_SECOND_SERVERS:-}" ]; then actual=0; else actual=1; fi ;;
		dhcp:cfg01411c:server) actual="${TEST_SCALAR_SERVER:-}" ;;
		dhcp:cfgsecond:server) actual="${TEST_SECOND_SCALAR_SERVER:-}" ;;
		"firewall:${FIREWALL_SECTION}:TYPE") actual="${TEST_FW_TYPE:-redirect}" ;;
		"firewall:${FIREWALL_SECTION}:${FIREWALL_OWNER_OPTION}") actual="${TEST_FW_OWNER:-$FIREWALL_OWNER_VALUE}" ;;
		"firewall:${FIREWALL_SECTION}:src") actual="${TEST_FW_SRC:-lan}" ;;
		"firewall:${FIREWALL_SECTION}:proto") actual="${TEST_FW_PROTO:-tcp udp}" ;;
		"firewall:${FIREWALL_SECTION}:src_dport") actual="${TEST_FW_SRC_PORT:-53}" ;;
		"firewall:${FIREWALL_SECTION}:dest_port") actual="${TEST_FW_DEST_PORT:-53335}" ;;
		"firewall:${FIREWALL_SECTION}:target") actual="${TEST_FW_TARGET:-DNAT}" ;;
		"firewall:${FIREWALL_SECTION}:family") actual="${TEST_FW_FAMILY:-ipv4}" ;;
		"firewall:${FIREWALL_SECTION}:reflection") actual="${TEST_FW_REFLECTION:-0}" ;;
		"firewall:${FIREWALL_SECTION}:enabled") actual="${TEST_FW_ENABLED:-}" ;;
		"firewall:${FIREWALL_SECTION}:dest_ip") actual="${TEST_FW_DEST_IP:-}" ;;
		"firewall:${FIREWALL_SECTION}:src_ip") actual="${TEST_FW_SRC_IP:-}" ;;
		"firewall:${FIREWALL_SECTION}:"*) actual="" ;;
		*) printf 'unexpected config_get: %s:%s:%s\n' "$config_context" "$2" "$3" >&2; return 1 ;;
	esac
	eval "$1=\$actual"
}
config_foreach() {
	[ "$2" = dnsmasq ] || return 1
	local section
	for section in ${TEST_DNSMASQ_SECTIONS:-cfg01411c}; do
		"$1" "$section"
	done
}
config_list_foreach() {
	local callback="$3" value values
	case "$config_context:$1:$2" in
		dhcp:cfg01411c:server) values="${TEST_SERVERS:-}" ;;
		dhcp:cfgsecond:server) values="${TEST_SECOND_SERVERS:-}" ;;
		"firewall:${FIREWALL_SECTION}:dest_ip") values="${TEST_FW_DEST_IP_LIST:-}" ;;
		"firewall:${FIREWALL_SECTION}:"*) values="" ;;
		*) return 1 ;;
	esac
	while IFS= read -r value; do
		[ -n "$value" ] || continue
		"$callback" "$value"
	done <<-EOF
	$values
	EOF
}
log_error() { printf 'log:%s\n' "$*" >>"$uci_log"; }
refresh_managed_config_snapshot() { printf 'snapshot\n' >>"$uci_log"; }
memory_durability_barrier() { printf 'barrier\n' >>"$uci_log"; }
reload_service_if_present() { printf 'reload:%s:%s\n' "$1" "$2" >>"$uci_log"; }
dnsmasq_restored_state_matches() { :; }
uci_config_revision() { printf 'fixture\n'; }
uci_revision_matches() { [ "$2" = fixture ]; }
uci_private() { uci -q "$@"; }
dns_edit_config() {
	local package="$1"
	shift 2
	"$@" && uci -q commit "$package" || return 1
	DNS_APPLIED_REVISION=fixture
}

uci() {
	[ "${1:-}" != -q ] || shift
	command="${1:-}"
	shift || true
	case "$command:$*" in
		get:aghmanager.luci.managed_dnsmasq_owner)
			[ -n "${TEST_MANAGED_OWNER:-}" ] || return 1
			printf '%s\n' "$TEST_MANAGED_OWNER"; return 0 ;;
		set:aghmanager.luci.managed_dnsmasq_owner=*) TEST_MANAGED_OWNER="${1#*=}" ;;
		delete:aghmanager.luci.managed_dnsmasq_owner) unset TEST_MANAGED_OWNER ;;
		get:dhcp.cfg01411c.luci_adguardhome_owner)
			[ -n "${TEST_OWNER:-}" ] || return 1
			printf '%s\n' "$TEST_OWNER"; return 0 ;;
		set:dhcp.cfg01411c.luci_adguardhome_owner=*) TEST_OWNER="${1#*=}" ;;
		delete:dhcp.cfg01411c.luci_adguardhome_owner) unset TEST_OWNER ;;
		export:*) [ "$*" != "${TEST_UNREADABLE_PACKAGE:-}" ]; return ;;
		changes:*)
			[ "$*" != "${TEST_UNREADABLE_PACKAGE:-}" ] || return 1
			[ "$*" != "${TEST_PENDING_PACKAGE:-}" ] || printf 'pending edit\n'
			return 0
			;;
		"get:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.redirect")
			printf '%s\n' "${TEST_MODE:-none}"
			return 0
			;;
		"get:firewall.${FIREWALL_SECTION}.${FIREWALL_OWNER_OPTION}")
			[ "${TEST_FIREWALL_RECORDED:-0}" = 1 ] || return 1
			printf '%s\n' "$FIREWALL_OWNER_VALUE"
			return 0
			;;
		"get:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_UPSTREAM}")
			[ -n "${TEST_MANAGED_PORT:-}" ] || return 1
			printf '%s\n' "$TEST_MANAGED_PORT"
			return 0
			;;
		"get:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_PRESENT}")
			[ -n "${TEST_MANAGED_NORESOLV_PRESENT:-}" ] || return 1
			printf '%s\n' "$TEST_MANAGED_NORESOLV_PRESENT"
			return 0
			;;
		"get:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_VALUE}")
			[ "${TEST_MANAGED_NORESOLV_VALUE_SET:-0}" = 1 ] || return 1
			printf '%s\n' "${TEST_MANAGED_NORESOLV_VALUE:-}"
			return 0
			;;
		"get:dhcp.cfg01411c.noresolv")
			[ -n "${TEST_NORESOLV:-}" ] || return 1
			printf '%s\n' "$TEST_NORESOLV"
			return 0
			;;
		"set:dhcp.cfg01411c.noresolv="*)
			TEST_NORESOLV="${1#*=}"
			;;
		"add_list:dhcp.cfg01411c.server="*)
			TEST_SERVERS="${TEST_SERVERS:-}${TEST_SERVERS:+
}${1#*=}"
			;;
		"del_list:dhcp.cfg01411c.server="*)
			TEST_SERVERS="$(printf '%s\n' "${TEST_SERVERS:-}" |
				awk -v removed="${1#*=}" '$0 != removed')"
			;;
		"del_list:dhcp.cfgsecond.server="*)
			TEST_SECOND_SERVERS="$(printf '%s\n' "${TEST_SECOND_SERVERS:-}" |
				awk -v removed="${1#*=}" '$0 != removed')"
			;;
		"delete:dhcp.cfg01411c.server") unset TEST_SCALAR_SERVER ;;
		"delete:dhcp.cfgsecond.server") unset TEST_SECOND_SCALAR_SERVER ;;
		"delete:dhcp.cfg01411c.noresolv")
			unset TEST_NORESOLV
			;;
		"set:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_UPSTREAM}="*)
			TEST_MANAGED_PORT="${1#*=}"
			;;
		"set:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_PRESENT}="*)
			TEST_MANAGED_NORESOLV_PRESENT="${1#*=}"
			;;
		"set:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_VALUE}="*)
			TEST_MANAGED_NORESOLV_VALUE="${1#*=}"
			TEST_MANAGED_NORESOLV_VALUE_SET=1
			;;
		"delete:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_PRESENT}")
			unset TEST_MANAGED_NORESOLV_PRESENT
			;;
		"delete:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_NORESOLV_VALUE}")
			TEST_MANAGED_NORESOLV_VALUE_SET=0
			unset TEST_MANAGED_NORESOLV_VALUE
			;;
		"delete:${PLUGIN_CONFIG}.${PLUGIN_SECTION}.${MANAGED_DNSMASQ_UPSTREAM}")
			TEST_MANAGED_PORT=""
			;;
	esac
	printf '%s:%s\n' "$command" "$*" >>"$uci_log"
	return 0
}

# A committed rename changes the UCI key before the running procd key.
# Verify the old sole listener for rollback and the new one after restart.
(
	config_context=dhcp
	DNSMASQ_SECTION=cfg01411c
	DNSMASQ_COUNT=1
	DNSMASQ_CLEANUP_UPSTREAM=127.0.0.1#53335
	TEST_SERVERS="$DNSMASQ_CLEANUP_UPSTREAM"
	TEST_NORESOLV=1
	registrations_mock=true
	ubus() { printf '%s\n' '{"dnsmasq":{"instances":{"old":{"running":true}}}}'; }
	jsonfilter() {
		cat >/dev/null
		[ "$2" = '@.dnsmasq.instances[*].running' ] || return 1
		printf '%s\n' "$registrations_mock"
	}
	dnsmasq_frontend_listening() { [ "$1" = sole ]; }
	dnsmasq_withdraw_policy token
	[ "$DNSMASQ_RELOAD:$DNSMASQ_CHECK_SECTION:$DNSMASQ_ROLLBACK" = verify:cfg01411c:1 ]
	registrations_mock='true
false'
	if dnsmasq_withdraw_policy token; then exit 1; fi
	ubus() { echo '{}'; }
	dnsmasq_instances_absent() { return 1; }
	if dnsmasq_withdraw_policy token; then exit 1; fi
	dnsmasq_instances_absent() { return 0; }
	dnsmasq_withdraw_policy token
	[ "$DNSMASQ_RELOAD" = skip ]
)
dnsmasq_withdraw_policy() { DNSMASQ_RELOAD=reload; }
wait_for_dnsmasq_frontend() { :; }
# Only registered crash exits whose procd respawn policy is exhausted
# may consume a retry. Preserve the hourly budget across short revivals.
(
	NORMALIZER_RUNTIME_DIR="$test_tmp"
	DNSMASQ_SECTION=main DNSMASQ_UCI=dhcp.main dns_port=53335
	mock_time=100
	dnsmasq_repair_lock() { :; }
	monotonic_seconds() { echo "$mock_time"; }
	uci_guard_no_delta() { :; }
	uci_config_revision() { echo fixture; }
	uci_revision_matches() { [ "$*" = 'dhcp fixture' ]; }
	uci() {
		case "$3" in
			*managed_dnsmasq_upstream) echo 53335 ;;
			*managed_dnsmasq_owner|*luci_adguardhome_owner) echo token ;;
			*) return 1 ;;
		esac
	}
	ubus() { printf '%s\n' "$mock_services"; }
	jsonfilter() {
		cat >/dev/null
		case "$2" in
			*.running) echo false ;;
			*.respawn) [ "$respawning" = 1 ] ;;
			*.command*) echo /usr/sbin/dnsmasq ;;
			*.exit_code) echo 9 ;;
			*) return 1 ;;
		esac
	}
	reload_service_if_present() { echo restart >>"$test_tmp/restarts"; }
	mock_services='{}'
	dnsmasq_recover_registered token
	mock_services='{"dnsmasq":{"instances":{"main":{"running":false}}}}'
	respawning=1
	dnsmasq_recover_registered token
	[ ! -e "$test_tmp/restarts" ]
	respawning=0
	dnsmasq_recover_registered token
	if dnsmasq_recover_registered token; then exit 1; fi
	mock_time=160
	dnsmasq_recover_registered token
	mock_time=280
	dnsmasq_recover_registered token
	mock_time=600
	if dnsmasq_recover_registered token; then exit 1; fi
	[ "$(wc -l <"$test_tmp/restarts")" = 3 ]
	# An exhausted, still-registered instance may need both repairs.
	# Restore the saved list first and restart exactly once.
	mock_time=3700
	repaired=0
	dns_edit_config() {
		[ "$*" = 'dhcp fixture dnsmasq_list_managed_server token' ] || return 1
		DNS_APPLIED_REVISION=fixture
	}
	memory_durability_barrier() { :; }
	reload_service_if_present() {
		[ "$repaired" = 1 ] && echo restart >>"$test_tmp/restarts"
	}
	dnsmasq_recover_registered token '127.0.0.1#53335'
	[ "$(wc -l <"$test_tmp/restarts")" = 4 ]
)
TEST_SERVERS='/example.test/192.0.2.53'
load_dnsmasq_section
if TEST_FRONTEND_PORT=0 dnsmasq_takeover_is_safe; then exit 1; fi
if TEST_FRONTEND_DISABLED=1 dnsmasq_takeover_is_safe; then exit 1; fi
TEST_FRONTEND_PORT=5353 dnsmasq_takeover_is_safe
(
	config_foreach() { :; }
	dnsmasq_instances_absent() { return 1; }
	if load_dnsmasq_section 127.0.0.1#53335; then exit 1; fi
	dnsmasq_instances_absent() { return 0; }
	if load_dnsmasq_section; then exit 1; fi
	load_dnsmasq_section 127.0.0.1#53335
	[ -z "$DNSMASQ_SECTION" ] && [ "$DNSMASQ_COUNT" = 0 ]
)
for conditional in '//9.9.9.9' '/example.test/' '/example.test/#' \
	'/foo.test/bar.test/9.9.9.9' '/*.example.test/9.9.9.9' \
	'/*example.test/9.9.9.9' '/.example.test/9.9.9.9'; do
	TEST_SERVERS="$conditional"
	load_dnsmasq_section
	dnsmasq_takeover_is_safe
done
TEST_MANAGED_PORT=53335
TEST_NORESOLV=1
dns_port=53335
for generic in '9.9.9.9' '/#/9.9.9.9' '/*/9.9.9.9' '/./9.9.9.9' \
	'/.../9.9.9.9' '/example.test/#/9.9.9.9' '/*./9.9.9.9' '/example.test/*./foo/9.9.9.9' \
	'/"#"/9.9.9.9' '/foo/"*"/9.9.9.9' '/"."/9.9.9.9' '/\*/9.9.9.9' \
	'/example.test/*/other.test/9.9.9.9' '/example.test/.../9.9.9.9'; do
	TEST_SERVERS="/example.test/192.0.2.53
${generic}"
	load_dnsmasq_section
	if dnsmasq_takeover_is_safe; then
		printf 'generic dnsmasq upstream was accepted: %s\n' "$generic" >&2
		exit 1
	fi
	TEST_SERVERS="${TEST_SERVERS}
127.0.0.1#53335"
	if dnsmasq_integration_matches; then
		printf 'active DNS validation ignored a generic upstream: %s\n' "$generic" >&2
		exit 1
	fi
done
TEST_SERVERS=''
TEST_SCALAR_SERVER=9.9.9.9
load_dnsmasq_section
if dnsmasq_takeover_is_safe; then
	printf 'scalar generic dnsmasq upstream was accepted\n' >&2
	exit 1
fi
unset TEST_SCALAR_SERVER

: >"$uci_log"
dns_port=53335
TEST_SERVERS="/example.test/192.0.2.53
9.9.9.9"
if set_dnsmasq_upstream; then
	printf 'DNS takeover succeeded despite an existing generic upstream\n' >&2
	exit 1
fi
[ "$(grep -c '^load:dhcp$' "$uci_log")" = 1 ]
if grep -Eq '^(add_list|set|delete|del_list|commit):' "$uci_log"; then
	printf 'rejected DNS takeover changed UCI state\n' >&2
	exit 1
fi

: >"$uci_log"
TEST_SERVERS='/example.test/192.0.2.53'
TEST_MANAGED_PORT=''
set_dnsmasq_upstream
[ "$(grep -c '^load:dhcp$' "$uci_log")" = 1 ]
[ "$(grep -c '^reload:/etc/init.d/dnsmasq:restart$' "$uci_log")" = 1 ]
for expected in \
	'add_list:dhcp.cfg01411c.server=127.0.0.1#53335' \
		'set:dhcp.cfg01411c.noresolv=1' \
		'set:aghmanager.luci.managed_dnsmasq_upstream=53335' \
		'set:aghmanager.luci.managed_dnsmasq_noresolv_present=1' \
		'set:aghmanager.luci.managed_dnsmasq_noresolv_value=1' \
		'commit:dhcp' \
	'commit:aghmanager' \
	'reload:/etc/init.d/dnsmasq:restart'; do
	grep -Fqx -- "$expected" "$uci_log" || {
		printf 'DNS takeover omitted operation: %s\n' "$expected" >&2
		exit 1
	}
done
if grep -Fq 'delete:dhcp.cfg01411c.server' "$uci_log"; then
	printf 'DNS takeover replaced existing conditional server entries\n' >&2
	exit 1
fi

: >"$uci_log"
TEST_MANAGED_PORT=53335
clear_managed_dnsmasq_upstream
for expected in \
	'del_list:dhcp.cfg01411c.server=127.0.0.1#53335' \
	'set:dhcp.cfg01411c.noresolv=1' \
	'delete:aghmanager.luci.managed_dnsmasq_noresolv_present' \
	'delete:aghmanager.luci.managed_dnsmasq_noresolv_value' \
	'delete:aghmanager.luci.managed_dnsmasq_upstream'; do
	grep -Fqx -- "$expected" "$uci_log" || {
		printf 'DNS cleanup omitted operation: %s\n' "$expected" >&2
		exit 1
	}
done

# Exact noresolv ownership includes both absence and a false pre-existing value.
for previous_noresolv in absent 0; do
	: >"$uci_log"
	TEST_SERVERS='/example.test/192.0.2.53'
	TEST_MANAGED_PORT=''
	unset TEST_MANAGED_NORESOLV_PRESENT TEST_MANAGED_NORESOLV_VALUE
	TEST_MANAGED_NORESOLV_VALUE_SET=0
	if [ "$previous_noresolv" = absent ]; then
		unset TEST_NORESOLV
	else
		TEST_NORESOLV="$previous_noresolv"
	fi
	set_dnsmasq_upstream
	grep -Fqx -- "set:aghmanager.luci.managed_dnsmasq_noresolv_present=$([ "$previous_noresolv" = absent ] && printf 0 || printf 1)" "$uci_log"
	if [ "$previous_noresolv" != absent ]; then
		grep -Fqx -- "set:aghmanager.luci.managed_dnsmasq_noresolv_value=${previous_noresolv}" "$uci_log"
	fi
	: >"$uci_log"
	TEST_MANAGED_PORT=53335
	clear_managed_dnsmasq_upstream
	if [ "$previous_noresolv" = absent ]; then
		grep -Fqx -- 'delete:dhcp.cfg01411c.noresolv' "$uci_log"
	else
		grep -Fqx -- "set:dhcp.cfg01411c.noresolv=${previous_noresolv}" "$uci_log"
	fi
done
TEST_NORESOLV=1
unset TEST_MANAGED_NORESOLV_PRESENT TEST_MANAGED_NORESOLV_VALUE
TEST_MANAGED_NORESOLV_VALUE_SET=0

# Cleanup may locate its unique recorded upstream after another dnsmasq
# instance is added, but takeover remains single-instance only.
TEST_DNSMASQ_SECTIONS='cfg01411c cfgsecond'
TEST_SERVERS='/example.test/192.0.2.53'
TEST_SECOND_SERVERS="/second.test/192.0.2.54
127.0.0.1#53335"
TEST_MANAGED_PORT=53335
: >"$uci_log"
clear_managed_dnsmasq_upstream
grep -Fqx -- 'del_list:dhcp.cfgsecond.server=127.0.0.1#53335' "$uci_log"
if grep -Fq 'dhcp.cfg01411c' "$uci_log"; then
	printf 'DNS cleanup modified an unrelated dnsmasq instance\n' >&2
	exit 1
fi
: >"$uci_log"
if set_dnsmasq_upstream; then
	printf 'DNS takeover accepted multiple dnsmasq instances\n' >&2
	exit 1
fi
if grep -Eq '^(add_list|set|delete|del_list|commit):' "$uci_log"; then
	printf 'rejected multi-instance takeover changed UCI state\n' >&2
	exit 1
fi

# More than one section containing the recorded upstream is ambiguous and
# must fail before any UCI mutation.
TEST_SERVERS='127.0.0.1#53335'
TEST_SECOND_SERVERS='127.0.0.1#53335'
TEST_MANAGED_PORT=53335
: >"$uci_log"
if clear_managed_dnsmasq_upstream; then
	printf 'ambiguous managed dnsmasq upstream was cleaned\n' >&2
	exit 1
fi
if grep -Eq '^(add_list|set|delete|del_list|commit):' "$uci_log"; then
	printf 'ambiguous DNS cleanup changed UCI state\n' >&2
	exit 1
fi
TEST_DNSMASQ_SECTIONS=cfg01411c
TEST_SECOND_SERVERS=''

TEST_MANAGED_PORT=53335
TEST_NORESOLV=1
dns_port=53335
(
	TEST_SERVERS=''
	TEST_SCALAR_SERVER=127.0.0.1#53335
	if dnsmasq_integration_matches; then
		echo 'ignored scalar upstream reported as active' >&2
		exit 1
	fi
	TEST_OWNER=other-instance
	TEST_MANAGED_OWNER=''
	: >"$uci_log"
	if clear_managed_dnsmasq_upstream || grep -Eq '^(set|delete|del_list|commit):' "$uci_log"; then
		echo 'legacy marker matched a different owner' >&2
		exit 1
	fi
	TEST_SCALAR_SERVER=''
	TEST_SERVERS=127.0.0.1#53335
	if dnsmasq_integration_matches; then
		echo 'legacy marker validated a different owner' >&2
		exit 1
	fi
)
TEST_SERVERS="/example.test/192.0.2.53
127.0.0.1#53335"
config_context=aghmanager
: >"$uci_log"
dnsmasq_integration_matches
[ "$config_context" = aghmanager ]
[ "$(grep -c '^load:dhcp$' "$uci_log")" = 1 ]
TEST_SERVERS="${TEST_SERVERS}
9.9.9.9"
if dnsmasq_integration_matches; then
	printf 'active DNS validation accepted a bypassing generic upstream\n' >&2
	exit 1
fi

# Nine fields come from one firewall config snapshot.  Its temporary config
# context must not replace the caller's already-loaded aghmanager context.
dns_ipv6_listening() { [ "${TEST_IPV6:-0}" = 1 ]; }
config_context=aghmanager
: >"$uci_log"
firewall_integration_matches
[ "$config_context" = aghmanager ]
[ "$(grep -c '^load:firewall$' "$uci_log")" = 1 ]
if grep -q '^get:firewall[.]' "$uci_log"; then
	printf 'firewall matching still forks individual UCI readers\n' >&2
	exit 1
fi
for changed in TEST_FW_TYPE TEST_FW_OWNER TEST_FW_SRC TEST_FW_PROTO \
	TEST_FW_SRC_PORT TEST_FW_DEST_PORT TEST_FW_TARGET TEST_FW_FAMILY TEST_FW_REFLECTION \
	TEST_FW_ENABLED TEST_FW_DEST_IP TEST_FW_DEST_IP_LIST TEST_FW_SRC_IP; do
	eval "$changed=unexpected"
	if firewall_integration_matches; then
		printf 'firewall mismatch accepted: %s\n' "$changed" >&2
		exit 1
	fi
	unset "$changed"
done
TEST_IPV6=1
if firewall_integration_matches; then
	printf 'IPv6 listener accepted without matching firewall family\n' >&2
	exit 1
fi
TEST_FW_FAMILY=any
firewall_integration_matches

# Status uses the same matching rules without reconciling or waiting.  Even
# none mode verifies that no plugin-owned takeover remains, without DNS probes.
(
	init_source "$init_file" | sed \
		-e "s|/var/run/luci-app-adguardhome-core|$test_tmp/core-run|g" \
		-e "s|/etc/luci-app-adguardhome-core|$test_tmp/core-data|g" \
		-e "s|/usr/share/luci-app-adguardhome/core-manager.sh|$test_tmp/core-manager.sh|g" >"$test_tmp/coordinator"
	for action in integration_status web_listening overview_status; do
		. "$test_tmp/coordinator"
		[ -z "$USE_PROCD" ]
	done
	[ ! -e "$test_tmp/core-run" ]
	action=restart
	. "$test_tmp/coordinator"
	[ "$USE_PROCD" = 1 ] && [ /proc/self/fd/180 -ef "$test_tmp/core-run/switch.lock" ]
)
INTEGRATION_LOCK="${test_tmp}/integration.lock"
: >"$INTEGRATION_LOCK"
load_settings() { printf 'unexpected-settings\n' >>"$uci_log"; return 1; }
run_locked() { printf 'unexpected-lock\n' >>"$uci_log"; return 1; }
wait_for_core_ready() { printf 'unexpected-wait\n' >>"$uci_log"; return 1; }
dns_port_listening() { printf 'probe\n' >>"$uci_log"; [ "${TEST_LISTENING:-1}" = 1 ]; }
dnsmasq_frontend_listening() { [ "${TEST_FRONTEND_READY:-1}" = 1 ]; }
# Use the real generated-file reader without consulting host services.
for fn in passwall_shared_dns dnsmasq_generated_matches; do
	eval "$(function_body "$init_file" "$fn" | sed 's|/var/etc/dnsmasq.conf|$test_tmp/dnsmasq.conf|g; s|/etc/init.d/passwall|$test_tmp/passwall|g')"
done
generated="$test_tmp/dnsmasq.conf.cfg01411c"
expect_status() {
	local expected="$1" rc=0
	shift
	integration_status "$@" || rc=$?
	[ "$rc" = "$expected" ] || { printf 'unexpected integration status: %s (expected %s)\n' "$rc" "$expected" >&2; exit 1; }
}
: >"$uci_log"
TEST_MODE=none TEST_MANAGED_PORT=''
expect_status 0 53335 none
! grep -q '^probe$' "$uci_log" || exit 1
TEST_FIREWALL_RECORDED=1 expect_status 1 53335 none
TEST_MANAGED_PORT=53335
expect_status 1 53335 none
TEST_MODE=dnsmasq-upstream TEST_SERVERS='127.0.0.1#53335'
expect_status 1 53335 dnsmasq-upstream
printf 'conf-dir=%s\n' "$test_tmp" >"$generated"
expect_status 1 53335 dnsmasq-upstream
# A separate servers file can carry only conditional routes. Its mere
# presence neither proves a second default nor permits a blind restart.
printf 'servers-file=%s/dynamic\n' "$test_tmp" >>"$generated"
printf 'server=/test.example.org/127.0.0.2#53\n' >"$test_tmp/dynamic"
(
	DNSMASQ_SECTION=cfg01411c PW_CONF_DIR="$test_tmp" PW_SHARED=
	rc=0
	dnsmasq_generated_matches 53335 || rc=$?
	[ "$rc" = 2 ]
	config_context=dhcp DNSMASQ_MONITOR=1
	rc=0
	dnsmasq_generated_matches 53335 || rc=$?
	[ "$rc" = 1 ]
	printf '%s\n' '# local zones' 'server=//192.0.2.1' 'server=/*.example.org/lan/::1#53' \
		'server=/test.example.org/#' 'server=/internal/' >"$test_tmp/dynamic"
	rc=0
	dnsmasq_generated_matches 53335 || rc=$?
	[ "$rc" = 1 ]
	for other in 'server=/#/127.0.0.1' 'server=192.0.2.1' 'server=/lan/*/192.0.2.1' 'conf-file=/other' \
		'server=/*./192.0.2.1' 'server=/lan/*./test/::1' 'server=/"#"/::1' 'server=/lan/"*"/::1' \
		'server=/\*/192.0.2.1' 'server=/"."/192.0.2.1'; do
		printf '%s\n' "$other" >"$test_tmp/dynamic"
		rc=0
		dnsmasq_generated_matches 53335 || rc=$?
		[ "$rc" = 2 ]
	done
	printf 'server=/test.example.org/127.0.0.2#53\n' >"$test_tmp/dynamic"
)
printf 'server=127.0.0.1#53335\n' >>"$generated"
expect_status 0 53335 dnsmasq-upstream
cp "$generated" "$test_tmp/saved"
for foreign in '127.0.0.1#53335' '127.0.0.1#5353' '/#/127.0.0.1' '/lan/*/127.0.0.1' '/.../127.0.0.1' \
	'/*./127.0.0.1' '/lan/*./test/::1' '/"#"/::1' '/lan/"*"/::1' '/\*/127.0.0.1'; do
	printf 'server=%s\n' "$foreign" >>"$generated"
	expect_status 1 53335 dnsmasq-upstream
	cp "$test_tmp/saved" "$generated"
done
for suffix in '' ',*.conf,.bak' ',*.txt,*.conf' ',*,.bak' ',dnsmasq-passwall.conf'; do
	dnsmasq_includes_fragment "/tmp/dns$suffix" dnsmasq-passwall.conf || exit 1
done
for suffix in ',*.ini' ',.conf' ',*.conf,.conf' ',.conf,*.conf' ',*dnsmasq-passwall.conf'; do
	if dnsmasq_includes_fragment "/tmp/dns$suffix" dnsmasq-passwall.conf; then exit 1; fi
done
if dnsmasq_includes_fragment 'relative,*.conf' dnsmasq-passwall.conf; then exit 1; fi
TEST_FRONTEND_READY=0 expect_status 1 53335 dnsmasq-upstream
TEST_FRONTEND_READY=0 dnsmasq_integration_matches
TEST_PENDING_PACKAGE=dhcp expect_status 2 53335 dnsmasq-upstream
TEST_LISTENING=0 expect_status 1 53335 dnsmasq-upstream
TEST_SERVERS='9.9.9.9' expect_status 1 53335 dnsmasq-upstream
TEST_MODE=redirect TEST_MANAGED_PORT=''
expect_status 0 53335 redirect
TEST_FW_DEST_PORT=55353 expect_status 1 53335 redirect
TEST_UNREADABLE_PACKAGE=firewall expect_status 2 53335 redirect
TEST_PENDING_PACKAGE=aghmanager expect_status 2 53335 redirect
expect_status 2 53335 none
for port in 0 65536 053335 -1 invalid ''; do expect_status 2 "$port" redirect; done
expect_status 2 53335 invalid
expect_status 2 53335 redirect extra
exec 199<"$INTEGRATION_LOCK"
/usr/bin/flock -x 199
expect_status 2 53335 redirect
/usr/bin/flock -u 199
exec 199<&-
INTEGRATION_LOCK="${test_tmp}/missing.lock"
expect_status 2 53335 redirect
[ ! -e "$INTEGRATION_LOCK" ]
if grep -Eq '^(unexpected-|add_list:|set:|delete:|del_list:|commit:|reload:|snapshot)' "$uci_log"; then
	printf 'integration status entered a mutating or blocking path\n' >&2
	exit 1
fi

printf 'ok - simplified DNS ownership state and exact dnsmasq lifecycle\n'

# Runtime identity used to reuse a core only while its startup inputs match.
define AdGuardHome/CoreRuntime
core_runtime_fingerprint() (
	local snapshot official package yaml_hash digest certificate_hash="" key_hash=""
	local work_identity data_identity=absent
	local TLS_PREFLIGHT_ONLY=1
	# ash unwinds function locals before EXIT traps; this subshell already
	# isolates the cleanup pathname from every caller.
	runtime_check_directory="$$(mktemp -d /tmp/AdGuardHome-runtime-check.XXXXXX)" || exit 1
	trap 'rm -rf "$$runtime_check_directory"' EXIT
	snapshot="$${runtime_check_directory}/AdGuardHome.yaml"
	snapshot_config_file "$$config_file" "$$snapshot" "" "" || exit 1
	yaml_hash="$$SNAPSHOT_CONFIG_HASH"
	# Known first-start serializations of the shipped template.
	# Match the full bytes after --check-config (0.107.76 / schema 34,
	# 1.0.1 and 1.0.3 / migrated schema 35) to the core output. Never
	# trust arbitrary rewrites observed while waiting for a listener.
	# The real-APK profile checks the first Apply before any restart.
	if [ "$${1:-}" = startup ]; then
		case "$$yaml_hash" in
			b4444ea895489e86928ea696aa415a7679ad9ecf74cd01067749ad1a93e00425)
				yaml_hash=9e51f070074841c67e4a3274b556dbb6f201c30f7c997f19b61823b8501630cd ;;
			8290c63d66de89b2524381cc31d4a35e000220e5d40b9e1366864d3070390c8f)
				# Both versions migrate the same template but serialize it
				# differently. For unknown versions require unchanged bytes.
				case "$$(/bin/sh /usr/share/luci-app-adguardhome/core-manager.sh version)" in
					1.0.1) yaml_hash=a6389c97275aef65b684970bfd393063058e1e210044023ec91959ff55a4e470 ;;
					1.0.3) yaml_hash=796a5aca72ca3bfab34ad305aa918020bb550978bb290a2a41b12873ae25e8d0 ;;
				esac ;;
		esac
	fi
	if [ "$${1:-}" = previous-tls ]; then
		# 1.0.3 emits the same TLS mapping as 1.0.1 in a different
		# order. Reconstruct just those exact lines, then compare the
		# entire startup fingerprint. No aliases, comments, multiline
		# secrets, duplicate fields or other normalization are accepted.
		yaml_hash="$$(/usr/bin/ucode -e '
			import { readfile } from "fs";
			import { sha256 } from "digest";
			let y = readfile(ARGV[0], 524289);
			if (!y || length(y) > 524288 || index(y, "tls:") == 0) exit(1);
			let a = index(y, "\ntls:\n"), b = index(y, "\nquerylog:\n");
			if (a < 0 || a != rindex(y, "\ntls:\n") || b <= a + 6 || b - a > 4096) exit(1);
			let lines = split(substr(y, a + 6, b - a - 6), "\n");
			let keys = split("certificate_chain certificate_path dnscrypt_config_file server_name private_key private_key_path port_dnscrypt port_dns_over_quic port_dns_over_tls port_https enabled force_https strict_sni_check", " ");
			if (length(lines) != length(keys)) exit(1);
			let fields = {}, old = [];
			for (let i = 0; i < length(keys); i++) {
				if (index(lines[i], "  " + keys[i] + ": ") != 0 ||
				    !match(lines[i], /^  [a-z_]+: (""|[a-zA-Z0-9_.\/-]+)$$/)) exit(1);
				fields[keys[i]] = lines[i];
			}
			for (let key in split("enabled server_name force_https port_https port_dns_over_tls port_dns_over_quic port_dnscrypt dnscrypt_config_file certificate_chain private_key certificate_path private_key_path strict_sni_check", " "))
				push(old, fields[key]);
			print(sha256(substr(y, 0, a + 6) + join("\n", old) + substr(y, b)));
		' "$$snapshot")" || exit 1
	fi
	if [ "$${1:-}" = previous-migration ]; then
		# Recreate the exact schema-35 checker output for a customized
		# template. This only runs after a readiness fingerprint mismatch.
		# Compare its full bytes, never accept a newly observed hash alone.
		yaml_hash="$$(/usr/bin/ucode -e '
			import { readfile } from "fs";
			import { sha256 } from "digest";
			let y = readfile(ARGV[0], 65537);
			if (!y || match(y, /[\t\r]/) || length(y) > 65536 || substr(y, -1) != "\n" ||
				index(y, "\nschema_version: 35\n") < 0) exit(1);
			let lines = split(y, "\n"), i = 0;
			pop(lines);
			let extra = {
				"filtering.max_http_size": "256MB", "filtering.rewrites": "[]",
				"tls.certificate_path": "\"\"", "tls.private_key_path": "\"\"", "tls.server_name": "\"\""
			};
			// The migrator sorts mapping keys. Keep scalar bytes and list order,
			// including the fields of each canonical user/filter record.
			function block(indent, path) {
				if (length(indent) > 16) exit(1);
				let map = {}, list = [], seen = {};
				while (i < length(lines) && index(lines[i], indent) == 0) {
					let line = lines[i++], item = substr(line, length(indent));
					if (index(item, "- ") == 0) {
						if (length(map)) exit(1);
						if (match(item, /^- [a-z0-9_]+: /)) {
							if (!match(path, /^(users|filters|whitelist_filters)\.$$/)) exit(1);
							lines[--i] = indent + "  " + substr(item, 2);
							push(list, indent + "- " + substr(block(indent + "  ", path), length(indent) + 2));
						} else {
							if (!match(item, /^- [^ |>&*!#].*$$/)) exit(1);
							push(list, line + "\n");
						}
						continue;
					}
					let m = match(item, /^([a-z0-9_]+):( (.*))?$$/);
					if (!m || length(list) || exists(seen, m[1])) exit(1);
					seen[m[1]] = true;
					let key = path + m[1];
					if (exists(extra, key) && m[3] == extra[key]) {
						delete extra[key];
						continue;
					}
					if (m[2] && match(m[3], /^[|>&*!#]/)) exit(1);
					map[m[1]] = line + "\n" + (m[2] ? "" : block(indent + "  ", key + "."));
				}
				if (length(list)) return join("", list);
				if (!length(map)) exit(1);
				let out = "";
				for (let k in sort(keys(map))) out += map[k];
				return out;
			}
			let original = block("", "");
			if (i != length(lines) || length(extra)) exit(1);
			print(sha256(original));
		' "$$snapshot")" || exit 1
	fi
	if [ "$${1:-}" = previous-protection ]; then
		# A protection toggle is persisted by the core itself. Reconstruct
		# only the opposite canonical value. Every other byte, including
		# whitespace, must still match the trusted startup fingerprint.
		yaml_hash="$$(/usr/bin/ucode -e '
			import { readfile } from "fs";
			import { sha256 } from "digest";
			let yaml = readfile(ARGV[0], 524289);
			if (!yaml || length(yaml) > 524288) exit(1);
			// Keep byte offsets instead of allocating a string per YAML line.
			// Only the canonical key in one top-level filtering section counts.
			let header = "\nfiltering:", key = "\n  protection_enabled:";
			let h = index(yaml, header);
			if (substr(yaml, 0, 10) == "filtering:") {
				if (h >= 0) exit(1);
				h = 10;
			} else {
				if (h < 0 || h != rindex(yaml, header)) exit(1);
				h += length(header);
			}
			if (substr(yaml, h, 1) != "\n") exit(1);
			let block = substr(yaml, h);
			let next = match(block, /\n[^ \t\n]/);
			if (next) block = substr(block, 0, index(block, next[0]) + 1);
			let pos = index(block, key);
			if (pos < 0 || pos != rindex(block, key)) exit(1);
			block = null;
			pos += h + length(key);
			let value = substr(yaml, pos, 7), old, width;
			if (value == " false\n" || value == " false") {
				old = "true"; width = 5;
			} else if (substr(value, 0, 6) == " true\n" || value == " true") {
				old = "false"; width = 4;
			} else exit(1);
			pos++;
			print(sha256(substr(yaml, 0, pos) + old + substr(yaml, pos + width)));
		' "$$snapshot")" || exit 1
	fi
	# Only the official section affects the core. DNS mode and the RAM timer
	# belong to the coordinator; all other official options remain significant.
	official="$$(uci -q show "$${OFFICIAL_CONFIG}.$${OFFICIAL_SECTION}")" || exit 1
	if [ "$${1:-}" = previous-worker ]; then
		# Only APK may have replaced this byte-identical service script.
		# The binary, YAML, TLS and actual data directories must still match.
		package="$$(LC_ALL=C ls -lni "$$CORE_BINARY")" || exit 1
		package="$$package
$$2"
	else
		package="$$(core_package_fingerprint)" || exit 1
	fi
	memory_backing_identity "$$work_dir" || exit 1
	work_identity="$${MEMORY_IDENTITY_DEVICE}:$${MEMORY_IDENTITY_INODE}"
	if [ -e "$${work_dir}/data" ] || [ -L "$${work_dir}/data" ]; then
		memory_backing_identity "$${work_dir}/data" || exit 1
		data_identity="$${MEMORY_IDENTITY_DEVICE}:$${MEMORY_IDENTITY_INODE}"
	fi
	# The persistent data inode no longer changes when switching storage.
	# Include the actual writer directory in the fast-apply fingerprint.
	if [ "$${MEMORY_ACTIVE:-0}" = 1 ]; then
		memory_backing_identity "$$MEMORY_DATA_DIR" || exit 1
		data_identity="$$data_identity/ram:$$MEMORY_IDENTITY_DEVICE:$$MEMORY_IDENTITY_INODE"
	fi
	load_tls_access "$$snapshot" || exit 1
	if [ -n "$$TLS_CERT_REAL" ]; then
		certificate_hash="$$(tls_file_hash "$$TLS_CERT_REAL")" || exit 1
		key_hash="$$(tls_file_hash "$$TLS_KEY_REAL")" || exit 1
	fi
	digest="$$(sha256sum <<-EOF
	$$official
	$$package
	$$yaml_hash
	$$certificate_hash
	$$key_hash
	$$work_identity
	$$data_identity
	EOF
	)" || exit 1
	digest="$${digest%% *}"
	[ "$${#digest}" = 64 ] || exit 1
	case "$$digest" in *[!0-9a-f]*) exit 1 ;; esac
	printf '%s\n' "$$digest"
)

core_runtime_identity() {
	local pid QUERYLOG_PROCESS
	pid="$$(official_pid)" || return 1
	querylog_process_identity "$$pid" || return 1
	printf '%s\n' "$$QUERYLOG_PROCESS"
}

core_runtime_matches() {
	local record="$${NORMALIZER_RUNTIME_DIR}/applied-runtime" expected identity fingerprint _extra
	root_private_directory "$$NORMALIZER_RUNTIME_DIR" && root_private_file "$$record" 128 || return 1
	{ IFS= read -r expected && ! IFS= read -r -n 1 _extra; } <"$$record" || return 1
	identity="$$(core_runtime_identity)" && fingerprint="$$(core_runtime_fingerprint)" || return 1
	[ "$$expected" = "$$identity $$fingerprint" ] &&
		[ "$$(core_runtime_identity)" = "$$identity" ]
}

remember_core_runtime() {
	local expected="$$1" record="$${NORMALIZER_RUNTIME_DIR}/applied-runtime"
	local fingerprint identity temporary
	[ -n "$$expected" ] || return 1
	if [ ! -e "$$NORMALIZER_RUNTIME_DIR" ] && [ ! -L "$$NORMALIZER_RUNTIME_DIR" ]; then
		(umask 077; mkdir "$$NORMALIZER_RUNTIME_DIR") || return 1
	fi
	root_private_directory "$$NORMALIZER_RUNTIME_DIR" || return 1
	[ ! -e "$$record" ] && [ ! -L "$$record" ] || root_private_file "$$record" || return 1
	identity="$$(core_runtime_identity)" && fingerprint="$$(core_runtime_fingerprint)" || return 1
	# Share this post-readiness snapshot with the log binding, including
	# when canonicalization changed the startup bytes.
	READY_CORE_FINGERPRINT="$$fingerprint"
	# Only publish the startup inputs or the canonical YAML already validated by
	# the caller. A mismatch leaves the next Apply on the full lifecycle.
	if [ "$$fingerprint" != "$$expected" ]; then
		[ "$$(/bin/sh /usr/share/luci-app-adguardhome/core-manager.sh version)" = 1.0.3 ] &&
			{ [ "$$(core_runtime_fingerprint previous-tls)" = "$$expected" ] ||
			  [ "$$(core_runtime_fingerprint previous-migration)" = "$$expected" ]; } &&
			[ "$$(core_runtime_fingerprint)" = "$$fingerprint" ] || return 1
	fi
	[ "$$(core_runtime_identity)" = "$$identity" ] || return 1
	temporary="$$(mktemp "$${NORMALIZER_RUNTIME_DIR}/.applied-runtime.XXXXXX")" || return 1
	if ! printf '%s %s\n' "$$identity" "$$fingerprint" >"$$temporary" ||
	   ! chown 0:0 "$$temporary" || ! chmod 0600 "$$temporary" ||
	   ! mv -f "$$temporary" "$$record"; then
		rm -f "$$temporary"
		return 1
	fi
}

# Call after successful readiness/configuration checks. Recording is optional:
# a failure keeps the working core and makes the next Apply recheck it fully.
record_ready_core_runtime() {
	local READY_CORE_FINGERPRINT=""
	remember_core_runtime "$$1" ||
		log_error "Runtime baseline unavailable; the next settings Apply will recheck and restart the core"
	if [ -n "$${QUERYLOG_START_PATH:-}" ]; then
		querylog_bind_runtime "$$READY_CORE_FINGERPRINT" ||
			log_error "Query log directory was not verified at startup; automatic log cleanup suspended"
		QUERYLOG_START_PATH=""
	fi
	return 0
}
endef

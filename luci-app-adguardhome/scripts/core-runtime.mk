# Runtime identity used to reuse a core only while its startup inputs match.
define AdGuardHome/CoreRuntime
# The core replaces YAML by rename on first launch. Observe that file
# once, at the first verified listener, not at the end of the stability
# window when the operator may already have edited it.
startup_yaml_stamp() {
	# The listening writer may be the child of the registered ujail PID.
	local QUERYLOG_PROCESS QUERYLOG_PROCESS_STATE
	querylog_process_identity "$$STARTUP_SUPERVISOR" || return 1
	/usr/bin/ucode -e '
		import { lstat, open, stat } from "fs";
		import { sha256 } from "digest";
		let path = ARGV[0], a = lstat(path);
		if (a?.type != "file" || a.uid != int(ARGV[1]) || a.gid != int(ARGV[2]) ||
		    a.mode != 0o600 || a.nlink != 1 || a.size < 1 || a.size > int(ARGV[3])) exit(1);
		let f = open(path, "r");
		if (!f) exit(1);
		let b = stat("/proc/self/fd/" + f.fileno());
		let yaml = f.read(a.size + 1), c = lstat(path);
		for (let x in [b, c])
			if (x?.type != "file" || x.dev.major != a.dev.major || x.dev.minor != a.dev.minor ||
			    x.inode != a.inode || x.size != a.size ||
			    x.mode != a.mode || x.uid != a.uid || x.gid != a.gid || x.nlink != 1) exit(1);
		if (type(yaml) != "string" || length(yaml) != a.size) exit(1);
		print(a.inode, ":", sha256(yaml), ":", ARGV[4]);
	' "$$config_file" "$$ADGUARD_UID" "$$ADGUARD_GID" "$$MAX_YAML_SIZE" "$$QUERYLOG_PROCESS"
}

core_runtime_fingerprint() (
	local snapshot official package yaml_hash digest certificate_hash="" key_hash=""
	local work_identity data_identity=absent inode stamp original
	local TLS_PREFLIGHT_ONLY=1
	# ash unwinds function locals before EXIT traps; this subshell already
	# isolates the cleanup pathname from every caller.
	runtime_check_directory="$$(mktemp -d /tmp/AdGuardHome-runtime-check.XXXXXX)" || exit 1
	trap 'rm -rf "$$runtime_check_directory"' EXIT
	snapshot="$${runtime_check_directory}/AdGuardHome.yaml"
	snapshot_config_file "$$config_file" "$$snapshot" "" "" || exit 1
	yaml_hash="$$SNAPSHOT_CONFIG_HASH"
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
	package="$$(core_package_fingerprint)" || exit 1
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
	# Hash the same inputs for the current file and, only on an observed
	# startup rewrite, for the previous YAML. Never drop the other fields.
	set_runtime_digest() {
		digest="$$(sha256sum <<-EOF
		$$official
		$$package
		$$1
		$$certificate_hash
		$$key_hash
		$$work_identity
		$$data_identity
		EOF
		)" || exit 1
		digest="$${digest%% *}"
		[ "$${#digest}" = 64 ] || exit 1
		case "$$digest" in *[!0-9a-f]*) exit 1 ;; esac
	}
	set_runtime_digest "$$yaml_hash"
	case "$${1:-}" in
		startup)
			inode="$$(ls -id "$$config_file")" || exit 1
			read -r inode _ <<-EOF
			$$inode
			EOF
			case "$$inode" in ""|*[!0-9]*) exit 1 ;; esac
			printf '%s:%s:%s\n' "$$digest" "$$yaml_hash" "$$inode"
			;;
		ready)
			printf '%s' "$$digest"
			[ "$$digest" != "$${2%%:*}" ] || exit 0
			original="$${2#*:}"
			stamp="$${STARTUP_YAML_WATCH:-}"
			[ "$${stamp#*:}" = "$$yaml_hash:$$3" ] && [ "$${stamp%%:*}" != "$${original#*:}" ] &&
				[ "$$yaml_hash" != "$${original%%:*}" ] || exit 0
			set_runtime_digest "$${original%%:*}"
			printf ':%s' "$$digest"
			;;
		*) printf '%s\n' "$$digest" ;;
	esac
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
	identity="$$(core_runtime_identity)" || return 1
	case "$$expected" in
		*:*:*) fingerprint="$$(core_runtime_fingerprint ready "$$expected" "$$identity")" || return 1 ;;
		*) fingerprint="$$(core_runtime_fingerprint)" || return 1 ;;
	esac
	# Share this post-readiness snapshot with the log binding, including
	# when canonicalization changed the startup bytes.
	READY_CORE_FINGERPRINT="$${fingerprint%%:*}"
	# A second digest proves that only the first observed rename changed.
	[ "$${fingerprint#*:}" = "$${expected%%:*}" ] && [ "$$(core_runtime_identity)" = "$$identity" ] || return 1
	fingerprint="$$READY_CORE_FINGERPRINT"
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

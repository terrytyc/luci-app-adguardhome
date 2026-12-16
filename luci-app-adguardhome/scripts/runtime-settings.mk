# Shared settings loading for lifecycle repair and side-effect-free queries.
define AdGuardHome/RuntimeSettings
load_managed_sections() {
	# uci_load resets section/list state but may leave absent scalars
	# from a previous read in this shell. Never let those mask a deletion.
	unset CONFIG_luci_managed_dnsmasq_upstream \
		CONFIG_config_enabled CONFIG_config_work_dir CONFIG_config_config_file \
		CONFIG_config_verbose CONFIG_config_config CONFIG_config_workdir \
		CONFIG_luci_passwall_sync CONFIG_luci_redirect \
		CONFIG_luci_run_from_memory CONFIG_luci_memory_writeback_interval
	config_load "$$1" && validate_loaded_merged_sections
}

# Match get_bool with a false default, without forking a shell per option.
managed_enabled() {
	case "$$1" in 1|on|true|yes|enabled) return 0 ;; esac
	return 1
}

load_settings() {
	local configured_work_dir official_work official_config state_rc=0
	local MEMORY_STATE_CHECK="$${1:-full}"
	local read_only="$${2:-0}"
	local settings_package="$$PLUGIN_CONFIG"
	MONITOR_SETTINGS_READY=0
	if [ "$$read_only" = 1 ]; then
		uci_guard_config_file_valid "$${UCI_CONFIG_DIRECTORY}/$${OFFICIAL_CONFIG}" || return 1
		if [ "$${3:-}" = committed ]; then
			# Absolute UCI names omit CLI deltas. Only read the saved options
			# for an existing RAM generation. Never normalize or commit here.
			settings_package="$${UCI_CONFIG_DIRECTORY}/$${OFFICIAL_CONFIG}"
		else
			uci_guard_no_delta "$$OFFICIAL_CONFIG" || return $$?
		fi
	else
		ensure_managed_config_present || return $$?
	fi
	load_managed_sections "$$settings_package" || {
		log_error "Merged AdGuard Home UCI must contain exactly the named config and luci sections"
		return 1
	}
	service_enabled=0 verbose=0 memory_requested=0 passwall_sync=0
	managed_enabled "$${CONFIG_config_enabled-}" && service_enabled=1
	managed_enabled "$${CONFIG_config_verbose-}" && verbose=1
	managed_enabled "$${CONFIG_luci_run_from_memory-}" && memory_requested=1
	managed_enabled "$${CONFIG_luci_passwall_sync-1}" && passwall_sync=1
	config_get official_work "$$OFFICIAL_SECTION" work_dir ""
	configured_work_dir="$${official_work:-$$DEFAULT_WORK_DIR}"
	config_get redirect_mode "$$PLUGIN_SECTION" redirect "dnsmasq-upstream"
	config_get memory_writeback_interval "$$PLUGIN_SECTION" memory_writeback_interval \
		"$$MEMORY_WRITEBACK_DEFAULT_MINUTES"
	memory_writeback_interval="$$(normalize_memory_writeback_interval \
		"$$memory_writeback_interval")" || return 1
	# Keep work_dir and config_file in the same loaded settings snapshot.
	config_get official_config "$$OFFICIAL_SECTION" config_file ""
	previous_work_dir="$$official_work"
	# config_file is never an independent YAML selector.  Validate the
	# authoritative workdir first, then repair its derived field before any
	# normal runtime code can read a YAML pathname.
	validate_managed_work_dir_namespace "$$configured_work_dir" || return 1
	if [ "$$read_only" = 1 ]; then
		[ "$$official_config" = "$${configured_work_dir%/}/AdGuardHome.yaml" ] || return 1
	else
		normalize_managed_config_file "$$configured_work_dir" "$$official_config" || return 1
	fi
	# A preparation interrupted before the volatile state was published has no
	# authoritative data.  Remove only the validated plugin-owned /tmp tree and
	# rebuild it from persistent data on demand.
	[ "$$read_only" = 1 ] ||
		memory_discard_incomplete_runtime_locked "$$configured_work_dir" || return 1

	MEMORY_ACTIVE=0
	MEMORY_BACKING_WORK_DIR=""
	memory_state_load "$$MEMORY_STATE_CHECK" || state_rc=$$?
	case "$$state_rc" in
		0)
			;;
		1) ;;
		2)
			log_error "Unsafe or incomplete AdGuard Home memory namespace"
			return 1
			;;
		*) return 1 ;;
	esac

	persistent_work_dir="$${configured_work_dir%/}"
	persistent_config_file="$${persistent_work_dir}/AdGuardHome.yaml"
	work_dir="$$persistent_work_dir"
	config_file="$$persistent_config_file"
	if [ "$$state_rc" = 0 ]; then
		MEMORY_ACTIVE=1
		MEMORY_BACKING_WORK_DIR="$$MEMORY_STATE_PERSISTENT_WORK_DIR"
		previous_work_dir="$$MEMORY_BACKING_WORK_DIR"
		# A new authoritative workdir request is reconciled only after the current
		# generation has stopped and been written back.  Until then its YAML remains
		# the persistent file bound by the v5 state record, never the newly
		# requested directory and never a RAM copy.
		config_file="$${MEMORY_BACKING_WORK_DIR}/AdGuardHome.yaml"
		# State loading authenticated this generation; the paths above come from
		# one UCI snapshot. Active RAM still requires an explicit work_dir.
		[ -n "$$official_work" ] || return 1
	fi

	case "$$redirect_mode" in
		none|redirect|dnsmasq-upstream) ;;
		*)
			log_error "Invalid redirect mode '$${redirect_mode}', using none"
			redirect_mode="none"
			;;
	esac
	MONITOR_SETTINGS_READY=1
}

# Queries and readiness checks share the loader without repairing configuration
# or removing an interrupted RAM preparation. Mutating callers hold run_locked.
read_settings() {
	load_settings "$${1:-light}" 1
}
endef

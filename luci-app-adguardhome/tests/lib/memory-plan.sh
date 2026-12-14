# Source after loading the init functions. The host tests simulate mounts and
# the core launcher. Use the real planner whenever the SDK runtime is available.
memory_writeback_plan() {
	local result AGH_QUERYLOG_BINDING AGH_QUERYLOG_DATA="$1"
	if [ -n "${UCODE_LOADER:-}" ] && [ -n "${UCODE_LIBRARY_PATH:-}" ] && [ -n "${UCODE:-}" ]; then
		export AGH_QUERYLOG_DATA
		AGH_QUERYLOG_BINDING="$("$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
			-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" \
			"$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" \
			bind "$MEMORY_BACKING_WORK_DIR" </dev/null)" || AGH_QUERYLOG_BINDING=unverified
		export AGH_QUERYLOG_BINDING
		"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
			-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" \
			"$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" \
			plan "$MEMORY_BACKING_WORK_DIR" "$2" "$1" "$3"
		return $?
	fi
	# No SDK in --light. Emulate permissions and file/dir conflicts only.
	# shellcheck disable=SC2016
	result="$(memory_walk_data AGHDataPlan "$1" "$2" '
		source="$1" target="$2"; shift 2
		for path do
			dest="$target/${path#"$source"/}"
			[ ! -L "$path" ] && [ -r "$path" ] && [ -w "$path" ] || exit 1
			[ -f "$path" ] || { [ -d "$path" ] && [ -x "$path" ]; } || exit 1
			if [ -e "$dest" ] && { { [ -d "$path" ] && [ ! -d "$dest" ]; } ||
				{ [ -f "$path" ] && [ ! -f "$dest" ]; }; }; then echo conflict; fi
		done
	' -mindepth 1)" || return 1
	if [ -n "$result" ]; then echo conflict; else echo '0 .'; fi
}

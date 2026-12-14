# Source after loading the init functions. The host tests simulate mounts and
# the core launcher. Use the real planner whenever the SDK runtime is available.
memory_writeback_plan() {
	local relative result="0 ."
	if [ -n "${UCODE_LOADER:-}" ] && [ -n "${UCODE_LIBRARY_PATH:-}" ] && [ -n "${UCODE:-}" ]; then
		"$UCODE_LOADER" --library-path "$UCODE_LIBRARY_PATH" "$UCODE" \
			-L "$ADGUARDHOME_TEST_UCI_ROOT/usr/lib/ucode" \
			"$script_dir/../root/usr/share/luci-app-adguardhome/querylog.uc" \
			plan "$MEMORY_BACKING_WORK_DIR" "$2" "$1" "$3"
		return $?
	fi
	# No SDK in --light. Drain the stream and relay any type conflict.
	while IFS= read -r -d "" relative; do
		[ "$relative" != / ] || result=conflict
	done
	printf '%s\n' "$result"
}

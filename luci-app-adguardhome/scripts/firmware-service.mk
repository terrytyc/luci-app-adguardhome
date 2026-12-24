# default_postinst can start the separate firmware package regardless of
# its enabled flag. Keep its own data, program and UCI options intact.
define AdGuardHome/FirmwareService
disable_firmware_service() {
	local service=/etc/init.d/adguardhome owner changes
	[ -e "$$service" ] || [ -L "$$service" ] || return 0
	owner="$$(apk info --who-owns --quiet "$$service" 2>/dev/null)" || owner=""
	# Never interfere with a different package that happens to use this
	# name. On manager installation the conflict requires manual repair.
	if [ "$$owner" != adguardhome ]; then [ "$${1:-}" = changed ]; return; fi
	[ -f "$$service" ] &&
		[ ! -L "$$service" ] && [ -x "$$service" ] || return 1
	[ -f /etc/config/adguardhome ] && [ ! -L /etc/config/adguardhome ] &&
		[ "$$(uci -q get adguardhome.config)" = adguardhome ] || return 1
	changes="$$(uci -q changes adguardhome)" && [ -z "$$changes" ] || return 1
	run_bounded 30 2 "$$service" stop >/dev/null 2>&1 &&
		run_bounded 5 1 "$$service" disable >/dev/null 2>&1 || return 1
	[ "$$(uci -q get adguardhome.config.enabled)" = 0 ] || {
		uci -q set adguardhome.config.enabled=0 && uci -q commit adguardhome &&
			[ "$$(uci -q get adguardhome.config.enabled)" = 0 ]
	}
}
endef

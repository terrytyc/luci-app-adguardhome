# Expand shared Makefile helpers into self-contained installed scripts.
function read_helper(path, name, line, copying, complete, body) {
	while ((getline line < path) > 0) {
		if (line == "define AdGuardHome/" name) { copying = 1; continue }
		if (copying && line == "endef") { complete = 1; break }
		if (copying) {
			gsub(/\$\$/, "$", line)
			body = body line "\n"
		}
	}
	close(path)
	if (!complete || body == "") { failed = 1; exit 1 }
	return body
}
/^# @include / {
	name = $3
	if (++markers[name] != 1) { failed = 1; exit 1 }
	if (name == "run-bounded")
		printf "%s", read_helper(helper_dir "/run-bounded.mk", "RunBounded")
	else if (name == "private-files")
		printf "%s", read_helper(helper_dir "/private-files.mk", "PrivateFiles")
	else if (name == "keep-active-config")
		printf "%s", read_helper(helper_dir "/keep-active-config.mk", "KeepActiveConfig")
	else if (name == "firmware-service")
		printf "%s", read_helper(helper_dir "/firmware-service.mk", "FirmwareService")
	else if (name == "runtime-settings")
		printf "%s", read_helper(helper_dir "/runtime-settings.mk", "RuntimeSettings")
	else if (name == "ram-paths")
		printf "%s", read_helper(helper_dir "/ram-paths.mk", "RamPaths")
	else if (name == "core-runtime")
		printf "%s", read_helper(helper_dir "/core-runtime.mk", "CoreRuntime")
	else { failed = 1; exit 1 }
	next
}
{ print }
END { if (failed || markers["run-bounded"] != 1) exit 1 }

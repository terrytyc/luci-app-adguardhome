# Shared source for the self-contained package hooks and initialization script.
define AdGuardHome/PrivateFiles
entry_metadata() {
	# Only used in command substitutions. Do not fork a second process.
	LC_ALL=C exec ls -ldn "$$1" 2>/dev/null
}

root_private_directory() {
	local metadata mode owner group
	[ -d "$$1" ] && [ ! -L "$$1" ] || return 1
	metadata="$$(entry_metadata "$$1")" || return 1
	read -r mode _links owner group _rest <<-EOF
	$$metadata
	EOF
	[ "$$mode" = drwx------ ] && [ "$$owner" = 0 ] && [ "$$group" = 0 ]
}

root_private_file() {
	local metadata mode links owner group size
	[ -f "$$1" ] && [ ! -L "$$1" ] || return 1
	metadata="$$(entry_metadata "$$1")" || return 1
	read -r mode links owner group size _rest <<-EOF
	$$metadata
	EOF
	[ "$$mode" = -rw------- ] && [ "$$links" = 1 ] &&
		[ "$$owner" = 0 ] && [ "$$group" = 0 ] || return 1
	[ "$$#" -gt 1 ] || return 0
	case "$$size" in ""|*[!0-9]*) return 1 ;; esac
	[ "$$size" -le "$$2" ] && { [ "$$2" = 0 ] || [ "$$size" -gt 0 ]; }
}

bounded_private_file() {
	root_private_file "$$1" 524288
}
endef

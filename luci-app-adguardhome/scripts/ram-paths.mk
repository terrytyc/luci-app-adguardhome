# Check the path-bearing subset of AdGuard Home YAML. Never rewrite a user's
# absolute path to point at temporary storage. An unrecognised file location
# keeps a cold start in local mode. No YAML values are sent to the log.
define AdGuardHome/RamPaths
ram_paths_compatible() {
	local file="$$1" work="$${2%/}"
	[ -f "$$file" ] && [ ! -L "$$file" ] && [ -n "$$work" ] || return 1
	LC_ALL=C awk -v disk="$$work/data" -v ram=/tmp/luci-app-adguardhome-memory '
		function below(p,base) { return p == base || index(p,base "/") == 1 }
		{
			bytes += length($$0) + 1
			if (bytes > 524289) exit 1
			sub(/\r$$/, "")
			# The core also accepts UTF-16 and YAML line breaks that awk
			# cannot split. Even a comment may hide the next mapping.
			if ($$0 ~ /^(\357\273\277|\377\376|\376\377)|\r|\302\205|\342\200[\250\251]/ ||
			    $$0 ~ /^---[ \t]+[^ \t#]/) exit 1
			if ($$0 ~ /^[ \t]*(#|$$)/) next
			# Only ordinary block mappings are understood here. A merged
			# or escaped key can otherwise hide a disk writer until the
			# core expands it, leaving the RAM copy stale at shutdown.
			if ($$0 ~ /^[ \t]*(-[ \t]+)?(<<[ \t]*:|[?!*&{]|"[^"]*\\[^"]*"[ \t]*:)/ ||
			    $$0 ~ /^[ \t]*["\047]?(querylog|statistics|log|dns|tls)["\047]?[ \t]*:[ \t]*[^ \t#]/ ||
			    $$0 ~ /^[ \t]*["\047]?(filters|whitelist_filters)["\047]?[ \t]*:[ \t]*[^ \t#]/ &&
			    $$0 !~ /:[ \t]*\[[ \t]*\][ \t]*(#.*)?$$/) exit 1
			# An empty unquoted key may continue on a deeper line.
			if (pending && match($$0, /[^ \t]/) > pending) exit 1
			pending = 0
			if ($$0 !~ /^[ \t]*(-[ \t]+)?["\047]?(dir_path|upstream_dns_file|ipset_file|dnscrypt_config_file|certificate_path|private_key_path|file|url)["\047]?[ \t]*:/) next
			column = match($$0, /[^ \t]/)
			key=$$0
			sub(/:.*/, "", key)
			gsub(/[- \t"\047]/, "", key)
			sub(/^[^:]+:[ \t]*/, "")
			sub(/[ \t]+#.*/, "")
			sub(/[ \t]+$$/, "")
			if (!length($$0) || substr($$0,1,1)=="#") {
				pending = column
				next
			}
			q=substr($$0,1,1)
			if (q=="\"" || q=="\047") {
				if (length($$0)<2 || substr($$0,length($$0))!=q) exit 1
				$$0=substr($$0,2,length($$0)-2)
			}
			if (!length($$0)) next
			if (key=="url" && $$0 ~ /^https?:\/\//) next
			if (key=="file" && ($$0=="syslog" || $$0=="stdout")) next
			if ($$0 !~ /^\// || index($$0,"\\") || index($$0,"//") ||
			    $$0 ~ /\/\.\.?($$|\/)/ || below($$0,disk) || below($$0,ram) ||
			    below($$0,"/var/luci-app-adguardhome-memory")) exit 1
		}
		END { if (!NR) exit 1 }
	' "$$file"
}

# Shared with the APK adapter that sources the previous coordinator.
# A registry failure cannot authorize a copy, rename or removal.
official_stopped() {
	official_running && return 1
	[ "$$?" = 1 ]
}
endef

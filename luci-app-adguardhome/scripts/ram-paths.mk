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
			sub(/\r$$/, "")
			if ($$0 ~ /^[ \t]*(#|$$)/) next
			# Only scalar, block-form locations are unambiguous here.
			if ($$0 ~ /^[ \t]*["\047]?(querylog|statistics|log)["\047]?[ \t]*:[ \t]*[^ \t#]/) exit 1
			if ($$0 !~ /^[ \t]*(-[ \t]+)?["\047]?(dir_path|upstream_dns_file|certificate_path|private_key_path|file|url)["\047]?[ \t]*:/) next
			key=$$0
			sub(/:.*/, "", key)
			gsub(/[- \t"\047]/, "", key)
			sub(/^[^:]+:[ \t]*/, "")
			sub(/[ \t]+#.*/, "")
			sub(/[ \t]+$$/, "")
			q=substr($$0,1,1)
			if (q=="\"" || q=="\047") {
				if (length($$0)<2 || substr($$0,length($$0))!=q) exit 1
				$$0=substr($$0,2,length($$0)-2)
			}
			if (!length($$0)) next
			if (key=="url" && $$0 ~ /^https?:\/\//) next
			if (key=="file" && ($$0=="syslog" || $$0=="stdout")) next
			if ($$0 !~ /^\// || index($$0,"\\") || index($$0,"//") ||
			    $$0 ~ /\/\.\.?($$|\/)/ || below($$0,disk) || below($$0,ram)) exit 1
		}
		END { if (!NR) exit 1 }
	' "$$file"
}
endef

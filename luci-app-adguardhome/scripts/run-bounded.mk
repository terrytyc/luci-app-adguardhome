define AdGuardHome/RunBounded
run_bounded() (
	local limit="$$1" grace="$$2" marker="" child="" watchdog="" rc=0 expired=0 stdin_fd=187
	shift 2
	case "$$limit" in ""|*[!0-9]*) exit 125 ;; esac
	case "$$grace" in ""|*[!0-9]*) exit 125 ;; esac
	[ "$$#" -gt 0 ] || exit 125
	[ -x /usr/bin/setsid ] || exit 125
	marker="$$(mktemp /tmp/luci-app-adguardhome-bounded.XXXXXX)" || exit 125
	chmod 0600 "$$marker" || {
		rm -f "$$marker"
		exit 125
	}
	printf '0\n' >"$$marker" || {
		rm -f "$$marker"
		exit 125
	}
	bounded_signal_session() {
		kill "-$$1" "-$$child" 2>/dev/null ||
			/bin/kill "-$$1" "$$child" 2>/dev/null || true
	}
	bounded_cancel_timer() {
		[ -n "$$watchdog" ] || return 0
		# No hand-off of a sleep PID. Cancellation can race setsid itself,
		# so also cover a group created just before the leader was stopped.
		kill -KILL "-$$watchdog" 2>/dev/null || {
			kill -KILL "$$watchdog" 2>/dev/null || true
			kill -KILL "-$$watchdog" 2>/dev/null || true
		}
		wait "$$watchdog" 2>/dev/null || true
		watchdog=""
	}
	bounded_abort() {
		trap - HUP INT QUIT TERM
		bounded_cancel_timer
		if [ -n "$$child" ]; then
			bounded_signal_session TERM
			sleep "$$grace" 2>/dev/null || true
			bounded_signal_session KILL
			wait "$$child" 2>/dev/null || true
		fi
		rm -f "$$marker"
		exit 125
	}
	trap bounded_abort HUP INT QUIT TERM
	while [ -L "/proc/self/fd/$$stdin_fd" ]; do stdin_fd=$$((stdin_fd + 1)); done
	eval "exec $${stdin_fd}<&0" || bounded_abort
	(
		eval "exec 0<&$${stdin_fd} $${stdin_fd}<&-" || exit 125
		exec /usr/bin/setsid "$$@"
	) &
	child=$$!
	eval "exec $${stdin_fd}<&-"
	# Only the command needs the inherited descriptors. In a fresh shell
	# we can close even high fds without disturbing ash redirection state.
	# shellcheck disable=SC2016
	/usr/bin/setsid /bin/sh -c '
		child="$$1" marker="$$2" limit="$$3" grace="$$4"
		# The monitor is waiting for this command. Its idle timer FIFO
		# lets ash enforce the deadline without a second sleep process.
		if [ "$$5" = 1 ] && [ -p /proc/self/fd/185 ]; then exec 0<&185; fi
		for path in /proc/self/fd/[0-9]*; do
			fd="$${path##*/}"
			case "$$fd" in 0|1|2|*[!0-9]*) continue ;; esac
			eval "exec $${fd}>&-"
		done
		if [ -p /proc/self/fd/0 ] && [ "$$limit" -gt 0 ]; then
			IFS= read -r -t "$$limit" ignored || :
		else
			sleep "$$limit" || :
		fi
		kill -0 "-$$child" || kill -0 "$$child" || exit 1
		# Even an ENOSPC after truncation must not cancel escalation.
		printf "1\n" >"$$marker" 2>/dev/null || {
			kill -KILL "-$$child" || kill -KILL "$$child"
			exit 1
		}
		kill -TERM "-$$child" || kill -TERM "$$child" || exit 0
		sleep "$$grace"
		kill -KILL "-$$child" || :
	' AGHDeadline "$$child" "$$marker" "$$limit" "$$grace" "$${MONITOR_TIMER_READY:-0}" </dev/null >/dev/null 2>&1 &
	watchdog=$$!
	wait "$$child" 2>/dev/null || rc=$$?
	read -r expired <"$$marker" 2>/dev/null || expired=1
	if [ "$$expired" = 1 ]; then
		wait "$$watchdog" 2>/dev/null || true
	else
		bounded_cancel_timer
	fi
	trap - HUP INT QUIT TERM
	rm -f "$$marker"
	[ "$$expired" = 1 ] && exit 124
	exit "$$rc"
)
endef

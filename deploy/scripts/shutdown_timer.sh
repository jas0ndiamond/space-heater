#!/bin/bash
# Controlled shutdown after a time window. Must run as root.
#
# Usage: shutdown_timer.sh [--check] [SECONDS]
#   --check    verify dependencies and configuration only.
#   SECONDS    overrides RUN_SECONDS from space-heater.conf.
#
# Sequence: (SEND_FINISH_AT=start) tell FAH to finish -> sleep -> (SEND_FINISH_AT=end)
# tell FAH to finish -> wait up to FINISH_GRACE for the folding core to exit ->
# check holds -> (PAUSE_GRACE>0) pause FAH and wait up to PAUSE_GRACE for the core
# to exit -> run POWEROFF_CMD (default `systemctl poweroff`). SIGTERM/SIGINT (e.g. `systemctl stop`) cancels the
# pending shutdown and exits 0.
#
# Holds (any one cancels the shutdown, exit 0): the hold file, a non-root SSH
# session, a screen/tmux server.
#
# Early end: SIGUSR1 (sent by shutdown_now.sh) ends the RUN_SECONDS sleep and nothing
# else: the sequence above then runs unchanged, holds included. It is ignored once the
# sleep is over. The PID is recorded in TIMER_PID_FILE (lib.sh) while the timer runs.

# shellcheck disable=SC2153  # CONF_FILE is set by load_conf in lib.sh
set -uo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

check_only=0
wait_time=""
for arg in "$@"; do
	case "$arg" in
		--check) check_only=1 ;;
		*[!0-9]* | "") die "unknown argument: $arg (usage: shutdown_timer.sh [--check] [SECONDS])" 2 ;;
		*) wait_time="$arg" ;;
	esac
done

load_conf
require_cmds runuser:util-linux pgrep:procps ps:procps awk:mawk \
	"FAHClient:Folding@home .deb from foldingathome.org; not in Debian repos" \
	"${POWEROFF_ARGV[0]}:POWEROFF_CMD in space-heater.conf"
wait_time="${wait_time:-$RUN_SECONDS}"
((wait_time >= 1)) || die "SECONDS must be >= 1 (got '$wait_time')" 2

if ((check_only)); then
	log "shutdown_timer.sh: dependencies and configuration OK ($CONF_FILE)"
	exit 0
fi

((EUID == 0)) || die "shutdown_timer.sh must be run as root" 1

sleep_pid=""
waiting=0 # 1 only while sleeping out RUN_SECONDS, the one time SIGUSR1 means anything
early=0   # SIGUSR1 arrived during that sleep
on_signal() {
	[[ -n $sleep_pid ]] && kill "$sleep_pid" 2>/dev/null
	log "Signal received; pending shutdown cancelled"
	exit 0
}
on_early_end() {
	if ((waiting)); then
		early=1
		[[ -n $sleep_pid ]] && kill "$sleep_pid" 2>/dev/null
		log "Early end requested: skipping the rest of the wait; the normal shutdown sequence follows"
	else
		log "Early end requested after the wait was over; ignored"
	fi
}
trap on_signal TERM INT
trap on_early_end USR1

# Record our PID for shutdown_now.sh (after the traps exist: SIGUSR1 would otherwise
# kill us) and remove it on the way out, but only if it is still ours.
if printf '%s\n' "$$" >"$TIMER_PID_FILE" 2>/dev/null; then
	trap '[[ $(cat "$TIMER_PID_FILE" 2>/dev/null) == "$$" ]] && rm -f "$TIMER_PID_FILE"' EXIT
else
	warn "cannot write $TIMER_PID_FILE; shutdown_now.sh will not be able to find this timer"
fi

# Interruptible sleep: bash defers traps until a foreground sleep returns.
# With "main" as the second argument, an early end already requested returns at once.
wait_for() {
	sleep "$1" &
	sleep_pid=$!
	[[ ${2:-} == main ]] && ((early)) && kill "$sleep_pid" 2>/dev/null
	wait "$sleep_pid"
	sleep_pid=""
}

# send_fah_cmd FLAG LABEL: send a FAHClient --send-* command to the running client.
# The client may not be listening yet right after boot, so retry briefly.
send_fah_cmd() {
	local flag="$1" label="$2"
	if ! pgrep -x FAHClient >/dev/null; then
		warn "FAHClient is not running; nothing to tell to $label"
		return 1
	fi
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		if runuser -u "$FAH_USER" -- FAHClient "$flag"; then
			log "Signalled FAH to $label"
			return 0
		fi
		wait_for 3
	done
	warn "could not signal FAH to $label after 10 attempts"
	return 1
}
# Ask FAH to finish current work units and then pause.
send_finish() { send_fah_cmd --send-finish finish; }

if [[ $SEND_FINISH_AT == start ]]; then
	# Original behavior: a missing client at startup is an error.
	send_finish || die "FAH was not told to finish; refusing to start the timer" 1
fi

log "Will execute controlled shutdown in $wait_time seconds"
waiting=1
wait_for "$wait_time" main
waiting=0

if [[ $SEND_FINISH_AT == end ]]; then
	send_finish || true
fi

if ((FINISH_GRACE > 0)); then
	log "Waiting up to ${FINISH_GRACE}s for the folding core to exit"
	deadline=$((SECONDS + FINISH_GRACE))
	while pgrep -x FAHCoreWrapper >/dev/null && ((SECONDS < deadline)); do
		wait_for 10
	done
	pgrep -x FAHCoreWrapper >/dev/null && warn "folding core still running after grace period; shutting down anyway"
fi

if reason="$(hold_reason)"; then
	log "Shutdown cancelled: $reason"
	exit 0
fi

# Pause so the core can stop on its own terms (a CPU core may write a checkpoint;
# a GPU core resumes from its last one) rather than being killed by the power-off.
# Bounded: after PAUSE_GRACE seconds we power off regardless. Holds were checked
# above, so a held host is not paused, and again after the wait.
if ((PAUSE_GRACE > 0)); then
	if pgrep -x FAHCoreWrapper >/dev/null; then
		send_fah_cmd --send-pause pause || true
		log "Waiting up to ${PAUSE_GRACE}s for the folding core to exit"
		deadline=$((SECONDS + PAUSE_GRACE))
		while pgrep -x FAHCoreWrapper >/dev/null && ((SECONDS < deadline)); do
			wait_for 2
		done
		pgrep -x FAHCoreWrapper >/dev/null && warn "folding core still running after ${PAUSE_GRACE}s; shutting down anyway"
		# A hold may have appeared during the wait (SSH login, hold file).
		if reason="$(hold_reason)"; then
			log "Shutdown cancelled: $reason (appeared while waiting for the core to pause)"
			exit 0
		fi
	else
		log "No folding core running; nothing to pause"
	fi
fi

log "Executing shutdown: ${POWEROFF_ARGV[*]}"
"${POWEROFF_ARGV[@]}" || die "power-off command failed: ${POWEROFF_ARGV[*]}" 1

#!/bin/bash
# End the run early: skip the rest of the shutdown timer's sleep so the normal shutdown
# sequence starts now. Must run as root (use sudo).
#
# Usage: exec sudo scripts/shutdown_now.sh [-y] [--wait SECONDS]   (from the install directory)
#   -y, --yes        do not ask for confirmation.
#   --wait SECONDS   how long to wait for non-root SSH sessions to end before giving up
#                    (default 120, 0..3600).
#
# It warns that SSH sessions must end and asks y/N first (the answer is read from stdin,
# so `echo y | ...` works; no answer, as with stdin closed, counts as no and nothing
# is done).
#
# This script does not power anything off. It only ends the timer's sleep (SIGUSR1);
# shutdown_timer.sh then runs its usual sequence: finish (SEND_FINISH_AT=end),
# FINISH_GRACE, the hold checks, PAUSE_GRACE, POWEROFF_CMD.
#
# The hold checks include "a non-root SSH session exists", which would cancel the
# shutdown if it were still true when the sleep ends (and FAH would stop with the
# service). So the signal is sent by a detached watcher, only once no such session is
# left, and this script returns at once, leaving your session free to close. Run it as
# `exec sudo ...` and the command's end is the end of your SSH session; otherwise type
# `exit` yourself right after it returns. The watcher gives up after --wait seconds
# (logged to the journal as "space-heater") and the timer carries on as if nothing
# happened.
#
# Refused (exit 1) if the shutdown would be cancelled anyway by a hold this script
# cannot clear: the hold file, or a screen/tmux server (remember: a tmux session you
# are working in over SSH counts). Also exit 1 if there is no running timer (the host is
# held, startup failed, or power-off is already under way: use `systemctl poweroff`);
# 2 for bad arguments.

set -uo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

self="$(readlink -f "${BASH_SOURCE[0]}")"
USAGE="usage: shutdown_now.sh [-y] [--wait SECONDS]"
assume_yes=0
wait_max=120
watch=""
ssh_flag=1
while (($#)); do
	case "$1" in
		-h | --help) echo "$USAGE"; exit 0 ;;
		--wait)
			(($# >= 2)) || die "--wait needs a number of seconds. $USAGE" 2
			wait_max="$2"
			shift
			;;
		-y | --yes) assume_yes=1 ;;
		--watch) watch=1 ;; # internal: the detached half
		--ssh) ssh_flag="${2:-}"; shift ;; # internal: CHECK_SSH_HOLD as the parent saw it
		*) die "unknown argument: $1. $USAGE" 2 ;;
	esac
	shift
done
[[ $wait_max =~ ^[0-9]+$ ]] && ((wait_max <= 3600)) || die "--wait must be an integer in 0..3600 (got '$wait_max')" 2

# note TEXT: the detached half has no terminal; leave a trace in the journal.
note() { logger -t space-heater -- "$*" 2>/dev/null || true; }

# The detached half: the parent below already checked for root and loaded the config.
if [[ -n $watch ]]; then
	CHECK_SSH_HOLD="$ssh_flag"
	deadline=$((SECONDS + wait_max))
	while ssh_session_active; do
		if ((SECONDS >= deadline)); then
			note "shutdown_now: a non-root SSH session was still open after ${wait_max}s; not ending the run early"
			exit 1
		fi
		sleep 1
	done
	if pid="$(timer_pid)" && kill -USR1 "$pid" 2>/dev/null; then
		note "shutdown_now: SSH sessions are gone; ended the shutdown timer's sleep (pid $pid)"
		exit 0
	fi
	note "shutdown_now: the shutdown timer is no longer running; nothing to end"
	exit 1
fi

((EUID == 0)) || die "shutdown_now.sh must be run as root (try: sudo $self)" 1
load_conf

pid="$(timer_pid)" || die "no running shutdown timer found ($TIMER_PID_FILE). If the host is held (hold file, or startup failed) or already powering off, use your POWEROFF_CMD ($POWEROFF_CMD) directly" 1
if reason="$(hold_reason nossh)"; then
	die "the shutdown would be cancelled by a hold this script cannot clear: $reason. Remove it, then run this again" 1
fi
require_cmds setsid:util-linux

if ((!assume_yes)); then
	{
		echo "WARNING: this ends the run early. The shutdown sequence starts as soon as every non-root SSH"
		echo "session has closed, and then the host powers off ($POWEROFF_CMD) unless a hold cancels it."
		if ssh_session_active; then
			echo "A non-root SSH session is open, probably yours: it MUST end for this to proceed. Run this as"
			echo "'exec sudo ...' and it closes when this command returns; otherwise type 'exit' right after."
		fi
		printf 'Continue? [y/N] '
	} >&2
	answer=""
	read -r answer || true
	echo >&2
	case "$answer" in
		y | Y | yes | YES | Yes) ;;
		*) die "cancelled; nothing was done (use -y to skip this question)" 1 ;;
	esac
fi

setsid -f "$self" --watch --wait "$wait_max" --ssh "$CHECK_SSH_HOLD" >/dev/null 2>&1 </dev/null ||
	die "could not start the background watcher" 1

if ssh_session_active; then
	log "The shutdown timer (pid $pid) will be ended as soon as no non-root SSH session is left (waiting up to ${wait_max}s). Log out now."
else
	log "No non-root SSH session is open: the shutdown timer (pid $pid) is being ended now."
fi
log "The normal shutdown sequence follows (holds are still checked); progress: journalctl -u space-heater"

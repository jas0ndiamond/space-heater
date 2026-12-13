#!/bin/bash
# Wake the FAH workstation via Wake-on-LAN and verify it comes up.
#
# Usage: wake.sh [--check] [CONFIG_FILE]
#   --check       verify dependencies and configuration only; send nothing.
#   CONFIG_FILE   JSON config (relative to the cwd). Default: $SPACE_HEATER_CONFIG,
#                 else conf/config.json in the project directory.
#
# Exit codes: 0 host up and SSH reachable; 1 hold file present or host did not
# come up; 2 bad configuration; 3 missing dependency.

set -uo pipefail
# shellcheck source=../lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/common.sh"

usage() { echo "usage: wake.sh [--check] [CONFIG_FILE]"; }

check_only=0
config_arg=""
for arg in "$@"; do
	case "$arg" in
		--check) check_only=1 ;;
		-h | --help) usage; exit 0 ;;
		-?*) usage >&2; die "unknown option: $arg" 2 ;;
		*)
			[[ -z $config_arg ]] || { usage >&2; die "more than one config file given: '$config_arg' and '$arg'" 2; }
			config_arg="$arg"
			;;
	esac
done

require_cmds jq:jq wakeonlan:wakeonlan ping:iputils-ping nc:netcat-openbsd
load_config ${config_arg:+"$config_arg"}

if ((check_only)); then
	log "wake.sh: dependencies and configuration OK ($CONFIG_FILE)"
	exit 0
fi

if [[ -e $CFG_HOLD_FILE ]]; then
	log "Found hold file $CFG_HOLD_FILE. Cancelling wake."
	exit 1
fi

log "Sending Wake-on-LAN to $CFG_HOST_MAC ($CFG_HOSTNAME)"
wakeonlan "$CFG_HOST_MAC" || die "wakeonlan failed" 1

log "Waiting ${CFG_WAKE_DELAY}s for startup..."
sleep "$CFG_WAKE_DELAY"

log "Pinging $CFG_HOSTNAME (up to ${CFG_STARTUP_TIMEOUT}s)..."
deadline=$((SECONDS + CFG_STARTUP_TIMEOUT))
up=0
while :; do
	if ping -c 1 -W "$CFG_PING_TIMEOUT" "$CFG_HOSTNAME"; then
		up=1
		break
	fi
	((SECONDS + CFG_PING_INTERVAL > deadline)) && break
	sleep "$CFG_PING_INTERVAL"
done
((up)) || die "$CFG_HOSTNAME did not answer ping within ${CFG_STARTUP_TIMEOUT}s" 1

log "Checking SSH port $CFG_SSH_PORT..."
nc -zv -w "$CFG_PING_TIMEOUT" "$CFG_HOSTNAME" "$CFG_SSH_PORT" ||
	die "$CFG_HOSTNAME is up but SSH port $CFG_SSH_PORT is not reachable" 1

log "$CFG_HOSTNAME is up. Shutdown is handled on the remote host."

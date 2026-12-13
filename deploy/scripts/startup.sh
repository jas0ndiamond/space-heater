#!/bin/bash
# Prepare the host and start the Folding@home client. Must run as root.
#
# Usage: startup.sh [--check]
#   --check   verify dependencies and configuration only; change nothing.
#
# Normally invoked by run.sh (systemd). FAHClient is left running in the
# background; run.sh then starts the shutdown timer.

# shellcheck disable=SC2153  # CONF_FILE is set by load_conf in lib.sh
set -uo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib.sh"

check_only=0
case "${1:-}" in
	--check) check_only=1 ;;
	"") ;;
	*) die "unknown argument: $1 (usage: startup.sh [--check])" 2 ;;
esac

load_conf
require_cmds runuser:util-linux id:coreutils \
	"FAHClient:Folding@home .deb from foldingathome.org; not in Debian repos"

if ((check_only)); then
	log "startup.sh: dependencies and configuration OK ($CONF_FILE)"
	exit 0
fi

((EUID == 0)) || die "startup.sh must be run as root" 1

if [[ -e $HOLD_FILE ]]; then
	log "Found hold file $HOLD_FILE. Not starting FAH."
	exit 1
fi

# nvidia-settings has been seen to hang if invoked too early after boot.
if ((STARTUP_DELAY > 0)); then
	log "Waiting ${STARTUP_DELAY}s before hardware setup..."
	sleep "$STARTUP_DELAY"
fi

# run_hook LABEL VARNAME: run the user-supplied hook named by $VARNAME (root, no
# arguments). A failing hook aborts startup rather than folding half-configured.
run_hook() {
	local label="$1" var="$2" path="${!2}"
	if [[ -n $path ]]; then
		log "Running $label setup hook: $path"
		"$path" || die "$label setup hook failed (exit $?); not starting FAH" 1
	else
		log "No $var configured; skipping $label setup"
	fi
}
run_hook CPU CPU_SETUP_SCRIPT
run_hook GPU GPU_SETUP_SCRIPT

mapfile -t fah_args < <(fah_argv)
log "Starting FAHClient as $FAH_USER (owner of install.sh): FAHClient ${fah_args[*]}"
# Run in the background; the client's own daemon mode proved unreliable.
runuser -u "$FAH_USER" -- FAHClient "${fah_args[@]}" &
fah_pid=$!

# Fail loudly if it dies immediately (bad config, port in use, ...).
sleep 3
kill -0 "$fah_pid" 2>/dev/null || die "FAHClient exited right after launch; check its log in $DEPLOY_DIR" 1
log "FAHClient running (pid $fah_pid)"

# A slot paused by an earlier run (a finished unit, or PAUSE_GRACE at the last
# shutdown) may stay paused across restarts, which would leave the GPU idle all
# window. Unpausing a running slot is harmless. The client may not be listening
# yet, so retry briefly; failure is a warning because the slot may not be paused.
unpaused=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
	if runuser -u "$FAH_USER" -- FAHClient --send-unpause >/dev/null 2>&1; then
		unpaused=1
		break
	fi
	sleep 3
done
if ((unpaused)); then
	log "Sent unpause to FAH"
else
	warn "could not send unpause to FAH after 10 attempts; if the slot was left paused, the GPU stays idle"
fi

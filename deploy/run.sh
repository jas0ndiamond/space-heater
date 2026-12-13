#!/bin/bash
# systemd entry point: start folding, then supervise the shutdown timer.
#
# Usage: run.sh [--check]
#
# The timer runs as this service's main process (exec), so `systemctl stop
# space-heater` cancels the pending shutdown.

set -uo pipefail
DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/scripts"

case "${1:-}" in
	--check)
		"$DIR/startup.sh" --check || exit $?
		exec "$DIR/shutdown_timer.sh" --check
		;;
	"") ;;
	*) echo "ERROR: unknown argument: $1 (usage: run.sh [--check])" >&2; exit 2 ;;
esac

"$DIR/startup.sh" || exit $?
exec "$DIR/shutdown_timer.sh"

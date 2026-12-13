#!/bin/bash
# Usage: cronjob.sh CONFIG_FILE
# Cron wrapper: runs wake.sh with CONFIG_FILE and appends timestamped stdout+stderr to
# <log_dir>/space-heater.log. Several crontab lines may call it with different configs;
# every log line carries the config's file name as a tag ("[date time] [name] text").
# Use an absolute CONFIG_FILE path: cron's working directory is the user's home.
# Failures before wake.sh starts (missing dependency, bad config) are logged too, to
# $PROJECT_DIR/log/space-heater.log until the configured log_dir is known.
# Overlapping runs of the same config are refused via flock (per-config lock file).
# Exit status is wake.sh's.

set -uo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

LOG_FILE="$PROJECT_DIR/log/space-heater.log" # replaced by <log_dir> once the config is loaded
TAG=""                                       # "[config-name] " once the argument is known
# die() (deploy/scripts/common.sh) also records failures here; stderr alone is lost under cron.
DIE_LOG="$LOG_FILE"
DIE_TAG=""

(($# == 1)) && [[ $1 != -* ]] || {
	echo "usage: cronjob.sh CONFIG_FILE" >&2
	die "cronjob.sh needs exactly one argument: the controller config file" 2
}
config_arg="$1"
TAG="[$(basename -- "$config_arg")] "
DIE_TAG="$TAG"

require_cmds jq:jq ts:moreutils flock:util-linux cksum:coreutils
load_config "$config_arg"

mkdir -p "$CFG_LOG_DIR" || die "cannot create log directory $CFG_LOG_DIR"
LOG_FILE="$CFG_LOG_DIR/space-heater.log"
DIE_LOG="$LOG_FILE"

# One lock per config file, so jobs for different hosts never block each other.
lock_id="$(cksum <<<"$CONFIG_FILE")"
exec 9>"$CFG_LOG_DIR/.cronjob-${lock_id%% *}.lock"
if ! flock -n 9; then
	log_line "$LOG_FILE" "${TAG}previous run with this config still active; skipping"
	exit 1
fi

ts_tag="${TAG% }"; ts_tag="${ts_tag//%/%%}" # ts treats the format as strftime: escape any %
log_line "$LOG_FILE" "${TAG}cronjob: starting ($CONFIG_FILE)"
"$PROJECT_DIR/scripts/wake.sh" "$CONFIG_FILE" 2>&1 | ts "[%Y-%m-%d %H:%M:%S] ${ts_tag}" >>"$LOG_FILE"
# With pipefail, a failing ts would also surface here, which is what we want.
rc="${PIPESTATUS[0]}"
log_line "$LOG_FILE" "${TAG}cronjob: finished (exit $rc)"
exit "$rc"

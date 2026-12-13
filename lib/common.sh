#!/bin/bash
# shellcheck shell=bash
# shellcheck disable=SC2034  # CFG_* are consumed by the scripts that source this file
# Shared helpers for the controller-side scripts (scripts/wake.sh, scripts/dist.sh,
# cronjob.sh). Source this file; do not execute it.
#
# Generic helpers (log, die, require_cmds, resolve_path, log_line) come from
# deploy/scripts/common.sh, which the host scripts share.

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	echo "ERROR: ${BASH_SOURCE[0]} is a library and cannot be run directly; source it from a script" >&2
	exit 2
fi

# The project directory (the parent of lib/), independent of who sourced this file.
PROJECT_DIR="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

# shellcheck source=../deploy/scripts/common.sh
if [[ ! -r $PROJECT_DIR/deploy/scripts/common.sh ]]; then
	echo "ERROR: no deploy directory: $PROJECT_DIR/deploy/scripts/common.sh is missing (the controller scripts share it with the host scripts)" >&2
	exit 1
fi
. "$PROJECT_DIR/deploy/scripts/common.sh"

CONFIG_KEYS_JSON='["hostname","host_mac","wake_delay","startup_timeout","ping_interval","ping_timeout","ssh_port","hold_file","log_dir"]'

# load_config [FILE]: read and validate a config file.
# FILE (relative paths are relative to the cwd), else $SPACE_HEATER_CONFIG, else
# conf/config.json in the project dir. Sets CONFIG_FILE (absolute) and CFG_*.
# Reports every problem, then exits 2. Requires jq: call require_cmds jq:jq first.
load_config() {
	local given="${1:-${SPACE_HEATER_CONFIG:-$PROJECT_DIR/conf/config.json}}" jq_err
	CONFIG_FILE="$(realpath -m -- "$given")"
	if [[ ! -e $CONFIG_FILE ]]; then
		die "config file does not exist: $given (copy conf/config.json.template to conf/config.json, or pass a path)" 2
	elif [[ -d $CONFIG_FILE ]]; then
		die "config path is a directory, not a file: $given" 2
	elif [[ ! -f $CONFIG_FILE ]]; then
		die "config path is not a regular file: $given" 2
	elif [[ ! -r $CONFIG_FILE ]]; then
		die "config file is not readable (permission denied): $given" 2
	elif [[ ! -s $CONFIG_FILE ]]; then
		die "config file is empty: $given" 2
	fi
	if ! jq_err="$(jq -e 'type == "object"' "$CONFIG_FILE" 2>&1 >/dev/null)"; then
		die "config file is not a valid JSON object: $given${jq_err:+ ($(head -n1 <<<"$jq_err"))}" 2
	fi

	local problems=() unknown k
	unknown="$(jq -r --argjson known "$CONFIG_KEYS_JSON" 'keys - $known | .[]' "$CONFIG_FILE")"
	while IFS= read -r k; do
		[[ -n $k ]] && problems+=("unknown key '$k' (typo?)")
	done <<<"$unknown"

	_cfg() { jq -r --arg k "$1" 'if has($k) and .[$k] != null then .[$k] | tostring else empty end' "$CONFIG_FILE"; }
	# _uint NAME VAR DEFAULT MIN MAX  (DEFAULT "" = required)
	_uint() {
		local v
		v="$(_cfg "$1")"
		if [[ -z $v ]]; then
			if [[ -z $3 ]]; then problems+=("'$1' is required"); return; fi
			v="$3"
		fi
		if ! [[ $v =~ ^[0-9]+$ ]] || ((v < $4 || v > $5)); then
			problems+=("'$1' must be an integer in $4..$5 (got '$v')")
			return
		fi
		printf -v "$2" '%s' "$v"
	}

	CFG_HOSTNAME="$(_cfg hostname)"
	if [[ -z $CFG_HOSTNAME ]]; then
		problems+=("'hostname' is required")
	elif ! [[ $CFG_HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9._:-]*[A-Za-z0-9])?$ ]]; then
		problems+=("'hostname' is not a valid host name or address (got '$CFG_HOSTNAME')")
	fi

	CFG_HOST_MAC="$(_cfg host_mac)"
	if [[ -z $CFG_HOST_MAC ]]; then
		problems+=("'host_mac' is required")
	elif ! [[ $CFG_HOST_MAC =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ ]]; then
		problems+=("'host_mac' must look like aa:bb:cc:dd:ee:ff (got '$CFG_HOST_MAC')")
	fi

	_uint wake_delay       CFG_WAKE_DELAY       60 0 3600
	_uint startup_timeout  CFG_STARTUP_TIMEOUT  "" 1 3600
	_uint ping_interval    CFG_PING_INTERVAL    10 1 600
	_uint ping_timeout     CFG_PING_TIMEOUT     5  1 600
	_uint ssh_port         CFG_SSH_PORT         22 1 65535

	local hold log_dir
	hold="$(_cfg hold_file)"
	CFG_HOLD_FILE="$(resolve_path "${hold:-wake.hold}" "$PROJECT_DIR")"
	log_dir="$(_cfg log_dir)"
	CFG_LOG_DIR="$(resolve_path "${log_dir:-log}" "$PROJECT_DIR")"

	if ((${#problems[@]})); then
		echo "ERROR: invalid configuration in $CONFIG_FILE:" >&2
		printf '  - %s\n' "${problems[@]}" >&2
		exit 2
	fi
}

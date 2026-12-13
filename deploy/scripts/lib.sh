#!/bin/bash
# shellcheck shell=bash
# Shared helpers for the remote-host scripts. Source this file; do not execute it.
# Generic helpers (log, die, require_cmds, resolve_path, log_line) are in common.sh.

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	echo "ERROR: ${BASH_SOURCE[0]} is a library and cannot be run directly; source it from a script" >&2
	exit 2
fi

SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" # <install>/scripts
DEPLOY_DIR="$(dirname "$SCRIPT_DIR")"                         # <install>: holds scripts/ and conf/
# Written by shutdown_timer.sh while it is waiting; read by shutdown_now.sh.
TIMER_PID_FILE="${SPACE_HEATER_PIDFILE:-/run/space-heater-timer.pid}"
# runuser, cpupower, etc. live in sbin, which is not on every user's PATH.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# shellcheck source=common.sh
. "$SCRIPT_DIR/common.sh"

# FAHClient runs as the owner of install.sh (FAH_USER, derived in load_conf), not as a
# configured account. CPU/GPU tuning (governor, fans, ...) is done by user-supplied hooks.
CONF_KEYS=(FAH_CONFIG FAH_ARGS RUN_SECONDS STARTUP_DELAY
	CPU_SETUP_SCRIPT GPU_SETUP_SCRIPT SEND_FINISH_AT FINISH_GRACE PAUSE_GRACE HOLD_FILE CHECK_SSH_HOLD CHECK_SCREEN_HOLD POWEROFF_CMD)

# load_conf: source and validate space-heater.conf (override: SPACE_HEATER_CONF).
# Reports every problem, then exits 2. Sets the variables in CONF_KEYS (resolved
# paths for FAH_CONFIG, HOLD_FILE and the two hooks) plus the FAH_ARGV array.
# Relative paths in the file resolve against DEPLOY_DIR (the install directory, the
# parent of scripts/), e.g. FAH_CONFIG="conf/config.xml", CPU_SETUP_SCRIPT="scripts/cpu_setup.sh".
load_conf() {
	CONF_FILE="${SPACE_HEATER_CONF:-$DEPLOY_DIR/conf/space-heater.conf}"
	[[ -f $CONF_FILE && -r $CONF_FILE ]] ||
		die "config file not found or unreadable: $CONF_FILE (copy conf/space-heater.conf.template to conf/space-heater.conf)" 2

	# The file is sourced as shell, so as root it must be owned by root or by the
	# owner of this directory (the operator who installed it) and not be writable
	# by anyone else.
	if ((EUID == 0)); then
		local owner mode diruid
		read -r owner mode < <(stat -c '%u %a' "$CONF_FILE")
		diruid="$(stat -c %u -- "$DEPLOY_DIR")"
		if [[ $owner != 0 && $owner != "$diruid" ]] || ((8#$mode & 8#022)); then
			die "$CONF_FILE must be owned by root or by the owner of $DEPLOY_DIR, and not group/world-writable (chown it to that owner; install.sh then fixes the modes)" 2
		fi
	fi

	local problems=() k _k known a fah_uid
	# Unknown keys: anything assigned at line start that we do not recognise.
	while IFS= read -r k; do
		known=0
		for _k in "${CONF_KEYS[@]}"; do [[ $k == "$_k" ]] && known=1; done
		if ((known)); then continue; fi
		case "$k" in
			FAH_USER) problems+=("FAH_USER was removed: FAHClient now runs as the owner of install.sh") ;;
			CPU_GOVERNOR) problems+=("CPU_GOVERNOR was removed: set the governor in a script named by CPU_SETUP_SCRIPT (see docs/CPU_SETUP.md)") ;;
			*) problems+=("unknown key '$k' (typo?)") ;;
		esac
	done < <(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$CONF_FILE")

	# Ignore anything inherited from the environment; the file is the source of truth.
	unset "${CONF_KEYS[@]}"
	# shellcheck disable=SC1090
	. "$CONF_FILE" || die "failed to source $CONF_FILE" 2

	: "${FAH_ARGS:=}" "${STARTUP_DELAY:=20}" "${CPU_SETUP_SCRIPT:=}" "${GPU_SETUP_SCRIPT:=}"
	: "${SEND_FINISH_AT:=start}" "${FINISH_GRACE:=0}" "${PAUSE_GRACE:=0}" "${HOLD_FILE:=fah.hold}"
	: "${CHECK_SSH_HOLD:=1}" "${CHECK_SCREEN_HOLD:=1}" "${POWEROFF_CMD=systemctl poweroff}"

	_conf_uint() { # NAME MIN MAX
		local v="${!1:-}"
		if ! [[ $v =~ ^[0-9]+$ ]] || ((v < $2 || v > $3)); then
			problems+=("$1 must be an integer in $2..$3 (got '${v}')")
		fi
	}
	_conf_bool() {
		[[ ${!1} == 0 || ${!1} == 1 ]] || problems+=("$1 must be 0 or 1 (got '${!1}')")
	}

	# FAHClient runs as the account that owns install.sh (never root: FAHClient refuses it).
	local fah_ok=0
	FAH_USER="$(stat -c %U -- "$DEPLOY_DIR/install.sh" 2>/dev/null)"
	if [[ -z $FAH_USER ]]; then
		problems+=("cannot determine the owner of $DEPLOY_DIR/install.sh (FAHClient runs as that user)")
	elif ! fah_uid="$(id -u "$FAH_USER" 2>/dev/null)"; then
		problems+=("the owner of $DEPLOY_DIR/install.sh ('$FAH_USER') is not a known account; FAHClient runs as that user")
	elif [[ $fah_uid == 0 ]]; then
		problems+=("install.sh is owned by root, but FAHClient cannot run as root; install this directory as the user who should run FAHClient")
	else
		fah_ok=1
	fi

	if [[ -z ${FAH_CONFIG:-} ]]; then
		problems+=("FAH_CONFIG is required (path to the FAH config.xml)")
	else
		FAH_CONFIG="$(resolve_path "$FAH_CONFIG" "$DEPLOY_DIR")"
		[[ -f $FAH_CONFIG && -r $FAH_CONFIG ]] || problems+=("FAH_CONFIG is not a readable file: $FAH_CONFIG")
	fi

	_conf_uint RUN_SECONDS 1 604800
	_conf_uint STARTUP_DELAY 0 3600
	_conf_uint FINISH_GRACE 0 86400
	_conf_uint PAUSE_GRACE 0 3600
	_conf_bool CHECK_SSH_HOLD
	_conf_bool CHECK_SCREEN_HOLD
	[[ $SEND_FINISH_AT == start || $SEND_FINISH_AT == end ]] ||
		problems+=("SEND_FINISH_AT must be 'start' or 'end' (got '$SEND_FINISH_AT')")

	HOLD_FILE="$(resolve_path "$HOLD_FILE" "$DEPLOY_DIR")"

	# Optional user-supplied hooks: resolve and require an executable file.
	local hook
	for hook in CPU_SETUP_SCRIPT GPU_SETUP_SCRIPT; do
		[[ -n ${!hook} ]] || continue
		printf -v "$hook" '%s' "$(resolve_path "${!hook}" "$DEPLOY_DIR")"
		[[ -f ${!hook} && -x ${!hook} ]] || problems+=("$hook is not an executable file: ${!hook}")
	done

	# Split FAH_ARGS on whitespace into an array; never eval'd or glob-expanded.
	read -r -a FAH_ARGV <<<"$FAH_ARGS"
	for a in "${FAH_ARGV[@]}"; do
		[[ $a == --config=* || $a == --config ]] &&
			problems+=("FAH_ARGS must not contain --config; set FAH_CONFIG instead")
	done

	# Checked as the FAH user, not as root (root can read anything): FAHClient must be able
	# to read its config, and to write its log and work files in its --chdir directory.
	# Only possible as root (runuser) or when already running as that user.
	if ((fah_ok)) && [[ -f $FAH_CONFIG ]] && { ((EUID == 0)) || [[ $(id -un) == "$FAH_USER" ]]; }; then
		local as=() chdir
		((EUID == 0)) && as=(runuser -u "$FAH_USER" --)
		"${as[@]}" test -r "$FAH_CONFIG" ||
			problems+=("FAH_CONFIG is not readable by the FAH user '$FAH_USER': $FAH_CONFIG")
		"${as[@]}" test -w "$FAH_CONFIG" ||
			warn "FAH_CONFIG is not writable by the FAH user '$FAH_USER' (FAHClient may want to rewrite it): $FAH_CONFIG"
		chdir="$DEPLOY_DIR"
		for a in "${FAH_ARGV[@]}"; do [[ $a == --chdir=* ]] && chdir="${a#--chdir=}"; done
		if [[ ! -d $chdir ]]; then
			problems+=("FAHClient's --chdir is not a directory: $chdir")
		elif ! "${as[@]}" test -w "$chdir" || ! "${as[@]}" test -x "$chdir"; then
			problems+=("FAHClient's --chdir is not writable by the FAH user '$FAH_USER' (its log and work files go there): $chdir")
		fi
	fi

	# Power-off command: whitespace-split into an array, never eval'd.
	read -r -a POWEROFF_ARGV <<<"$POWEROFF_CMD"
	((${#POWEROFF_ARGV[@]})) || problems+=("POWEROFF_CMD must not be empty")

	if ((${#problems[@]})); then
		echo "ERROR: invalid configuration in $CONF_FILE:" >&2
		printf '  - %s\n' "${problems[@]}" >&2
		exit 2
	fi
}

# fah_argv: print FAHClient arguments, one per line (config, chdir, user options).
fah_argv() {
	local a has_chdir=0
	for a in "${FAH_ARGV[@]}"; do
		[[ $a == --chdir=* ]] && has_chdir=1
	done
	printf '%s\n' "--config=$FAH_CONFIG"
	((has_chdir)) || printf '%s\n' "--chdir=$DEPLOY_DIR"
	((${#FAH_ARGV[@]})) && printf '%s\n' "${FAH_ARGV[@]}"
	return 0
}

# timer_pid: print the PID of the running shutdown timer (recorded in TIMER_PID_FILE)
# and return 0; return 1 if there is none. A stale file whose PID now belongs to some
# other process is rejected by checking the command line.
timer_pid() {
	local pid
	[[ -r $TIMER_PID_FILE ]] && read -r pid <"$TIMER_PID_FILE" && [[ $pid =~ ^[0-9]+$ ]] || return 1
	[[ -r /proc/$pid/cmdline ]] && tr '\0' ' ' <"/proc/$pid/cmdline" | grep -qF 'shutdown_timer.sh' || return 1
	printf '%s\n' "$pid"
}

# ssh_session_active: succeed if a non-root SSH session exists (and CHECK_SSH_HOLD=1).
ssh_session_active() {
	((CHECK_SSH_HOLD)) &&
		ps -eo user=,args= | awk '$1 != "root" && $2 == "sshd:" && $3 ~ /@/ { found = 1 } END { exit !found }'
}

# hold_reason [nossh]: if anything holds the host up, print why and succeed. The SSH
# session check is skipped with "nossh" (shutdown_now.sh waits for sessions separately).
hold_reason() {
	if [[ -e $HOLD_FILE ]]; then
		echo "hold file $HOLD_FILE exists"
		return 0
	fi
	if [[ ${1:-} != nossh ]] && ssh_session_active; then
		echo "active non-root SSH session"
		return 0
	fi
	if ((CHECK_SCREEN_HOLD)) && { pgrep -x SCREEN >/dev/null || pgrep -f '^tmux: server' >/dev/null; }; then
		echo "screen/tmux server running"
		return 0
	fi
	return 1
}

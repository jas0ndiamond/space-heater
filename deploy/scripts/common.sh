#!/bin/bash
# shellcheck shell=bash
# Helpers shared by the controller scripts (via lib/common.sh) and the host scripts
# (via deploy/scripts/lib.sh). Source this file; do not execute it.
# It lives in deploy/scripts/ so the copy shipped to the host is self-contained.

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	echo "ERROR: ${BASH_SOURCE[0]} is a library and cannot be run directly; source it from a script" >&2
	exit 2
fi

log()  { echo "INFO: $*"; }
warn() { echo "WARN: $*" >&2; }

# log_line FILE TEXT: append one "[YYYY-MM-DD HH:MM:SS] TEXT" line to FILE.
# Uses bash's own clock (no ts needed) and never fails the caller if FILE is unwritable.
log_line() { printf '[%(%Y-%m-%d %H:%M:%S)T] %s\n' -1 "$2" >>"$1" 2>/dev/null; }

# die MESSAGE [EXIT_CODE]: print "ERROR: MESSAGE" to stderr and exit (default 1).
# If DIE_LOG is set (a file path), the error is also appended there via log_line,
# prefixed with DIE_TAG if set. For callers whose stderr is lost, such as cron.
die() {
	if [[ -n ${DIE_LOG:-} ]]; then
		mkdir -p "$(dirname "$DIE_LOG")" 2>/dev/null
		log_line "$DIE_LOG" "${DIE_TAG:-}ERROR: $1"
	fi
	echo "ERROR: $1" >&2
	exit "${2:-1}"
}

# require_cmds cmd:apt-package ...
# Reports every missing binary at once with the package that provides it, then exits 3.
# A hint containing a space is printed as given (e.g. install instructions).
require_cmds() {
	local pair cmd hint missing=()
	for pair in "$@"; do
		cmd="${pair%%:*}"
		hint="${pair#*:}"
		[[ $hint == *" "* ]] || hint="apt package: $hint"
		command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd ($hint)")
	done
	if ((${#missing[@]})); then
		die "missing required commands:$(printf '\n  - %s' "${missing[@]}")" 3
	fi
}

# resolve_path PATH BASE -> absolute path; a relative PATH is resolved against BASE.
resolve_path() {
	case "$1" in
		/*) printf '%s\n' "$1" ;;
		*)  printf '%s/%s\n' "$2" "$1" ;;
	esac
}

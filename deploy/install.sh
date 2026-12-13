#!/bin/bash
# Install (or remove) the space-heater systemd unit for this copy of deploy/
# (the install directory holds install.sh, run.sh, scripts/ and conf/).
#
# Usage: install.sh [--uninstall] [--no-systemctl]
#   (none)          secure this directory, verify config, render the unit, enable it
#                   for boot (does NOT start it)
#   --uninstall     stop, disable and remove the unit
#   --no-systemctl  only write/remove the unit file (testing; UNIT_DIR overrides the target)
#
# Everything in this directory runs as root at boot. This is meant to be a
# self-contained install in the operator's own directory (e.g. ~/space-heater-deploy),
# so the trusted owner is whoever owns the install directory (the "operator", or root).
# As root, this script makes sure nobody ELSE can modify the install. It never
# changes ownership: it trusts wherever the directory landed (its owner, or root),
# and sets modes (the install directory, scripts/ and conf/ 755; *.sh/executables
# 755; config.xml and space-heater.conf and their templates 600; others 644). Other
# subdirectories are left alone (e.g. FAH's data dir). It refuses to continue,
# changing nothing, if a file in those three directories or a parent directory is
# owned by anyone else or is writable by group/others (they could edit or swap the
# install), or if CPU_SETUP_SCRIPT or GPU_SETUP_SCRIPT lives somewhere not owned by
# root/the owner or writable by others.
# FAHClient runs as the owner of this script, so (unless that is root, which is
# refused) that account can also edit what runs as root at boot; that is inherent
# to a self-contained user-directory install.
#
# Existing installs: once the pre-flight check passes, any previous
# space-heater.service is stopped, disabled and removed (including stale enablement
# links) before the new unit is written, so moving the directory or reinstalling
# never leaves two. The old directory is not deleted, and unit drop-ins are left
# alone with a warning. Only space-heater.service is considered; nothing else on
# the system is inspected or modified.
#
# Idempotent. Must run as root; --no-systemctl as non-root (testing) skips the
# ownership step with a warning.

set -uo pipefail
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/scripts/lib.sh"

UNIT_NAME=space-heater.service
UNIT_DIR="${UNIT_DIR:-/etc/systemd/system}"
uninstall=0
use_systemctl=1
for arg in "$@"; do
	case "$arg" in
		--uninstall) uninstall=1 ;;
		--no-systemctl) use_systemctl=0 ;;
		*) die "unknown argument: $arg (usage: install.sh [--uninstall] [--no-systemctl])" 2 ;;
	esac
done

((EUID == 0 || ! use_systemctl)) || die "install.sh must be run as root" 1
((use_systemctl)) && require_cmds systemctl:systemd
unit="$UNIT_DIR/$UNIT_NAME"

# remove_existing: stop, disable and delete an installed space-heater.service and
# any stale enablement links. Safe to call when nothing is installed.
remove_existing() {
	local found=0 old_exec="" old_dir w
	if [[ -e $unit || -L $unit ]]; then
		found=1
		old_exec="$(sed -n 's/^ExecStart=//p' -- "$unit" 2>/dev/null | head -n1)"
		log "Found existing install: $unit${old_exec:+ (ExecStart=$old_exec)}"
		old_dir="$(dirname -- "${old_exec%% *}")"
		if [[ -n $old_exec && $old_dir != "$DEPLOY_DIR" ]]; then
			warn "the existing install runs from $old_dir, not $DEPLOY_DIR; replacing it (that directory is not deleted)"
		fi
	fi
	if ((use_systemctl)); then
		if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
			found=1
			log "The existing service is running; stopping it (this also stops its FAHClient and cancels its pending shutdown)"
		fi
		systemctl disable --now "$UNIT_NAME" 2>/dev/null || true
		systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true
	fi
	rm -f -- "$unit"
	for w in "$UNIT_DIR"/*.wants/"$UNIT_NAME"; do
		if [[ -L $w ]]; then
			found=1
			rm -f -- "$w"
			log "Removed stale enablement link $w"
		fi
	done
	[[ -d $unit.d ]] && warn "drop-in directory $unit.d left in place (it may still apply to the new unit)"
	((use_systemctl)) && { systemctl daemon-reload || warn "daemon-reload failed"; }
	((found)) && log "Removed $unit" || log "No existing install found"
	return 0
}

if ((uninstall)); then
	remove_existing
	exit 0
fi

# The unit embeds this directory; keep it free of characters that need escaping.
[[ $DEPLOY_DIR =~ ^/[A-Za-z0-9._/+-]+$ ]] ||
	die "install directory '$DEPLOY_DIR' must be absolute and use only letters, digits and ._/+-" 2

# The trusted owner of this install is whoever owns this directory (no uid is assumed).
OWNER_UID="$(stat -c %u -- "$DEPLOY_DIR")"

# _trusted DIR|FILE: owned by root or the install owner, and not group/other-writable
# (a sticky bit, as on /tmp, is accepted).
_trusted() {
	local owner mode
	read -r owner mode < <(stat -c '%u %a' -- "$1") || return 1
	[[ $owner == 0 || $owner == "$OWNER_UID" ]] || return 1
	if ((8#$mode & 8#022)) && ! ((8#$mode & 8#1000)); then return 1; fi
	return 0
}

# untrusted_chain PATH: print PATH and each ancestor that is not trusted.
untrusted_chain() {
	local d="$1"
	while :; do
		_trusted "$d" || echo "$d"
		[[ $d == / ]] && break
		d="$(dirname "$d")"
	done
}

secure_install_dir() {
	local bad f d
	bad="$(untrusted_chain "$(dirname "$DEPLOY_DIR")")"
	if [[ -n $bad ]]; then
		echo "ERROR: cannot secure $DEPLOY_DIR: these parent directories are owned by another user or writable by group/others," >&2
		echo "       so someone other than you could replace this directory and run code as root:" >&2
		printf '  - %s\n' $bad >&2
		echo "       Fix their ownership/permissions, or move the install to a directory only you (or root) can write to." >&2
		exit 1
	fi
	# Pass 1: scripts/ and conf/ must be real directories, and every file directly in the
	# install directory, scripts/ or conf/ must already belong to root or the owner.
	local dirs=("$DEPLOY_DIR" "$DEPLOY_DIR/scripts" "$DEPLOY_DIR/conf")
	local files=() foreign=() owner
	for d in "${dirs[@]}"; do
		if [[ -L $d || ! -d $d ]]; then die "$d must be a real directory (not a symlink); the install layout is <dir>/scripts and <dir>/conf" 1; fi
		owner="$(stat -c %u -- "$d")"
		if [[ $owner != 0 && $owner != "$OWNER_UID" ]]; then foreign+=("$d (uid $owner)"); fi
		while IFS= read -r -d '' f; do
			if [[ -L $f ]]; then
				warn "symlink left untouched (its target runs as root if used): $f"
				continue
			fi
			owner="$(stat -c %u -- "$f")"
			if [[ $owner != 0 && $owner != "$OWNER_UID" ]]; then foreign+=("$f (uid $owner)"); else files+=("$f"); fi
		done < <(find "$d" -mindepth 1 -maxdepth 1 ! -type d -print0)
	done
	if ((${#foreign[@]})); then
		echo "ERROR: these are owned by neither root nor the owner of $DEPLOY_DIR (uid $OWNER_UID):" >&2
		printf '  - %s\n' "${foreign[@]}" >&2
		echo "       install.sh does not change ownership. chown them yourself (or re-copy them as the directory's owner)." >&2
		exit 1
	fi
	# Pass 2: modes only.
	for d in "${dirs[@]}"; do chmod 755 -- "$d" || die "cannot set mode on $d" 1; done
	for f in "${files[@]}"; do
		case ${f##*/} in
		config.xml | config.xml.template | space-heater.conf | space-heater.conf.template) mode=600 ;; # may hold a passkey
		*.sh) mode=755 ;;
		*) if [[ -x $f ]]; then mode=755; else mode=644; fi ;;
		esac
		chmod "$mode" -- "$f" || die "cannot chmod $f" 1
	done
	log "Secured $DEPLOY_DIR (trusted owner uid $OWNER_UID; ownership unchanged; dirs 755, scripts 755, config files and their templates 600, other files 644; other subdirectories untouched)"
}

if ((EUID == 0)); then
	secure_install_dir
else
	warn "not root: skipping ownership/permission hardening (testing only)"
fi

"$DEPLOY_DIR/run.sh" --check || die "pre-flight check failed; unit not installed" $?

# The setup hooks run as root too; nobody but root/the owner may be able to replace them.
if ((EUID == 0)); then
	mapfile -t hooks < <(load_conf >/dev/null; printf '%s\n%s\n' "$CPU_SETUP_SCRIPT" "$GPU_SETUP_SCRIPT")
	hook_names=(CPU_SETUP_SCRIPT GPU_SETUP_SCRIPT)
	for i in 0 1; do
		[[ -n ${hooks[i]} ]] || continue
		bad="$(untrusted_chain "$(readlink -f -- "${hooks[i]}")")"
		if [[ -n $bad ]]; then
			echo "ERROR: ${hook_names[i]} runs as root but these are owned by another user or writable by group/others:" >&2
			printf '  - %s\n' $bad >&2
			echo "       Fix them, or move the hook into this directory." >&2
			exit 1
		fi
	done
fi

template="$DEPLOY_DIR/conf/space-heater.service.template"
[[ -r $template ]] || die "missing $template" 1
mkdir -p -- "$UNIT_DIR" || die "cannot create $UNIT_DIR" 1
tmp="$(mktemp "$UNIT_DIR/.$UNIT_NAME.XXXXXX")" || die "cannot write to $UNIT_DIR" 1
# Render first, so a rendering failure leaves any existing install untouched.
if ! { sed "s|@DEPLOY_DIR@|$DEPLOY_DIR|g" "$template" >"$tmp" && chmod 644 "$tmp"; }; then
	rm -f -- "$tmp"
	die "failed to render $unit" 1
fi
remove_existing
if ! mv -f -- "$tmp" "$unit"; then
	rm -f -- "$tmp"
	die "failed to write $unit" 1
fi
log "Wrote $unit"

if ((use_systemctl)); then
	systemctl daemon-reload || die "daemon-reload failed" 1
	systemctl enable "$UNIT_NAME" || die "enable failed" 1
	log "Enabled for boot. Start now with: systemctl start $UNIT_NAME"
fi

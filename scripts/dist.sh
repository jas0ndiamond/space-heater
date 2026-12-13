#!/bin/bash
# Build space-heater.tar.gz: deploy/ (the part that runs on the FAH host) with its scripts/
# and conf/ directories, under a single top-level directory "space-heater-deploy/" (there
# is no deploy/ level), so it extracts to space-heater-deploy/install.sh etc.
#
# usage: dist.sh --conf FILE --fah-config FILE [OUTPUT_FILE]
#        dist.sh --minimal [--conf FILE] [--fah-config FILE] [OUTPUT_FILE]
#
#   --conf FILE        the host config, shipped as conf/space-heater.conf
#   --fah-config FILE  FAH's config.xml, shipped where FAH_CONFIG in that host config
#                      says (a path relative to the install directory)
#   --minimal          waive the requirement for both: use when the files are already in
#                      place on the host. Whichever you do pass is still shipped.
#   OUTPUT_FILE        default: space-heater.tar.gz in the project root
#
# Without --minimal both flags are required, and the result is validated as the host
# will validate it (load_conf). Nothing is picked up automatically from deploy/: a
# space-heater.conf or config.xml sitting there is never shipped unless you pass it.
# A folding config with a value still set to a YOUR_... placeholder is refused.
# Only the files directly in deploy/, deploy/scripts/ and deploy/conf/ are shipped; never
# fah.hold, editor swap files or other subdirectories (FAH's work data).
#
# The archive can hold your FAH passkey, so it is written with mode 600: keep it private.
# Extract it as the user who should own the install, not root: the owner of install.sh
# is who FAHClient runs as.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"
# shellcheck source=../lib/common.sh
. "$SCRIPT_DIR/../lib/common.sh"

USAGE="usage: dist.sh --conf FILE --fah-config FILE [OUTPUT_FILE]   (or: dist.sh --minimal [...])"
conf_arg="" fah_arg="" minimal=0 out_arg=""
while (($#)); do
	case "$1" in
		-h | --help) echo "$USAGE"; exit 0 ;;
		--minimal | -minimal) minimal=1 ;;
		--conf | --fah-config)
			(($# >= 2)) || die "$1 needs a file argument. $USAGE" 2
			if [[ $1 == --conf ]]; then conf_arg="$2"; else fah_arg="$2"; fi
			shift
			;;
		-*) die "unknown option: $1. $USAGE" 2 ;;
		*) [[ -z $out_arg ]] || die "$USAGE" 2; out_arg="$1" ;;
	esac
	shift
done

if ((!minimal)); then
	[[ -n $conf_arg ]] || die "--conf FILE is required (the host config), or pass --minimal if it is already in place. $USAGE" 2
	[[ -n $fah_arg ]] || die "--fah-config FILE is required (FAH's config.xml), or pass --minimal if it is already in place. $USAGE" 2
fi
for f in "$conf_arg" "$fah_arg"; do
	[[ -z $f || (-f $f && -r $f) ]] || die "not a readable file: $f" 2
done
[[ -z $fah_arg ]] || ! grep -qE "v=['\"]YOUR_" -- "$fah_arg" ||
	die "$fah_arg still contains YOUR_... placeholders (user, team or passkey): fill them in first" 2
[[ -z $fah_arg || -n $conf_arg ]] || die "--fah-config needs --conf: FAH_CONFIG in the host config says where it is shipped" 2

require_cmds tar:tar gzip:gzip find:findutils xargs:findutils sort:coreutils realpath:coreutils mktemp:coreutils cp:coreutils install:coreutils || exit $?
[[ -z $conf_arg ]] || conf_arg="$(realpath -- "$conf_arg")"
[[ -z $fah_arg ]] || fah_arg="$(realpath -- "$fah_arg")"

deploy_dir="$PROJECT_DIR/deploy"
out="$(realpath -m -- "${out_arg:-$PROJECT_DIR/space-heater.tar.gz}")"
[[ ! -d $out ]] || die "output path is a directory: $out" 2
[[ -d $deploy_dir ]] || die "no deploy directory in $PROJECT_DIR" 1
mkdir -p -- "$(dirname "$out")" || die "cannot create the output directory for $out" 1
tmp="$(mktemp "$out.XXXXXX")" || die "cannot create a temporary file next to $out" 1
stage="$(mktemp -d)" || die "cannot create a staging directory" 1
trap 'rm -rf -- "$tmp" "$stage"' EXIT
root="$stage/space-heater-deploy"
mkdir -p -- "$root"

# Stage the files of deploy/, deploy/scripts/ and deploy/conf/ (never a config, hold file,
# swap file or other subdirectory). If the output lives in one of them, keep it (and its
# temp file) out of the archive.
for sub in . scripts conf; do
	src="$deploy_dir"
	[[ $sub == . ]] || src="$deploy_dir/$sub"
	[[ -d $src ]] || die "no $sub directory in $deploy_dir" 1
	mkdir -p -- "$root/$sub"
	skip_out="" skip_tmp=""
	[[ $out == "$src"/* ]] && skip_out="./${out#"$src"/}"
	[[ $tmp == "$src"/* ]] && skip_tmp="./${tmp#"$src"/}"
	(cd "$src" && find . -maxdepth 1 \( -type f -o -type l \) \
		! -name fah.hold ! -name space-heater.conf ! -name config.xml ! -name '*.swp' \
		! -path "${skip_out:-./.none}" ! -path "${skip_tmp:-./.none}" \
		-print0 | xargs -0 -r cp -Pp -t "$root/$sub") || die "staging the deploy files failed" 1
done

if [[ -n $conf_arg ]]; then
	install -m 600 -- "$conf_arg" "$root/conf/space-heater.conf" || die "cannot stage $conf_arg" 1
fi

# FAH_CONFIG says where the folding config goes, relative to the install directory.
if [[ -n $fah_arg ]]; then
	rel="$("${BASH:-bash}" -c '. "$1"; printf "%s" "${FAH_CONFIG:-}"' _ "$root/conf/space-heater.conf" 2>/dev/null)" ||
		die "cannot read FAH_CONFIG from $conf_arg" 2
	[[ -n $rel ]] || die "FAH_CONFIG is not set in $conf_arg" 2
	case "$rel" in
		/* | ../* | */../* | .. | */..) die "FAH_CONFIG is '$rel' in $conf_arg: it must be a relative path inside the install directory so $fah_arg can be shipped there" 2 ;;
	esac
	mkdir -p -- "$root/$(dirname "$rel")"
	install -m 600 -- "$fah_arg" "$root/$rel" || die "cannot stage $fah_arg" 1
fi

# Validate the staged install exactly as the host will (needs both files present).
if [[ -n $conf_arg && -n $fah_arg ]]; then
	(cd "$root" && SPACE_HEATER_CONF="$root/conf/space-heater.conf" "${BASH:-bash}" -c '. ./scripts/lib.sh; load_conf') ||
		die "$conf_arg is invalid for the host (see above); not building" 2
else
	log "--minimal: the configuration is not fully shipped or validated; it must already be in place on the host"
fi

(cd "$stage" && find space-heater-deploy \( -type f -o -type l \) -print0 | LC_ALL=C sort -z |
	tar --null --no-recursion -czf "$tmp" -T -)
rcs=("${PIPESTATUS[@]}")
for rc in "${rcs[@]}"; do ((rc == 0)) || die "building the archive failed (exit codes: ${rcs[*]})" 1; done

mv -f -- "$tmp" "$out" || die "cannot write $out" 1
chmod 600 -- "$out" # may contain the FAH passkey
log "Wrote $out ($(tar -tzf "$out" | wc -l) entries)"

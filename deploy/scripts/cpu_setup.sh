#!/bin/bash
# Default CPU setup hook: set the "performance" scaling governor on every CPU.
# Runs as root with no arguments (see docs/CPU_SETUP.md). Writes sysfs directly, so
# it needs nothing beyond stock Debian (no cpupower).
#
# Exit 0: governor set on all CPUs, or this host exposes no cpufreq interface (for
#         example some VMs), in which case there is nothing to tune.
# Exit 1: a CPU does not offer "performance", a write failed, or the value did not
#         stick. Startup aborts rather than folding on the wrong governor.
#
# CPU_SYSFS_DIR overrides the sysfs location (used by the tests).
set -uo pipefail

GOVERNOR=performance
CPU_DIR="${CPU_SYSFS_DIR:-/sys/devices/system/cpu}"

shopt -s nullglob
files=("$CPU_DIR"/cpu[0-9]*/cpufreq/scaling_governor)
if ((${#files[@]} == 0)); then
	echo "cpu_setup.sh: no cpufreq interface under $CPU_DIR; nothing to set" >&2
	exit 0
fi

failed=0
for f in "${files[@]}"; do
	d="${f%/scaling_governor}"
	if [[ -r $d/scaling_available_governors ]] && ! grep -qw "$GOVERNOR" "$d/scaling_available_governors"; then
		echo "cpu_setup.sh: $GOVERNOR is not available for $d (offers: $(<"$d/scaling_available_governors"))" >&2
		failed=1
		continue
	fi
	if ! echo "$GOVERNOR" >"$f" 2>/dev/null; then
		echo "cpu_setup.sh: cannot write $f" >&2
		failed=1
		continue
	fi
	if [[ "$(<"$f")" != "$GOVERNOR" ]]; then
		echo "cpu_setup.sh: $f did not take $GOVERNOR (is now $(<"$f"))" >&2
		failed=1
	fi
done

((failed == 0)) || exit 1
echo "cpu_setup.sh: governor set to $GOVERNOR on ${#files[@]} CPU(s)"

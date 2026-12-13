#!/bin/bash
# Default GPU setup hook: a no-op. Edit it to tune your GPU before FAHClient starts.
# Runs as root with no arguments, after STARTUP_DELAY and the CPU hook (see
# docs/GPU_SETUP.md). A non-zero exit aborts startup, so end with `exit 0` on success.
# Keep it idempotent and quick; its output goes to the journal.
#
# Ideas, all NVIDIA-specific and untested here (check attribute names against your
# driver version with `nvidia-settings -q all` or `nvidia-settings --help`):
#
# nvidia-settings talks to a running X server, so it needs a display and an X
# authority file. Under systemd neither is set (root has no cookie), which fails with
# "Authorization required, but no authorization protocol specified" or "Invalid
# MIT-MAGIC-COOKIE-1 key". The cookie changes every time X starts, so find the running
# server's authority file at run time instead of hardcoding it:
#   export DISPLAY=:0
#   XAUTHORITY="$(ps -ww -C Xorg -o args= | sed -n 's/.* -auth \([^ ]*\).*/\1/p' | head -n1)"
#   export XAUTHORITY
# The server may not be up yet, so wait for /tmp/.X11-unix/X0 first. Wayland sessions
# and hosts with no display manager need another route (a private X server for this
# hook). All of this, with caveats, is in docs/GPU_SETUP.md. If nvidia-settings hangs
# or fails right after boot, raise STARTUP_DELAY.
#
# Fan control and clock offsets are locked unless Coolbits is enabled in the X
# config (for example `nvidia-xconfig --cool-bits=28`; 4 = fan, 8 = clock offsets,
# 16 = overvoltage; the values add).
#
# Fan speed (manual control, then a target percentage):
#   nvidia-settings -a "[gpu:0]/GPUFanControlState=1" \
#                   -a "[fan:0]/GPUTargetFanSpeed=95"
#
# Performance profile (PowerMizer; 1 = prefer maximum performance):
#   nvidia-settings -a "[gpu:0]/GPUPowerMizerMode=1"
#
# Clock offsets (MHz; the performance level index varies by GPU, often 3 or 4):
#   nvidia-settings -a "[gpu:0]/GPUGraphicsClockOffset[3]=100" \
#                   -a "[gpu:0]/GPUMemoryTransferRateOffset[3]=500"
#
# Settings that do not need X, via nvidia-smi:
#   nvidia-smi -pm 1        # persistence mode
#   nvidia-smi -pl 220      # power limit in watts (must be within the GPU's range)
#
# Multiple GPUs: repeat per index ([gpu:1], [fan:1], `nvidia-smi -i 1 ...`).
# If you call nvidia-settings or nvidia-smi, add `set -euo pipefail` at the top so a
# failed command aborts startup instead of folding with the wrong settings.

echo "gpu_setup.sh: no GPU settings configured; nothing to do"
exit 0

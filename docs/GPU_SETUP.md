# GPU setup hook

space-heater never calls `nvidia-*` itself. `deploy/scripts/gpu_setup.sh` is the default GPU hook and is enabled in the config template (`GPU_SETUP_SCRIPT="scripts/gpu_setup.sh"`), but it is a **no-op**: it only logs that nothing is configured and exits 0. Its comments show `nvidia-settings` and `nvidia-smi` examples (fan speed, PowerMizer performance profile, clock offsets, persistence mode, power limit). Edit it for your hardware, or point `GPU_SETUP_SCRIPT` at your own script; comment the key out to skip the GPU hook.

## Contract

- Executable file; relative paths resolve against `deploy/`.
- Run as **root**, with **no arguments**, after `STARTUP_DELAY` and the [CPU hook](CPU_SETUP.md), before FAHClient starts.
- Exit 0 on success. Any non-zero exit **aborts startup**; FAH is not started
  (better no folding than folding with the wrong fan curve).
- Must be idempotent and finish promptly. Its output goes to the journal.
- Not set = skipped, logged as such.
- Runs as root, so only root or the owner of `deploy/` may be able to change it: it and its directories must be owned by one of them and not group/world-writable. `install.sh` secures a hook placed inside `deploy/` and refuses one stored where someone else could edit it.

## Example (adapt to your hardware; untested here; also in `gpu_setup.sh`'s comments)

```bash
#!/bin/bash
set -euo pipefail
# Needs a running X server for nvidia-settings; adjust DISPLAY/XAUTHORITY for your host.
export DISPLAY=:0
nvidia-smi -pm 1                       # persistence mode
nvidia-smi -pl 220                     # power limit, watts
nvidia-settings -a "[gpu:0]/GPUFanControlState=1" -a "[fan:0]/GPUTargetFanSpeed=95"
```

If `nvidia-settings` hangs shortly after boot, raise `STARTUP_DELAY`.

## `nvidia-settings` fails with an authorization error

Under systemd the hook runs as root with no display and no X credentials, so `nvidia-settings` often fails with one of:

- `Authorization required, but no authorization protocol specified`: no X authority file was supplied (`XAUTHORITY` unset, or the default `~/.Xauthority` does not exist for root).
- `Invalid MIT-MAGIC-COOKIE-1 key`: an authority file was found but its cookie is not the one the running X server uses (a stale file, or a different user's).

In both cases an X server is up and root is simply not authorized to talk to it. Everything below is untested on real hardware; verify with `sudo DISPLAY=:0 XAUTHORITY=... nvidia-settings -q gpus` before relying on it.

1. **Use the running server's own authority file.** The cookie is regenerated each time X starts, so find it at run time instead of hardcoding it. The server's command line names it:
   ```bash
   export DISPLAY=:0
   XAUTHORITY="$(ps -ww -C Xorg -o args= | sed -n 's/.* -auth \([^ ]*\).*/\1/p' | head -n1)"
   export XAUTHORITY
   ```
   Typical locations (do not hardcode them): GDM `/run/user/<uid>/gdm/Xauthority` or `/run/gdm3/auth-for-*/database`, LightDM `/var/run/lightdm/root/:0`, SDDM `/run/sddm/xauth_*` (random name), `startx` the user's `~/.Xauthority`. If no `Xorg` process lists `-auth`, X was started without one and only `DISPLAY` is needed.
2. **Wait for X.** The service can start before the display manager does. In the hook, wait for the socket before calling `nvidia-settings`, for example `for _ in $(seq 60); do [[ -S /tmp/.X11-unix/X0 ]] && break; sleep 1; done`, and fail if it never appears.
3. **Authorize root from the session instead.** As the logged-in user: `xhost +SI:localuser:root`. This only works once someone is logged in, so it does not help at boot.
4. **Run a private X server for the hook** (the most robust option on a machine with no display manager, or one you do not want to depend on): create a root-owned authority file, start `X :1` against it, run `nvidia-settings` with `DISPLAY=:1 XAUTHORITY=<that file>`, then stop X. Enable Coolbits in the X config first (`nvidia-xconfig --allow-empty-initial-configuration --cool-bits=28`). This avoids cookie discovery entirely.
5. **Wayland.** GNOME on Wayland exposes only an Xwayland server whose authority file has a random name, and fan control through `nvidia-settings` is unavailable. Use an Xorg session or option 4.
6. **Skip X where you can.** `nvidia-smi -pm 1` (persistence mode) and `nvidia-smi -pl <watts>` (power limit) need no X server and no authorization. Fan speed on most GeForce cards is not available through `nvidia-smi`, so fan control is what needs X.

If the hook fails with `set -e`, startup aborts and FAH does not start (see the contract above); the error is in `journalctl -u space-heater`.

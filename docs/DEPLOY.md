# Deploying to the remote host

`deploy/` is a self-contained install in the operator's own directory on the FAH host (for example `~/space-heater-deploy`). The only thing outside it is one systemd unit, written by `install.sh`. The step-by-step instructions are in `deploy/README.md`, which travels with the directory; this page is the overview.

## Steps

1. **Prerequisites.** Debian with systemd and `sudo`; `FAHClient` (the `.deb` from foldingathome.org, not in Debian's repos) with a `config.xml` ([FAH_CONFIG.md](FAH_CONFIG.md) has GPU-only templates, including a single-GPU one with identity placeholders). The scripts and shipped hooks need nothing else from apt; install only what your own hooks need.
2. **Copy.** `rsync -a --mkpath deploy/ USER@HOST:space-heater-deploy/`, or `scripts/dist.sh --conf FILE --fah-config FILE` (or `--minimal`) and `tar -xzf space-heater.tar.gz` as the operator (not root). `rsync` copies everything in `deploy/`, including your configs. `dist.sh --conf FILE --fah-config FILE` ships the configs you name and validates them; `dist.sh --minimal` ships none. See the README, "Release tarball".
3. **Configure.** Skip what the tarball already shipped. Otherwise `cp conf/space-heater.conf.template conf/space-heater.conf`, edit it ([CONFIG.md](CONFIG.md)), put your `config.xml` where `FAH_CONFIG` says, and optionally run `./run.sh --check`.
4. **Dry run.** Set `POWEROFF_CMD="/bin/echo would-poweroff"` and `RUN_SECONDS=60`, start the service, and watch `journalctl -u space-heater -f`. It should end with `Executing shutdown: /bin/echo would-poweroff`. Then restore your values. (The test suite never powers off either: every test config points `POWEROFF_CMD` at a stub.)
5. **Install.** `sudo ./install.sh`, then optionally `sudo systemctl start space-heater`. The unit is rendered from `conf/space-heater.service.template` because systemd needs an absolute path in `ExecStart` and the install directory is wherever you put it; if you move the directory, re-run `install.sh`.

What happens at the end of the window (grace periods, holds, pause) is in `deploy/README.md`, "Shutdown sequence, grace periods and holds".

## What `install.sh` does

Everything in the directory runs as root at boot, so `install.sh` makes sure nobody but root and the directory's owner can modify it, then installs the unit. In order:

1. **Modes only.** It never changes ownership and assumes no particular user: the trusted owner is whoever owns the directory, plus root. It sets `755` on the install directory, `scripts/` and `conf/` and on the scripts, `600` on `config.xml`, `space-heater.conf` and their templates (a passkey may live there), and `644` on other files directly in those three directories. Other subdirectories (FAH's data) are left alone.
2. **Refusals** (exit 1, nothing changed): a top-level file owned by anyone else; a parent directory owned by someone else or group/world-writable without the sticky bit; a CPU/GPU hook (or a directory above it) owned by someone else or group/world-writable.
3. **Pre-flight.** It runs `run.sh --check`; if that fails, no unit is written and an existing install is untouched.
4. **Replace any existing install.** A previous `space-heater.service` and its stale enablement links are stopped, disabled and removed first, so reinstalling or moving never leaves two. It names an old directory that differs (not deleted) and leaves unit drop-ins with a warning. Stopping a running old service also stops its FAHClient and cancels its pending shutdown. Only `space-heater.service` is considered.
5. **Write and enable.** The unit is written for this directory's path and enabled for boot, not started.

`install.sh --uninstall` runs the same cleanup. As the owner you can edit the config and toggle the hold file without `sudo`.

## Who FAHClient runs as

The account that owns `install.sh`, never root and not a config key; a root-owned `install.sh` fails the check. That account owns the scripts that run as root, so it can change what runs as root at the next boot. On a single-user host whose owner already has `sudo`, nothing extra is exposed. FAHClient can't run as a different, less-privileged account in this layout.

## Behaviour

Boot: `run.sh --check` → `startup.sh` (hold check, delay, CPU hook, GPU hook, FAHClient) → `shutdown_timer.sh` as the main process, which after `RUN_SECONDS` checks holds and runs `POWEROFF_CMD`.

- **Cancel a pending shutdown:** `sudo systemctl stop space-heater` (also stops FAHClient), or create `deploy/fah.hold`.
- **End the run early:** `exec sudo scripts/shutdown_now.sh [-y] [--wait SECONDS]` (ends the timer's sleep once your SSH session is gone; the normal shutdown sequence follows); see `deploy/README.md`, "Ending early".
- **Holds at shutdown:** a hold file, a non-root SSH session or a `screen`/`tmux` server cancels the power-off; the service exits 0 and the host stays up.
- **Hold file at boot:** `startup.sh` refuses to start FAH and the service fails (exit 1). Delete the file and `sudo systemctl start space-heater`.
- **No restarts, no repairs:** the service never restarts itself. The check runs again at boot as `ExecStartPre`; if something changed since install (ownership, a writable hook, a missing binary) the service fails with the reason in the journal. Re-run `sudo ./install.sh`.
- **Home on a late mount:** if your home directory is on a separate or encrypted mount that isn't available at boot, the service can't start. Keep the install on the root filesystem.
- **Other starters:** if something else already starts FAH or `startup.sh` at boot (rc.local, cron `@reboot`, another unit), disable it or FAH starts twice. `install.sh` doesn't look for these.

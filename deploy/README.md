# deploy: remote host setup

This directory runs on the Folding@home (FAH) workstation. At boot a systemd service starts FAH, then powers the host off after a set window. The controller wakes the host; this directory doesn't. It is a self-contained install in the operator's own directory (examples use `~/space-heater-deploy`); the only thing outside it is one systemd unit file. The absolute path may contain only letters, digits and `._/+-`.

## What happens at boot

`space-heater.service` (runs as root, never restarts) runs `run.sh`:

1. `--check` (`ExecStartPre`): verifies dependencies, config and ownership; on failure nothing starts.
2. `startup.sh`: refuses if the hold file exists; waits `STARTUP_DELAY`; runs the CPU then GPU hook; starts `FAHClient` in the background as the owner of `install.sh` (never root).
3. `shutdown_timer.sh` (the service's main process): sleeps `RUN_SECONDS`, tells FAH to finish, checks holds, pauses FAH and waits up to `PAUSE_GRACE` for the core to exit, runs `POWEROFF_CMD`.

Boot never repairs permissions: if something changed after install, the service fails with the reason in the journal. Re-run `sudo ./install.sh`.

## Files

Install directory layout: `install.sh` and `run.sh` sit at the top (the two entry points), `scripts/` holds the rest of what runs, `conf/` holds configuration. Relative paths in `space-heater.conf` (`FAH_CONFIG`, `HOLD_FILE`, the hooks) resolve against the install directory, the parent of both, so write `conf/config.xml` and `scripts/cpu_setup.sh`. FAHClient's `--chdir` (logs and work data) defaults to the install directory.

| File | Purpose |
|------|---------|
| `conf/space-heater.conf.template` | Config template. Copy to `conf/space-heater.conf` (yours, gitignored). |
| `conf/config.xml.template` | Optional FAHClient v7 GPU-only config (`docs/FAH_CONFIG.md`). |
| `conf/space-heater.service.template` | Unit template; `install.sh` fills in this path. |
| `run.sh` | systemd entry point: runs `scripts/startup.sh`, then `scripts/shutdown_timer.sh`. Takes `--check`. |
| `scripts/startup.sh`, `scripts/shutdown_timer.sh` | Boot sequence above. Both take `--check`; the timer also takes `SECONDS`. |
| `scripts/shutdown_now.sh` | End the run early (see "Ending early" below). |
| `scripts/cpu_setup.sh` | Default CPU hook: `performance` governor via sysfs. |
| `scripts/gpu_setup.sh` | Default GPU hook: a no-op with `nvidia-settings` examples. |
| `install.sh` | Secure the directory, install and enable the unit (`--uninstall` removes it). |
| `scripts/common.sh` | Helpers shared with the controller scripts (`log`, `die`, `require_cmds`, …); sourced only (running it exits 2). |
| `scripts/lib.sh` | Host helpers (`load_conf`, `timer_pid`); sourced only (running it exits 2). |

## 1. Prerequisites

- Debian with systemd, and `sudo` for `install.sh` and `systemctl`.
- `FAHClient` (the `.deb` from foldingathome.org; not in Debian's repos), configured once so a `config.xml` exists. It must be readable by the owner of this directory, who is who FAHClient runs as.
- Anything your own hooks need. The scripts and shipped hooks need only stock Debian.

`./run.sh --check` lists every missing binary at once, with its package.

## 2. Copy to the host

```bash
rsync -a --mkpath deploy/ USER@HOST:space-heater-deploy/    # lands in ~USER
```

Or run `scripts/dist.sh --conf FILE --fah-config FILE` on the controller (`--minimal` if both files are already on the host), copy `space-heater.tar.gz` over, and `tar -xzf` it as the operator (not root). The tarball holds this directory's files under a single `space-heater-deploy/` directory, with no `deploy/` level. `dist.sh` ships the two config files you name (mode 600; keep the tarball private) and ships neither with `--minimal`. `rsync` copies whatever is in `deploy/`. The repo's `docs/` aren't included.

Work in this directory as its owner; use `sudo` only for `install.sh` and `systemctl`. If you move the directory, re-run `install.sh` (it bakes in the path).

## 3. Configure

```bash
cd ~/space-heater-deploy
cp conf/space-heater.conf.template conf/space-heater.conf
$EDITOR conf/space-heater.conf
./run.sh --check          # optional, no side effects; install.sh runs it too
```

FAHClient runs as the owner of `install.sh` and never as root; if `install.sh` is root-owned the check fails. Install the directory as the user who should run FAH.

The file is shell `KEY=value`. Required: `FAH_CONFIG` (FAH's `config.xml`; relative paths resolve against the install directory, e.g. `conf/config.xml`) and `RUN_SECONDS`. The template documents every key; unknown keys and bad values are rejected, all problems listed. Common options:

| Key | Default | Notes |
|-----|---------|-------|
| `FAH_ARGS` | empty | Extra FAHClient options, e.g. `--gpu=true`. No `--config`. |
| `STARTUP_DELAY` | `20` | Seconds before touching hardware (nvidia-settings can hang if run too early). |
| `SEND_FINISH_AT` | `start` | Tell FAH to finish at the `start` or `end` of the window. |
| `FINISH_GRACE` | `0` | After the window, wait up to this many seconds for the core to exit (needs finish sent). See the sequence below. |
| `PAUSE_GRACE` | `0` (template: `60`) | After the window, pause FAH and wait up to this many seconds for the folding core to exit before power-off. Bounded; power-off follows regardless. `startup.sh` sends an unpause on the next boot. Skipped while a hold is active. |
| `HOLD_FILE` | `fah.hold` | Cancels startup and shutdown while it exists. Relative to this directory. |
| `CHECK_SSH_HOLD`, `CHECK_SCREEN_HOLD` | `1` | `0` stops a non-root SSH session / a `screen` or `tmux` server holding off power-off. |
| `POWEROFF_CMD` | `systemctl poweroff` | Whitespace-split, not run through a shell; must be on `PATH`. |
| `CPU_SETUP_SCRIPT`, `GPU_SETUP_SCRIPT` | unset (template: the shipped scripts) | Setup hooks, below. |

### CPU and GPU setup hooks

Each hook is an executable run as root with no arguments, after `STARTUP_DELAY` and before FAH starts, CPU first. A non-zero exit aborts startup. Hooks must be quick and idempotent, and only root or this directory's owner may be able to modify them (`install.sh` checks). Relative paths resolve against the install directory (the template uses `scripts/cpu_setup.sh`). The template enables the shipped scripts; edit `scripts/gpu_setup.sh` for your hardware, point a key at your own script, or comment it out to skip. Details: `docs/CPU_SETUP.md`, `docs/GPU_SETUP.md`. Example GPU hook body:

```bash
#!/bin/bash
set -euo pipefail
export DISPLAY=:0                                  # nvidia-settings needs an X server
nvidia-settings -a "[gpu:0]/GPUFanControlState=1" -a "[fan:0]/GPUTargetFanSpeed=95"
```

## 4. Dry run first

Power-off is the one irreversible step. In `space-heater.conf` set `POWEROFF_CMD="/bin/echo would-poweroff"` and `RUN_SECONDS=60`, install and start (step 5), and watch the journal. It should end with `Executing shutdown: /bin/echo would-poweroff`. Then restore your values.

## 5. Install and start

```bash
sudo ./install.sh                    # secure, check, write /etc/systemd/system/space-heater.service, enable for boot
sudo systemctl start space-heater    # optional: run now instead of waiting for a boot
journalctl -u space-heater -f
```

`install.sh` enables the unit but doesn't start it, and writes nothing if the check fails. Re-running it is safe and repairs drift (for example after `rsync`).

### What `install.sh` does to permissions

Everything here runs as root at boot, so whoever can edit these files or swap the directory gets root at the next boot. The trusted owner is whoever owns this directory, plus root. `install.sh` never changes ownership and assumes no particular user. It checks, then sets modes only: the install directory, `scripts/`, `conf/`, `*.sh` and other executables to `755`, `config.xml`, `space-heater.conf` and their `.template` files to `600` (a passkey may live there), other files directly in those three directories to `644`. Other subdirectories (such as FAH's data directory) are left alone; symlinks are warned about, not followed.

It refuses, changing nothing (exit 1), if:
- a file in the install directory, `scripts/` or `conf/` (or one of those directories) is owned by anyone but root or the directory's owner (it lists them: `chown` them or re-copy as the owner);
- a parent directory is owned by someone else, or group/world-writable without the sticky bit (a normal home directory is fine);
- a hook, or a directory above it, outside this directory is owned by someone else or group/world-writable.

It then replaces any existing install: after the check passes it stops, disables and removes a previous `space-heater.service` and its stale enablement links, so reinstalling or moving never leaves two. It names the old directory if different (not deleted), leaves unit drop-ins with a warning, and stops the old FAHClient with the old service. A failed check leaves the existing install untouched. It considers only `space-heater.service`.

Trade-off: the owner of the directory runs FAHClient and can also edit what runs as root. That is inherent to a user-directory install, and the owner already has `sudo`. There is no way to run FAHClient as a different, less-privileged account in this layout.

Non-root `install.sh --no-systemctl` skips the ownership step; it exists for testing.

## Operating

| To | Run |
|----|-----|
| Watch it | `journalctl -u space-heater -f` |
| Cancel the pending power-off | `sudo systemctl stop space-heater` (also stops FAHClient), or create the hold file |
| End the run early | `exec sudo scripts/shutdown_now.sh` (see "Ending early") |
| Keep the host up | `touch ~/space-heater-deploy/fah.hold`, a non-root SSH session, or a `screen`/`tmux` server |
| Skip folding at boot | Create the hold file; the service fails with "Found hold file". Remove it and `sudo systemctl start space-heater` to run |
| Stop starting at boot | `sudo systemctl disable space-heater` |
| Change config | Edit `conf/space-heater.conf`; applies at the next start (`./run.sh --check` first) |
| Uninstall | `sudo ./install.sh --uninstall` |

You can edit the config and toggle the hold file without `sudo`.

### Shutdown sequence, grace periods and holds

`shutdown_timer.sh` runs these steps in order:

1. Sleep `RUN_SECONDS`. (With `SEND_FINISH_AT=start`, FAH was told to finish before this sleep.)
2. With `SEND_FINISH_AT=end`, tell FAH to finish now.
3. **`FINISH_GRACE`** (default `0`): wait up to this many seconds for the folding core to exit, polling every 10s. It only helps when finish was sent and the current unit is nearly done. On expiry it warns and continues.
4. **Holds** (below): any one cancels the shutdown.
5. **`PAUSE_GRACE`** (default `0`, template `60`): send pause, then wait up to this many seconds for the core to exit, polling every 2s. A CPU core may write a checkpoint; a GPU core resumes from its last one. It does not let the unit finish. On expiry it warns and continues. Skipped if no core is running. Holds are re-checked after the wait.
6. Run `POWEROFF_CMD`.

Both waits end early when the core exits and are bounded, so power-off is delayed by at most `FINISH_GRACE + PAUSE_GRACE` past `RUN_SECONDS`. Holds are checked at step 4 and, when `PAUSE_GRACE` is set, once more right after the pause wait (a hold that appears then cancels the power-off); they are not polled continuously. `startup.sh` unpauses FAH on every boot.

### Ending early

`exec sudo scripts/shutdown_now.sh [-y] [--wait SECONDS]` (from the install directory) ends the run before the window is over. It does not power anything off and does not skip any step: it only ends the timer's `RUN_SECONDS` sleep (SIGUSR1), and `shutdown_timer.sh` then runs its normal sequence: finish (`SEND_FINISH_AT=end`), `FINISH_GRACE`, the hold checks, `PAUSE_GRACE`, `POWEROFF_CMD`.

Your own SSH session is one of those holds: if it were still open when the sleep ends, the shutdown would be cancelled and FAH stopped. So the script forks a detached watcher and returns immediately; the watcher polls once a second until no non-root SSH session is left, then signals the timer. Ending your session is up to you:

- `exec sudo scripts/shutdown_now.sh` replaces your login shell with the command, so the SSH session closes as soon as it returns. Otherwise run it and type `exit`.
- It warns that the SSH session must end and asks `Continue? [y/N]` first (default no; the answer is read from stdin, so `echo y | ...` works, and a closed stdin counts as no). `-y` skips the question.
- `--wait` (default 120, max 3600) is how long the watcher waits for the sessions to end. If one is still open then, it gives up, logs that to the journal (tag `space-heater`), and the timer carries on as if nothing happened.
- The watcher's own output goes nowhere (it must not keep your session's terminal open); progress is in `journalctl -u space-heater`.
- Holds it cannot clear are refused up front (exit 1): the hold file, and a screen/tmux server. Note that a tmux session you are working in over SSH counts, and it outlives your logout.
- It finds the timer through `/run/space-heater-timer.pid`, which the timer writes while it runs and removes on exit; a PID that is not the timer is rejected. With no running timer (a held host, a failed start, or power-off already under way) it exits 1. A signal that arrives after the sleep is over is ignored.

Holds on this host (a hold keeps the host *up*; it never keeps FAH folding):

| Hold | When checked | Effect |
|------|--------------|--------|
| `HOLD_FILE` exists (default `fah.hold`, in the install directory) | at boot (`startup.sh`) and at step 4 | At boot: FAH is not started, the service fails (exit 1), and no shutdown timer runs, so the host stays up. At step 4: shutdown is cancelled, exit 0. |
| Non-root SSH session (`CHECK_SSH_HOLD=1`) | step 4 | Shutdown cancelled, exit 0. Matches `sshd:` processes of users other than root. |
| `screen`/`tmux` server (`CHECK_SCREEN_HOLD=1`) | step 4 | Shutdown cancelled, exit 0. |
| `systemctl stop space-heater` (or SIGTERM/SIGINT to the timer) | any time | Pending shutdown cancelled, exit 0. |

When the timer exits for any reason other than power-off, the service ends and systemd stops the rest of the service, FAHClient included (`systemd` default behavior; not exercised by the test suite). So a held host stays on but stops folding at the end of the window. Nothing powers it off later: remove the hold and shut it down yourself, or `sudo systemctl restart space-heater` to start a fresh window.

## Troubleshooting

| Symptom | Check |
|---------|-------|
| `install.sh` or the service fails at the check | The message lists every problem: bad key, missing binary (with its package), ownership, `install.sh` owned by root. |
| "must be owned by root or by the owner of ..." / "files are owned by neither root nor the owner" | `chown` the file(s) to the directory's owner (`install.sh` never does), then `sudo ./install.sh` to fix modes. |
| "cannot secure ... parent directories" | A parent directory is owned by another user or group/world-writable. Fix it or move this directory. |
| "CPU_SETUP_SCRIPT/GPU_SETUP_SCRIPT runs as root but ..." | The hook or a directory above it is owned by another user or writable by others. Fix that or move the hook here. |
| "... is not an executable file" | The hook path is wrong (relative to this directory) or lacks `chmod +x`. |
| "install directory ... must be absolute" | The path has spaces or special characters; move the directory. |
| "install.sh is owned by root, but FAHClient cannot run as root" | Re-copy the directory as the user who should run FAH (not as root). |
| "FAH_USER was removed" / "CPU_GOVERNOR was removed" | Delete those lines; use `CPU_SETUP_SCRIPT` for the governor. |
| "CPU setup hook failed" / "GPU setup hook failed" | Run the hook by hand as root. FAH deliberately doesn't start after a failed hook. |
| FAH doesn't start | `FAHClient` must be on root's `PATH` and `config.xml` readable by the owner of `install.sh`; see FAH's own log beside `config.xml`. "exited right after launch" means it died within 3 seconds. |
| Host never powers off | A hold (`fah.hold`, non-root SSH session, `screen`/`tmux`); the journal names it. Or `POWEROFF_CMD` is still the dry-run stub. |
| Host powered off too early | `RUN_SECONDS` is the window; power-off follows it after at most `FINISH_GRACE + PAUSE_GRACE`. Raise `RUN_SECONDS`, or use `SEND_FINISH_AT="end"` with `FINISH_GRACE` to let a nearly done unit complete. |
| After moving to the `scripts/` + `conf/` layout, "config file not found" or a hook/`FAH_CONFIG` "not an executable/readable file" | Move `space-heater.conf` and `config.xml` into `conf/`, set `FAH_CONFIG="conf/config.xml"`, `CPU_SETUP_SCRIPT="scripts/cpu_setup.sh"` and `GPU_SETUP_SCRIPT="scripts/gpu_setup.sh"` (relative paths resolve against the install directory), then re-run `sudo ./install.sh` so the unit points at `run.sh` in the install directory. |
| FAH starts twice | Something else also launches it (rc.local, `@reboot` cron, FAH's packaged service). `install.sh` only manages `space-heater.service`; disable the other yourself. |

Full config reference: `docs/CONFIG.md` in the project repository.

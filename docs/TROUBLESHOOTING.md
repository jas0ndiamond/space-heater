# Troubleshooting

| Symptom | Check |
|---------|-------|
| `wake.sh` exits 2 | Config or argument problem. The message says which: file missing, a directory, unreadable, empty, not a JSON object, or a bad/unknown key (all problems listed). Run `scripts/wake.sh --check [CONFIG]`. |
| `wake.sh` exits 3 | Missing binary; the message lists each with its apt package. |
| `wake.sh` exits 1 immediately | `wake.hold` exists in the project dir. |
| WoL sent, no ping reply | Wake-on-LAN setup: BIOS (WoL, PCIe wake, ErP off), `ethtool`, persistence, network path. See [SETUP.md](SETUP.md#wake-on-lan-doesnt-wake-the-host). Otherwise raise `startup_timeout`. |
| Ping OK, SSH check fails | `ssh_port` wrong, or sshd not up yet; raise `wake_delay`. |
| Nothing in the log | Look in `log_dir` (default `log/`), and in `log/space-heater.log` in the project if the config failed to load (that error is logged there). `cronjob.sh` needs `ts` (moreutils), `flock`, and its one argument, the config file. |
| Log says "previous space-heater run still active; skipping" | An earlier `cronjob.sh` run with the same config is still running (`flock` on that config's `<log_dir>/.cronjob-<id>.lock`). Other configs are not affected. |
| `cronjob.sh` exits 2 "does not exist" | The path in the crontab line is wrong, or relative (cron runs from your home directory). Use an absolute path. |
| `space-heater.service` fails at start | `journalctl -u space-heater`. The `ExecStartPre` check prints config/dependency/ownership problems; boot never repairs them, so fix and re-run `sudo ./install.sh` if modes drifted. |
| "must be owned by root or by the owner of ..." | `chown` the file to the directory's owner (`install.sh` never changes ownership), then run `sudo deploy/install.sh` to fix modes. |
| `install.sh`: "files are owned by neither root nor the owner" | `chown` the listed files to the directory's owner, or re-copy them as that user. |
| `install.sh`: "cannot secure ... parent directories" | A parent directory is owned by another user or group/world-writable. Fix it or move the directory somewhere only you (or root) can write. |
| Service fails with "Found hold file" | `deploy/fah.hold` (or your `HOLD_FILE`) exists. Remove it and start the service. |
| "FAH_CONFIG is not readable by the FAH user" / "--chdir is not writable by the FAH user" | `FAHClient` runs as the owner of `install.sh`, not root, so root being able to read the file is not enough. Fix ownership or modes (`install.sh` never changes ownership), or use `--chdir=` in `FAH_ARGS` to point at a directory that user can write. |
| `nvidia-settings` fails with "Authorization required…" or "Invalid MIT-MAGIC-COOKIE-1 key" | Root has no X credentials under systemd. See [GPU_SETUP.md](GPU_SETUP.md#nvidia-settings-fails-with-an-authorization-error). |
| FAH does not start | `FAHClient` must be on root's `PATH`; `FAH_CONFIG` must be readable by the owner of `install.sh` (the user FAHClient runs as); look in FAH's own log under the config dir. |
| "CPU setup hook failed" / "GPU setup hook failed" | Run that hook by hand as root; FAH is intentionally not started after a failed hook. See [CPU_SETUP.md](CPU_SETUP.md), [GPU_SETUP.md](GPU_SETUP.md). |
| `cpu_setup.sh`: "performance is not available for ..." / "cannot write ..." | The cpufreq driver does not offer `performance` for that CPU, or sysfs is read-only. Check `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors`, or comment out `CPU_SETUP_SCRIPT` to skip governor setup. |
| "CPU_SETUP_SCRIPT is not an executable file" (or `GPU_`) | Wrong path (relative paths resolve against `deploy/`) or missing `chmod +x`. |
| `install.sh`: "CPU_SETUP_SCRIPT/GPU_SETUP_SCRIPT runs as root but ..." | The hook or a directory above it is owned by another user or writable by group/others. Fix that or move the hook into `deploy/`. |
| "install.sh is owned by root, but FAHClient cannot run as root" | FAHClient runs as the owner of `install.sh`. Re-copy the directory as the user who should run FAH. |
| "FAH_USER was removed" / "CPU_GOVERNOR was removed" | Delete those lines from `space-heater.conf`; governor selection now belongs in a `CPU_SETUP_SCRIPT` hook. |
| `shutdown_now.sh`: "cannot clear: ..." | A hold file or a screen/tmux server (including the tmux you are logged in through) would cancel the shutdown anyway. Remove it, then run it again. |
| `shutdown_now.sh` ran but the host stayed up | The watcher waits `--wait` seconds (default 120) for every non-root SSH session to end, then gives up; see `journalctl -t space-heater`. Log out (use `exec sudo ...`) and retry. |
| `shutdown_now.sh`: "no running shutdown timer" | The timer only exists while it waits: the host is held, startup failed, or power-off is already under way. Use `sudo systemctl poweroff`. |
| Host never powers off | A hold: `fah.hold`, a non-root SSH session, or `screen`/`tmux`. The journal says which. Or `POWEROFF_CMD` is a stub. |
| GPU idle after boot; log says "could not send unpause" | The slot was left paused (finished unit or `PAUSE_GRACE`) and the client was not reachable. Run `FAHClient --send-unpause` as the install owner. |
| Host powered off too early | Power-off comes `RUN_SECONDS` after start, plus at most `FINISH_GRACE + PAUSE_GRACE`. Raise `RUN_SECONDS`, or use `SEND_FINISH_AT=end` with `FINISH_GRACE` so a nearly done unit can complete. |
| FAH starts twice | Something other than `space-heater.service` also launches it (rc.local, an `@reboot` cron entry, FAH's own packaged service, an unrelated unit). `install.sh` only manages `space-heater.service`; find and disable the other one yourself. |
| Reinstalling stopped my running service | By design: `install.sh` stops and removes the previous `space-heater.service` (and its FAHClient) before writing the new one, and leaves the new one enabled but not started. `sudo systemctl start space-heater` to run it. |

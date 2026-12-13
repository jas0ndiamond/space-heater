# Configuration reference

Two files, because the two halves run in different places:

| File | Runs on | Format | Template |
|------|---------|--------|----------|
| `conf/config.json` | controller (wakes the host) | JSON, read with `jq` | `conf/config.json.template` |
| `deploy/conf/space-heater.conf` | remote FAH host (boot) | shell `KEY=value`, no `jq` needed | `deploy/conf/space-heater.conf.template` |

Site-specific files are gitignored: everything in `conf/` (including `conf/fah/`) except `*.template`, and `deploy/conf/space-heater.conf`.
Unknown keys, missing required keys and out-of-range values are rejected, with every
problem listed at once. Paths *inside* a config (e.g. `hold_file`, `FAH_CONFIG`) resolve
against the project dir (controller: `hold_file`, `log_dir`) or the install directory, the one holding `scripts/` and `conf/` (host: `FAH_CONFIG`, `HOLD_FILE`, hooks, e.g. `conf/config.xml`, `scripts/cpu_setup.sh`), never the cwd;
the only cwd-relative path is the `CONFIG_FILE` argument to `wake.sh`.

Controller config selection, first match wins: the `CONFIG_FILE` argument to `wake.sh`,
then the `SPACE_HEATER_CONFIG` environment variable, then `conf/config.json`. The file name
is free (`conf/steamtendo.conf` works); it only has to be a JSON object. `cronjob.sh`
requires its config as the one argument (no default, no environment variable), so each crontab
line names its own. Host config override: `SPACE_HEATER_CONF`.
A missing, unreadable, empty, non-file or non-JSON-object config exits 2 with a one-line reason.

## Controller: `conf/config.json`

| Key | Required | Default | Meaning |
|-----|----------|---------|---------|
| `hostname` | yes | | DNS name or IP of the FAH host. |
| `host_mac` | yes | | MAC for Wake-on-LAN (`aa:bb:cc:dd:ee:ff`). |
| `startup_timeout` | yes | | Seconds to keep pinging after `wake_delay` before giving up (1..3600). |
| `wake_delay` | no | `60` | Seconds to wait after the WoL packet before pinging. |
| `ping_interval` | no | `10` | Seconds between ping attempts. |
| `ping_timeout` | no | `5` | Per-ping and SSH-port-check timeout. |
| `ssh_port` | no | `22` | Port checked once the host answers ping. |
| `hold_file` | no | `wake.hold` | If this file exists, `wake.sh` does nothing and exits 1. Relative to the project dir. |
| `log_dir` | no | `log` | Where `cronjob.sh` writes `space-heater.log` and its lock file. Created automatically. Not used by `wake.sh` directly. |

`hold_file` and `log_dir` resolve against the project dir regardless of where the config file lives.

Exit codes (`wake.sh`): 0 up; 1 held or host unreachable; 2 bad config; 3 missing dependency.

## Remote host: `deploy/conf/space-heater.conf`

FAHClient runs as the owner of `install.sh` (never root, not configurable), and CPU tuning (governor selection) belongs in a `CPU_SETUP_SCRIPT` hook; the old `FAH_USER` and `CPU_GOVERNOR` keys were removed and are rejected with a message saying so.

The file is sourced as shell by root. When run as root the scripts refuse it unless
it is owned by root or by the install directory's owner and not group/world-writable; `sudo ./install.sh`
fixes the modes and verifies ownership of the rest of the directory without changing it, see
`deploy/README.md`.

| Key | Required | Default | Meaning |
|-----|----------|---------|---------|
| `FAH_CONFIG` | yes | | FAH `config.xml` (a GPU-only template is in [FAH_CONFIG.md](FAH_CONFIG.md)). Relative to the install directory (e.g. `conf/config.xml`). Passed as `--config=`; `--chdir=` defaults to the install directory. Checked as the FAH user (the owner of `install.sh`), not root: the file must be readable by it, and the `--chdir` directory must exist and be writable and searchable by it (FAH puts its log and work files there). A config file the FAH user cannot write only warns. |
| `RUN_SECONDS` | yes | | Seconds from start to the shutdown check (1..604800). |
| `FAH_ARGS` | no | empty | Extra FAHClient options, whitespace separated, no quoting or globbing. `--config` is rejected (use `FAH_CONFIG`); a `--chdir=` here overrides the default. |
| `STARTUP_DELAY` | no | `20` | Seconds to wait before hardware setup (nvidia-settings can hang if run too early). |
| `CPU_SETUP_SCRIPT` | no | unset (the template sets `cpu_setup.sh`) | Governor selection and other CPU tuning; `cpu_setup.sh` ships and sets `performance`. Runs as root before the GPU hook; non-zero exit aborts startup. See [CPU_SETUP.md](CPU_SETUP.md). |
| `GPU_SETUP_SCRIPT` | no | unset (the template sets `gpu_setup.sh`) | Fan speed, perf profile and other GPU tuning; `gpu_setup.sh` ships as a no-op for you to edit. Same hook contract as the CPU hook. See [GPU_SETUP.md](GPU_SETUP.md). |
| `SEND_FINISH_AT` | no | `start` | `start`: tell FAH to finish immediately. `end`: after `RUN_SECONDS`. |
| `FINISH_GRACE` | no | `0` | After the window, wait up to this many seconds for the folding core to exit before power-off (0..86400). Only useful once finish was sent and the unit is nearly done; on expiry it continues. |
| `PAUSE_GRACE` | no | `0` (template: `60`) | After the window and `FINISH_GRACE`, send `--send-pause` and wait up to this many seconds for the folding core to exit, then power off regardless (0..3600; `0` disables). A CPU core may write a checkpoint on pause; a GPU core resumes from its last one. Not done while a hold is active. `startup.sh` always sends an unpause after starting FAH. |
| `HOLD_FILE` | no | `fah.hold` | Shutdown (and startup) is cancelled while it exists. Relative to `deploy/`. |
| `CHECK_SSH_HOLD` | no | `1` | Cancel shutdown while a non-root SSH session exists. |
| `CHECK_SCREEN_HOLD` | no | `1` | Cancel shutdown while a `screen`/`tmux` server exists. |
| `POWEROFF_CMD` | no | `systemctl poweroff` | Command run to power off. Split on whitespace, not run through a shell. Must exist on `PATH`. |

## Holds

A hold stops the machine from being woken or powered off. All of them are listed here.

| Where | Hold | Config | Effect |
|-------|------|--------|--------|
| Controller | Hold file exists (default `wake.hold`, project dir) | `hold_file` | `wake.sh` sends nothing and exits 1. A host that is already up is left alone. |
| Controller | Another `cronjob.sh` run with the same config still holds its lock (`<log_dir>/.cronjob-<id>.lock`; one lock per config file) | none | That run is skipped, logged, and exits 1. Not configurable; it prevents overlap rather than holding on purpose. |
| FAH host | Hold file exists at boot (default `fah.hold`, `deploy/`) | `HOLD_FILE` | `startup.sh` exits 1, FAH is not started, no timer runs, the host stays up. |
| FAH host | Hold file exists at the end of the window | `HOLD_FILE` | Shutdown cancelled, exit 0. |
| FAH host | Non-root SSH session at the end of the window | `CHECK_SSH_HOLD` | Shutdown cancelled, exit 0. |
| FAH host | `screen`/`tmux` server at the end of the window | `CHECK_SCREEN_HOLD` | Shutdown cancelled, exit 0. |
| FAH host | `systemctl stop space-heater` | none | Pending shutdown cancelled, exit 0. |

The controller and host holds are independent: the controller cannot see host holds, and a host hold does not stop tomorrow's wake. Host holds are checked at the end of the window and again after the `PAUSE_GRACE` wait, not continuously. A cancelled shutdown ends the service, which also stops FAHClient, so the host stays up but stops folding; see `deploy/README.md`.

A hold cancels the shutdown but is not an error: the timer exits 0 and the host stays up. A hold file at start is an error: `startup.sh` exits 1.

Exit codes (`run.sh`, `startup.sh`, `shutdown_timer.sh`, `install.sh`): 0 ok; 1 runtime failure (including a hold at startup, or a refusal by `install.sh`); 2 bad configuration or arguments; 3 missing dependency.

# Space Heater

Wake a Folding@home (FAH) workstation with Wake-on-LAN before your morning meetings, let it fold for a set window, and have it power itself off afterwards.

## How it works

- **Controller** (any always-on Linux box, run from cron): `wake.sh` sends a Wake-on-LAN packet, then verifies the host answers ping and its SSH port.
- **FAH host** (starts at boot via systemd): `deploy/` runs optional CPU and GPU hooks, starts `FAHClient` (as the owner of `install.sh`, never root), then powers the host off after `RUN_SECONDS` unless a hold is in place (hold file, non-root SSH session, screen/tmux).

Two config files hold every tunable: a JSON file per target host on the controller (`conf/`) and `deploy/conf/space-heater.conf` on the FAH host. See [docs/CONFIG.md](docs/CONFIG.md).

## Purpose

This project heats a small room for a fixed period using GPU waste heat. The folding is a benefit to FAH's projects, not the goal: it is not a dedicated, tuned FAH instance. **GPU utilization matters more than folding efficiency**, so the design avoids agonizing over lost partial work:

- A unit interrupted at shutdown resumes from its last checkpoint the next boot, and the project accepts losing the progress since that checkpoint. Units routinely span several daily windows and multi-day gaps.
- Shutdown pauses FAH and waits a bounded time (`PAUSE_GRACE`) for the core to exit, then powers off regardless. It does not wait for checkpoints or unit completion, and nothing parses FAH's log.
- Startup unpauses FAH, so a slot left paused by an earlier run does not leave the GPU idle.
- FAH discards a unit that passes its deadline (days to weeks, per project; from FAH's FAQ and not verified here) and fetches a new one. For this use that is acceptable.

## Layout

```
conf/
  config.json.template        controller config template (committed)
  fah/config.xml.template     FAH config: one GPU, full power, no CPU, placeholder identity (copy to config.xml; gitignored)
  config.json                 default controller config for wake.sh (gitignored)
  <anything>.conf / .json     other per-host configs, passed to wake.sh (gitignored)
lib/common.sh                 controller helpers: config loading (sourced only; uses deploy/scripts/common.sh)
scripts/wake.sh [--check] [CONFIG]
                              wake the host and verify it is up
scripts/dist.sh [OUTPUT]      build space-heater.tar.gz: deploy/ files + --conf/--fah-config (or --minimal)
cronjob.sh CONFIG_FILE        cron wrapper: per-config lock + timestamped, tagged log
deploy/                       copy this directory to the FAH host (the install directory)
  install.sh                  secure the dir, replace any existing unit, enable it (--uninstall)
  run.sh [--check]            systemd entry point
  scripts/                    the rest of what runs
    common.sh                 helpers shared by controller and host: log, die, require_cmds, resolve_path, log_line (sourced only)
    lib.sh                    host helpers: load_conf, timer_pid (sourced only)
    startup.sh [--check]      CPU hook, GPU hook, start FAHClient, unpause
    shutdown_timer.sh [--check] [SECONDS]
                              finish, wait, holds, pause, power off
    shutdown_now.sh [-y] [--wait N]
                              end the run early: ends the timer's sleep once your SSH session is gone
    cpu_setup.sh              default CPU hook: performance governor
    gpu_setup.sh              default GPU hook: no-op, nvidia-settings examples in comments
  conf/                       configuration
    space-heater.conf.template  host config template
    space-heater.conf         host config (gitignored)
    config.xml.template       FAHClient v7 config: GPU slots only (copy to conf/config.xml, gitignored)
    space-heater.service.template
  README.md                   host setup and operation
docs/                         SETUP, CONFIG, DEPLOY, CPU_SETUP, GPU_SETUP, FAH_CONFIG, TROUBLESHOOTING, TODO
tests/run_tests.sh            stub-based test suite
```

Scripts find their own files relative to themselves, so the directories can live anywhere and run from any cwd (symlinks are followed). `lib/common.sh`, `deploy/scripts/lib.sh` and `deploy/scripts/common.sh` are libraries: running one directly exits 2.

## Prerequisites

- **Controller:** `apt-get install jq wakeonlan moreutils netcat-openbsd`. `ping`, `flock` and `realpath` ship with Debian.
- **FAH host:** `FAHClient` (the `.deb` from foldingathome.org, not in Debian's repos). Everything else is stock Debian, including the shipped hooks.

`wake.sh`, `run.sh`, `startup.sh` and `shutdown_timer.sh` take `--check`: it lists every missing binary with its apt package and validates the config, with no side effects. (`install.sh` runs `run.sh --check` itself.)

## Quick start

1. Controller: [docs/SETUP.md](docs/SETUP.md). It also covers Wake-on-LAN troubleshooting (BIOS, NIC flags).
2. FAH host: [docs/DEPLOY.md](docs/DEPLOY.md).

Known gaps and unverified behavior: [docs/TODO.md](docs/TODO.md).

## Usage

```bash
scripts/wake.sh --check          # deps + config only
scripts/wake.sh                  # uses conf/config.json
scripts/wake.sh conf/steamtendo.conf   # explicit config file (relative to the cwd)
```

`wake.sh` exits 0 (host up, SSH open), 1 (hold file, or host unreachable), 2 (bad config or arguments; one-line reason), 3 (missing dependency).

`cronjob.sh CONFIG_FILE` takes exactly one argument, so each crontab line names its host's config (use an absolute path; cron runs from your home directory). It runs `wake.sh` with that config under a per-config `flock`, appending output to `<log_dir>/space-heater.log` as `[date time] [config-name] text`, with a "starting" line and a "finished (exit N)" line around each run. Failures before `wake.sh` starts (missing dependency, bad config) are logged too, to `log/space-heater.log` in the project until the configured `log_dir` is known.

## Behaviour

- `wake.sh` exits non-zero if the host doesn't answer ping or SSH; `startup_timeout` is how long it keeps pinging after `wake_delay`.
- Shutdown sequence on the host: sleep `RUN_SECONDS`, optionally wait `FINISH_GRACE` for the core, check holds, pause FAH and wait up to `PAUSE_GRACE` for the core to exit (holds are checked again after that wait), then `POWEROFF_CMD`. Startup sends an unpause on every boot. Details: [deploy/README.md](deploy/README.md).
- Holds: `wake.hold` (controller) and `deploy/fah.hold` (host), both configurable, plus a non-root SSH session or a `screen`/`tmux` server on the host. A host hold cancels the power-off and exits 0; the host stays up but stops folding, and nothing powers it off later. Full inventory: [docs/CONFIG.md](docs/CONFIG.md#holds).
- Power-off is `POWEROFF_CMD` (default `systemctl poweroff`).
- Governor and GPU settings come from hooks (`CPU_SETUP_SCRIPT`, `GPU_SETUP_SCRIPT`). Shipped: `cpu_setup.sh` sets `performance` via sysfs; `gpu_setup.sh` is a no-op with `nvidia-settings` examples.
- `install.sh` replaces any existing `space-heater.service` instead of leaving two. The unit is rendered from a template because systemd needs an absolute path in `ExecStart` and the install directory is wherever you put it.
- Bad config fails loudly before anything happens, listing every problem.

## Limitations

- WoL uses `wakeonlan`'s defaults (limited broadcast, UDP port 9); there is no config key for a subnet broadcast address or port.
- One host per config file; use several `wake.sh` calls for several hosts.
- The systemd unit, real WoL and real power-off haven't been exercised on actual hardware. Dry-run first with `POWEROFF_CMD="/bin/echo would-poweroff"` ([docs/DEPLOY.md](docs/DEPLOY.md)).

## Release tarball

```bash
scripts/dist.sh --conf deploy/conf/space-heater.conf --fah-config ~/fah/config.xml   # writes ./space-heater.tar.gz
scripts/dist.sh --minimal                                                       # scripts only; configs already on the host
tar -xzf space-heater.tar.gz     # on the FAH host, as the user who should own the install (not root): ~/space-heater-deploy
```

The tarball holds the files of `deploy/` directly under a top-level `space-heater-deploy/`, with no `deploy/` level. You choose the configs it ships:

- `--conf FILE` is shipped as `space-heater.conf`; `--fah-config FILE` is shipped at the relative path that `FAH_CONFIG` in that host config names (it must be relative and inside the install directory). Both are required, and the result is validated as the host will validate it.
- `--minimal` (or `-minimal`) waives the requirement, for when the files are already in place on the host. Any flag you still pass is shipped, but nothing is validated unless both are given.
- Nothing is picked up automatically from `deploy/`: a stray `space-heater.conf` or `config.xml` there is never shipped. `fah.hold`, editor swap files and subdirectories (FAH's work data) are left out too.
- Without `--minimal` the archive may hold your FAH passkey, so it is written with mode 600 and gitignored. Keep it private. The default output is the project root; pass a path to change it.

## Tests

```bash
tests/run_tests.sh     # requires fakeroot; WoL, ping, nc, FAHClient and power-off are all stubs
```

## License

MIT, see `LICENSE`.

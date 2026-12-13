# CPU setup hook

`deploy/scripts/cpu_setup.sh` is the default CPU hook and is enabled in the config template (`CPU_SETUP_SCRIPT="scripts/cpu_setup.sh"`). It sets the `performance` scaling governor on every CPU by writing sysfs directly, so it has no `cpupower` dependency. Comment the key out to leave the governor alone, or point it at your own script for other tuning. It works exactly like the [GPU hook](GPU_SETUP.md).

## Contract

- Executable file; relative paths resolve against `deploy/`.
- Run as **root**, with **no arguments**, after `STARTUP_DELAY` and **before** the GPU hook and before FAH starts.
- Exit 0 on success. Any non-zero exit **aborts startup**; neither the GPU hook nor FAH runs.
- Must be idempotent and finish promptly. Its output goes to the journal.
- Not set = skipped, logged as such.
- Runs as root, so only root or the owner of `deploy/` may be able to change it. `install.sh` secures a hook inside the directory and refuses one stored where someone else could edit it.
- A configured but missing or non-executable script is a config error (exit 2) at `--check` time, not at boot.

## What the shipped `cpu_setup.sh` does

- Writes `performance` to every `/sys/devices/system/cpu/cpu*/cpufreq/scaling_governor` and reads it back.
- Exits 1 (aborting startup) if a CPU does not offer `performance`, a write fails, or the value does not stick. Governor availability depends on the cpufreq driver (for example `intel_pstate` offers only `performance` and `powersave`).
- Exits 0 with a note if the host exposes no cpufreq interface at all (some VMs): there is nothing to tune.
- Not persistent: it re-applies at each boot through the service.

## Writing your own (adapt to your hardware; untested here)

```bash
#!/bin/bash
set -euo pipefail
# Needs the linux-cpupower package.
cpupower frequency-set --governor performance
```

Other options for the same job without this hook: a `tmpfiles.d` or udev rule that writes `scaling_governor`, or your distribution's power tooling. The hook is just the place that keeps the setting next to the folding window.

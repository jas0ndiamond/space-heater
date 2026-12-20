# TODO: known gaps and edge cases

Found by reading the code and docs. Fixed items are removed from the list. "Verified" means exercised by the test suite or observed. Everything touching real hardware or systemd behavior is unverified, because the suite uses stubs.

Project stance (see the [README](../README.md), "Purpose"): GPU utilization matters more than folding efficiency.

## Holds and shutdown (`deploy/scripts/shutdown_timer.sh`)

1. **Holds are one-shot.** A hold cancels the shutdown for good. If an SSH session or `tmux` server ends later, nothing powers the host off. A forgotten `tmux` server keeps it up indefinitely. *Fix:* poll the holds every N seconds and power off once they clear, with a new interval key and an optional cap on total hold time. Behavior change: a permanent hold would then never power off (`CHECK_SCREEN_HOLD=0` is the escape hatch).
2. **A hold stops folding.** The timer exits 0, the service ends, and systemd's default `KillMode` stops FAHClient with it. A held host stays on but idles. *Fix:* the polling loop in item 1 keeps FAH running while held. *Verify first:* confirm on the real host that FAHClient is gone after a cancelled shutdown.
3. **Nothing powers a held host off later.** Documented, but it is a gap in the fixed-period goal. Item 1 covers it.
4. **Hold detection is only tested with stubs.** The `ps`/`pgrep` patterns (`sshd: user@pts`, `SCREEN`, `tmux: server`) are unverified against real SSH, `screen` and `tmux` processes on Debian.
5. **The SSH hold matches any non-root `sshd:` session**, including non-interactive ones (`scp`, `rsync` deploys, `notty`). Deploying while the window closes holds the host.

## Failure paths that leave the host on

6. **Failed startup leaves the host on with no timer.** A failing CPU/GPU hook, a hold at boot, FAH exiting right after launch, or a failed `--send-finish` with `SEND_FINISH_AT=start` ends the service before the timer starts. Nothing powers the host off. *Fix (needs a decision):* power off after a delay on failure, or leave as-is so a human can look.
7. **A failing `POWEROFF_CMD` leaves the host on.** `shutdown_timer.sh` exits 1 and nothing retries.
8. **Unpause failure is only a warning** (`startup.sh`). If the slot really was left paused and the client is unreachable, the GPU idles all window. Not detectable from the script.

## FAH behavior (research, community-sourced, unverified on this host)

9. **Does a paused slot stay paused across a reboot?** Unknown for v7. `startup.sh` unpauses unconditionally. Check the journal after the first boot for "Sent unpause to FAH".
10. **`SEND_FINISH_AT=start` idles the GPU** once a unit completes: finish leaves the slot paused until shutdown. This conflicts with the GPU-utilization goal. Consider `end` or not sending finish.
11. **Is SIGTERM at power-off enough for the core to leave a resumable checkpoint?** Compare unit progress before and after a real cycle.
12. **`PAUSE_GRACE=60` is a guess.** A GPU core checkpoints at its own intervals (reportedly 1-5% of a unit), so the wait may buy little.
13. **Unit deadlines.** Units discarded past their Timeout/Expiration (days to weeks per project, from FAH's FAQ) are not verified for the projects this host receives. Multi-day gaps are expected to be fine.
14. **`<cpu v='false'/>` in `config.xml.template`** is a forum-reported setting, unconfirmed. The v8 client uses a different config format and is not covered; see "FAH v8 migration spike" below.
15. **GPU tuning.** `gpu_setup.sh` is a no-op; the `nvidia-settings` attribute names in its comments are untested.

## Controller

16. **No default `conf/config.json`.** The real config is `conf/steamtendo.conf`, so `wake.sh` without an argument exits 2 until it is renamed or `SPACE_HEATER_CONFIG` is set. `cronjob.sh` always takes an explicit config.
17. **WoL is sent even when the host is already up** (for example a held host). Harmless, but `wake.sh` never checks first.
18. **The controller cannot see host holds**, so it reports success whenever ping and the SSH port answer.
19. **Untested on hardware:** WoL, a real FAHClient start, `systemctl enable`, a real power-off, `cpu_setup.sh` on real `/sys`, and `shutdown_now.sh` (its `/run` pid file, SIGUSR1 and the detached watcher are exercised only against stubs and `fakeroot`, not a real SSH disconnect).

## Maintainability and cleanup

20. **Removed-key messages.** `FAH_USER` and `CPU_GOVERNOR` still produce "was removed" errors in code and docs. Drop both once no config still has them.
21. **Template modes aren't tracked by git.** Git records only the executable bit, so a fresh clone has the config templates at 644. `install.sh` sets 600 on the host. A copy made with `cp` from a clone is 644 until then.
22. **A built tarball is stale after any change.** `dist.sh` ships the configs you pass at build time, so rebuild it after editing either. The tarball may contain your FAH passkey; it is written with mode 600 and is gitignored.

## FAH v8 migration spike (no code until these are answered)

Context: v8 (`fah-client`) is a rewrite of the client, not an upgrade. The assessment found that startup, control, work detection and both `config.xml` templates would all change. Do this on the real host, with v7 untouched until the end, and record every answer here or in a new doc. Sources so far are forum posts, the official v8.3 guide and the `fah-client-bastet` README, so treat the details as unverified. v7 has no announced end date, so there is no deadline.

**Before installing anything.** Installing the `fah-client` package removes older clients automatically, and one forum user reported it killed a running v7 client and deleted that client's `config.xml`.
- [ ] Back up `/etc/fahclient/config.xml`, the v7 `.deb`, and `/var/lib/fahclient` (work in progress). Let any unit in progress finish first.
- [ ] If a spare machine is available, run the spike there first; installing on the production host comes last.

**Process model (decides everything else).**
- [ ] `systemctl cat fah-client`: which user does the packaged service run as, what is `ExecStart`, and is it enabled at boot? (It starts at boot on its own, so a hold file would no longer keep FAH from folding, and `startup.sh` would start a second client.)
- [ ] `fah-client --help`: which options exist (`--config`, working directory, log options)? Can it run as the install owner from `deploy/` the way `FAHClient` does today?
- [ ] Choose **A** (disable the packaged service, run `fah-client` ourselves as the install owner; keeps the ownership checks, hold behavior and stop-with-service) or **B** (use the packaged service; our unit waits for port 7396 and sends `fold`; breaks the install-owner model). Recommendation so far: A.

**Control and detection.**
- [ ] Install `python3-websocket` and run `fahctl state`, `fahctl finish`, `fahctl pause`, `fahctl fold`. Does `fahctl` report failure when the client is not listening? (It sends and disconnects; there is no acknowledgement.)
- [ ] Confirm the v7-to-v8 command mapping: `--send-finish` → `finish`, `--send-pause` → `pause`, `--send-unpause` → `fold`. Does `finish` really pause the machine afterwards, and is it cleared by `fold`?
- [ ] While folding: `ps` names of the client and core processes (the timer waits on `pgrep -x FAHCoreWrapper` today), and the shape of the `fahctl state` JSON (units, status, progress). Is parsing it needed, and would it add a `jq` dependency?
- [ ] After `pause`: how long until the core exits, and does a GPU unit resume from a checkpoint (the `PAUSE_GRACE` assumption)? Is there a `checkpoint` setting worth using?

**Configuration.**
- [ ] Set CPUs to 0 and GPU-only (via Web Control), then read the resulting `/etc/fah-client/config.xml`: what are the element names for user, team, passkey, CPUs and GPU selection? Does it survive a restart? Is there a per-GPU key on a multi-GPU host?
- [ ] Does a hand-written `config.xml` work with no account? What does `fah-client` do with an unknown or missing key?
- [ ] Decide **per-machine identity in `config.xml`, no account** (keeps `dist.sh`'s model) versus **a FAH account** (the tarball would then carry an `account-token`, a credential: needs 600 handling, rotation, and a `dist.sh` guard like the `YOUR_` check). With an account, the account's user, team and passkey apply to every machine and may silently override the file.

**Banano (if used).** Third-party, not run by FAH; I could not confirm it is still paying. A bananominer.com ID and the team number are public identifiers (they appear on the FAH stats site), so they are fine to write in docs. The passkey is the secret and never goes in them.
- [ ] Fold under the bananominer.com ID with team `234980` and a FAH passkey for that exact username. Check the first completed unit shows under the ID on the FAH stats site and that the bonus is applied (passkey set).
- [ ] If the machine is ever linked to an account, confirm the machine still reports the Banano identity.
- [ ] Short daily windows delay payouts: points count when a unit completes and uploads, which may take several days on this hardware.

**If the spike says go.** Add one `fah_ctl` layer to `lib.sh` (finish, pause, fold, "is a unit running") as the only v8-specific code, then replace both templates, the `FAH_CONFIG`/`--chdir`/`fah_argv` handling, `startup.sh`, the timer's process checks, the tests' `FAHClient` stub and the docs. Decide up front whether v7 support is kept or dropped (dropping is simpler). Rollback is the backed-up `.deb` and `config.xml`.

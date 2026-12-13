# Setup

Two machines: the **controller** (cron; wakes the host) and the **FAH host** (starts folding at boot, powers itself off).

## 1. Controller

```bash
git clone https://github.com/yourname/space-heater.git && cd space-heater
sudo apt-get install jq wakeonlan moreutils netcat-openbsd   # ping, flock, realpath ship with Debian
cp conf/config.json.template conf/config.json && $EDITOR conf/config.json
scripts/wake.sh --check                     # deps + config only, sends nothing
scripts/wake.sh                             # real run, uses conf/config.json
scripts/wake.sh conf/other-host.json        # or any config file (relative to the cwd)
```

Config keys: [CONFIG.md](CONFIG.md). Everything in `conf/` except the template is gitignored, so hostnames and MACs aren't committed.

Cron (any path works):

```cron
0 7 * * 1-5 /path/to/space-heater/cronjob.sh /path/to/space-heater/conf/steamtendo.conf
30 18 * * 6   /path/to/space-heater/cronjob.sh /path/to/space-heater/conf/other-host.conf
```

- `cronjob.sh CONFIG_FILE` takes exactly one argument, the controller config. Use an absolute path: cron's working directory is your home. Add one crontab line per host or schedule.
- Output is timestamped into `<log_dir>/space-heater.log` (default `log/`) as `[date time] [config-name] text`: a "starting" line, `wake.sh`'s output, and "finished (exit N)". Configs that share a `log_dir` share the file, and the tag tells them apart.
- Each config has its own lock, so jobs for different configs run independently; a run of the same config that is still active causes the next one to be skipped. Pre-flight failures (missing dependency, bad config) are logged too; until the config is loaded they go to `log/space-heater.log` in the project.
- `touch wake.hold` (or wherever `hold_file` points) pauses waking; delete it to resume.

## 2. FAH host

See [DEPLOY.md](DEPLOY.md): copy `deploy/` (rsync, or `scripts/dist.sh --conf FILE --fah-config FILE` and extract the tarball) into the home directory of the user who should run FAH, create `space-heater.conf` unless the tarball shipped it, then `sudo ./install.sh`.

## 3. Tests

```bash
tests/run_tests.sh      # needs fakeroot; WoL, ping, nc, FAHClient and power-off are all stubs
```

## Troubleshooting

First, read what `wake.sh` says: it separates "config problem" (exit 2), "missing binary" (exit 3), "hold file" (exit 1, immediately), "no ping reply" and "ping OK but SSH closed" (exit 1). More symptoms are in [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### Wake-on-LAN doesn't wake the host

The usual pattern: the packet leaves the controller, but the target ignores it because its NIC has no standby power or WoL is switched off in firmware or in the OS. Work through these in order. Menu names vary by vendor and BIOS version; use them as search terms. None of this was verified against your specific hardware.

**1. Make sure you have the right MAC and a real wired NIC.**
On the target: `ip -br link` or `cat /sys/class/net/IFACE/address`. Use the physical NIC's MAC, not a bridge, VLAN, VPN or Docker interface. WoL on Wi-Fi, USB or dock adapters is generally unsupported.

**2. Power the target off the way the scripts do.**
WoL from a cold "soft off" (S5) is what this project needs. Test with `sudo systemctl poweroff`, not suspend or hibernate, and not by pulling power. If it only wakes from suspend, you have a different (partial) configuration. After a mains power loss some boards forget the setting until booted once.

**3. Check the link light.**
With the host powered off, the NIC's link/activity LED should still be lit or blinking. If it is dark, the NIC has no standby power. That is a BIOS setting (below), or the NIC/board doesn't support S5 wake.

**4. BIOS/UEFI settings to look for.**
Reboot into firmware setup and search these (typically under *Power*, *Advanced → Power Management*, *APM*, or *Onboard Devices*):

| Look for | Set to |
|----------|--------|
| **Wake on LAN** / *Power On By Onboard LAN* / *Wake on PME* | Enabled |
| **Power On By PCI-E / PCI Devices** / *Resume By PCI-E Device* / *PCIE wake* | Enabled (the onboard NIC is a PCIe device; some boards only have this one) |
| **ErP / EuP Ready** (a.k.a. *ErP Lot 3*) | **Disabled**. When enabled it cuts standby power to the NIC while the machine is off |
| **Deep Sleep**, *Deep S4/S5*, *S5 power saving* (Intel boards) | Disabled |
| **Network Stack** (UEFI) | Enable if there is no other WoL option; some boards need it for S5 wake |
| **ASPM** / *PCIe power saving* / *Energy Efficient Ethernet (EEE)* | Disable if wake is unreliable |
| **Fast Boot**, *Ultra-fast start* | Try disabling if the NIC is not initialised for wake |
| *Restore on AC power loss* | Unrelated to WoL; leave as you prefer |

Dual-boot hosts: if Windows is installed, disable **Fast Startup**. It shuts down into hibernation (S4), not S5.

**5. Enable WoL in the OS.**
BIOS support is not enough; the Linux driver must arm the NIC at shutdown.

```bash
sudo apt-get install ethtool
sudo ethtool IFACE | grep -i wake
#   Supports Wake-on: pumbg     (g = magic packet supported)
#   Wake-on: d                  (d = disabled; we want g)
sudo ethtool -s IFACE wol g     # takes effect immediately, but is NOT persistent
```

If `Supports Wake-on` has no `g`, the driver/NIC can't do magic-packet wake. Some Realtek NICs also need the `firmware-realtek` package. Make it persistent with **one** of these (use whichever tool manages the interface):

- **systemd `.link` file** (works with udev, with or without systemd-networkd). Create `/etc/systemd/network/50-wol.link`, then reboot:
  ```ini
  [Match]
  MACAddress=aa:bb:cc:dd:ee:ff

  [Link]
  WakeOnLan=magic
  ```
- **NetworkManager:** `sudo nmcli connection modify "<connection name>" 802-3-ethernet.wake-on-lan magic` (list names with `nmcli connection show`), then reconnect.
- **ifupdown** (`/etc/network/interfaces`): add under the interface stanza `post-up /usr/sbin/ethtool -s IFACE wol g`.

Re-check with `ethtool IFACE | grep Wake-on` after a reboot; it must still say `g`.

**6. Things that silently turn WoL back off.**
- **TLP** disables it by default (`WOL_DISABLE=Y` in `/etc/tlp.conf`). Set it to `N`.
- **powertop `--auto-tune`**, or other power-saving scripts, can change PCIe/USB power settings.
- Some drivers reset the flag when the interface is brought down at shutdown. If `ethtool` shows `g` while running but wake still fails, add the `.link`/NetworkManager setting above rather than a one-off `ethtool` call.

**7. Network path (controller → target).**
- Magic packets are broadcast, so the controller and target must share a layer-2 network (same subnet/VLAN). Routers normally drop them. Across subnets you need directed broadcast or a WoL relay.
- `wake.sh` uses `wakeonlan`'s defaults (limited broadcast `255.255.255.255`, UDP port 9) and there is no config key to change them. To experiment by hand: `wakeonlan -i 192.168.1.255 AA:BB:CC:DD:EE:FF` (subnet broadcast), or `sudo etherwake -i IFACE AA:BB:CC:DD:EE:FF` (package `etherwake`, raw Ethernet frame, EtherType 0x0842). If one of these works where the default does not, that is a missing feature of this project, not a fault in your setup; open an issue or add a config key.
- Switches with "storm control" or broadcast filtering, and Wi-Fi-only controllers (some access points drop broadcasts), can block the packet.

**8. Confirm the packet is actually sent.**
On the controller, in a second terminal while running `scripts/wake.sh`:

```bash
sudo tcpdump -ni IFACE 'udp port 9 or ether proto 0x0842'
```

You should see one packet containing the target MAC repeated 16 times. If you do, the controller side is fine and the fault is the target (steps 3–6) or the network path (step 7). If you see nothing, check the config (`scripts/wake.sh --check`), that `hold_file` isn't blocking the wake, and the interface the controller routes broadcasts out of.

**9. "WoL works but `wake.sh` still fails"**
- *No ping reply:* the host may take longer than `wake_delay` + `startup_timeout` to boot (disk checks, BIOS memory training). Raise `startup_timeout`. Also check that the hostname resolves from the controller and that the firewall allows ICMP.
- *Ping OK, SSH check fails:* wrong `ssh_port`, or sshd isn't up yet; raise `wake_delay`.

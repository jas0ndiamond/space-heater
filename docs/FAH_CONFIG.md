# FAH config.xml (GPU-only)

`FAH_CONFIG` in `deploy/conf/space-heater.conf` names FAH's own `config.xml`; space-heater does not create or manage it (see [CONFIG.md](CONFIG.md)). `deploy/conf/config.xml.template` is a starting point for FAHClient v7 that folds on every GPU and creates no CPU slot.

```bash
cd ~/space-heater-deploy
cp conf/config.xml.template conf/config.xml      # gitignored; then edit and set FAH_CONFIG="conf/config.xml"
```

## Single-GPU template with identity: `conf/fah/`

`conf/fah/config.xml.template` is the variant to ship with `dist.sh`: one explicit GPU slot at full power, no CPU slot, and active `user`, `team` and `passkey` entries holding placeholders.

```bash
cp conf/fah/config.xml.template conf/fah/config.xml        # gitignored; mode 600 is kept
$EDITOR conf/fah/config.xml                                 # replace YOUR_USERNAME, the team and YOUR_PASSKEY_...
scripts/dist.sh --conf deploy/conf/space-heater.conf --fah-config conf/fah/config.xml
```

`dist.sh` refuses a folding config that still has a value set to a `YOUR_...` placeholder. The team is `0` (no team) in the template; set the number that matches your choice below. Unlike `deploy/conf/config.xml.template` (every GPU, identity commented out), this one pins a single slot, so on a multi-GPU host add `<opencl-index>` or `<cuda-index>` inside the slot to choose the device. The same unverified caveats below apply to it.

## Choosing where credit goes

The `user`, `team` and `passkey` entries decide who gets credit for finished units. Both options below use the same entries and the same files; nothing else in space-heater changes. Pick one.

| | FAH points under your own name | Banano miner payouts |
|---|---|---|
| `user` | Your FAH user name. | Your bananominer.com ID. |
| `team` | Your team number, or `0` for none. | `234980`. |
| `passkey` | Passkey for that user name (optional, but needed for the quick-return bonus). | Passkey for that exact user name. |
| Who runs it | Folding@home. | A third party, not FAH. Its current terms and whether it is still paying are unverified here; check them with the service. |

- Leaving `user`, `team` and `passkey` out folds anonymously: units are processed but no credit is attributed to you.
- A user name and team number are public (they appear on the FAH stats site). The passkey is a secret in both cases.
- Short daily windows delay credit either way: points count when a unit completes and uploads, which may take several days on this hardware.

## What `deploy/conf/config.xml.template` sets

| Element | Purpose |
|---------|---------|
| `<gpu v='true'/>` | Auto-configure one GPU slot per detected GPU. |
| `<power v='full'/>` | FAH's client power setting (`light`, `medium`, `full`). What it changes for a GPU slot is unverified. It is not the GPU hardware power profile; use `gpu_setup.sh` for that. |
| `<cpu v='false'/>` | Ask the client not to create a CPU slot. **Unconfirmed**: suggested on the FAH forum, not documented. |
| `<user>`, `<team>`, `<passkey>` | Commented out. Uncomment to set your user name, team number (0 = none) and passkey (32 hex characters; a secret). Without them the client folds anonymously. |
| `<slot id='N' type='GPU'/>` | Commented alternative: list one slot per GPU yourself instead of auto-configuring. |

## Caveats

- The layout is assembled from forum reports and has not been verified against FAH documentation or run here. Start FAHClient once and check its log: expect one `Enabled folding slot NN: READY gpu:...` line per GPU and no `cpu:` slot. If a CPU slot appears, delete it or add `pause-on-start` to it.
- Integrated GPUs are counted as GPUs. If a slot lands on the wrong device, set `opencl-index` or `cuda-index` inside that `<slot>`.
- `<gpu v='false'/>` reportedly disables all GPUs, so do not use it for this.
- FAHClient may rewrite the file and drop the comments.
- `install.sh` sets `deploy/conf/config.xml` (and the template) to mode 600, so a passkey is not readable by other local users. FAHClient runs as the owner of `install.sh`, so that account must be able to read (and write) it; keep the file owned by that account. The config check enforces this: unreadable by that user is an error, and so is a `--chdir` directory it cannot write; a read-only file only warns.
- This is the v7 format. FAH v8 uses a different config format that this project does not cover; the open questions are in the "FAH v8 migration spike" section of [TODO.md](TODO.md).

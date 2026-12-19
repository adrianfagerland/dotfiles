# NixOS laptop setup

This is Adrian's NixOS + Hyprland laptop config.

## Fresh install

Boot the NixOS installer, partition and mount the target system at `/mnt`, then copy this folder to the installer:

```sh
scp -r nixos/* root@<installer-ip>:/mnt/etc/nixos/
```

Generate hardware config on the target:

```sh
nixos-generate-config --root /mnt
```

Keep the generated `/mnt/etc/nixos/hardware-configuration.nix`, then install:

```sh
nixos-install --flake /mnt/etc/nixos#nixos
```

## Rebuild an existing machine

From the laptop itself:

```sh
sudo nixos-rebuild switch --flake path:/home/adrian/dotfiles/nixos#nixos --accept-flake-config
```

From another machine, copy this repo's config over first:

```sh
scp -r nixos/. adrian@<laptop-ip>:/tmp/nixos-config/
ssh -t adrian@<laptop-ip> 'sudo cp -a /tmp/nixos-config/. /etc/nixos/ && cd /etc/nixos && sudo nixos-rebuild switch --flake .#nixos'
```

## Remote desktop into this laptop

WayVNC shares the current Hyprland session and starts automatically at graphical
login. It listens only on `127.0.0.1:5900`; SSH handles remote access and encryption.
The VNC password is generated on first start in a private file outside the Nix store.
This uses WayVNC's [legacy client authentication](https://github.com/any1/wayvnc#des-authentication-legacy)
for compatibility with macOS Screen Sharing, protected by the SSH tunnel.

On the connecting computer (with Tailscale connected and an authorized SSH key):

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:5901:127.0.0.1:5900 adrian@100.109.249.84
```

Keep that terminal open. Connect the VNC viewer to `127.0.0.1:5901`.
On macOS, run `open vnc://127.0.0.1:5901` in another terminal.
Retrieve the VNC password with:

```sh
ssh adrian@100.109.249.84 "sed -n 's/^password=//p' ~/.local/state/wayvnc/config"
```

This needs a logged-in graphical session and an awake laptop. The current power
settings suspend on lid close and after 45 minutes idle on AC power. For an
unattended remote session, leave the lid open and run `caffeinate` on the laptop
for as long as it needs to remain reachable. A locked session still requires
the normal desktop password to unlock.

On the laptop, use `systemctl --user status wayvnc` to inspect the server,
`systemctl --user restart wayvnc` to restart it, or
`journalctl --user -u wayvnc -n 50` for logs.

## Update packages

Update pinned inputs and rebuild:

```sh
nix flake update --flake path:/home/adrian/dotfiles/nixos --accept-flake-config
nix build --no-link --max-jobs 1 --cores 2 path:/home/adrian/dotfiles/nixos#nixosConfigurations.nixos.config.system.build.toplevel --accept-flake-config
sudo nixos-rebuild switch --flake path:/home/adrian/dotfiles/nixos#nixos --accept-flake-config
```

Commit `flake.lock` after testing. The Codex CLI and Claude Code versions in
`overlays/ai-cli.nix`, the desktop app versions/hashes in `flake.nix`, and the
Helium version/hash in `configuration.nix` are pinned separately;
`nix flake update` does not update those pins.
The CachyOS cache moved to `https://cache.lantian.pub/lantian` with a new
signing key. On a generation that still trusts the old cache, bootstrap the
updated cache settings during the first rebuild:

```sh
sudo nixos-rebuild switch --flake path:/home/adrian/dotfiles/nixos#nixos --accept-flake-config \
  --option substituters 'https://cache.nixos.org/ https://cache.lantian.pub/lantian' \
  --option trusted-public-keys 'cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY= lantian:WVGO7vsRMSEN+h7Lp7kv6SAmrkEXgUGbbXm7jMDjBuQ='
```

A successful build does not activate the configuration. Kernel/initrd changes
need a reboot into the new generation; running applications need a normal
restart to use their updated binaries.

## Desktop responsiveness

Nix has its own system daemon outside the user session. It is configured
for one build with two cores and two simultaneous substitutions, and runs in
the idle CPU and I/O scheduling classes with `CPUWeight=10`. It has no
bandwidth caps: the former 64 MB/s read / 16 MB/s write `io.max` limits were
removed on November 15 because throttled writeback stalled the shared ext4
journal for every other process.

Free space is part of responsiveness on this drive. A full QLC SSD loses its
SLC write cache, and on December 11 the root disk was 98 % full. `nix.gc`
runs weekly (persistent) and deletes generations older than 7 days,
`nix.optimise` deduplicates the store weekly at idle priority, and
`nix.settings.min-free` / `max-free` (40 GiB / 75 GiB) triggers automatic
cleanup if free space gets low; `scripts/prune-system-generations.py` remains
for an immediate manual cleanup.
Install packages through this configuration rather than `nix profile install`:
profile packages come first in `PATH`, are never updated by `nixos-rebuild`,
and shadowed the configured Helium with an older build. `nix profile list`
should stay empty.

The encrypted root enables TRIM passthrough with
`boot.initrd.luks.devices.cryptroot.allowDiscards = true`; the daily fstrim
service can therefore trim `/`, not just `/boot`. This keeps content encryption,
but exposes unused-block layout on the physical device. On September 12,
224.2 GiB was trimmed after enabling passthrough at runtime. SSD latency improved
sharply in the next sample, but variable workloads and remaining stalls prevent
claiming a complete fix. The timer runs daily rather than weekly because the
DRAM-less QLC drive slowed to sub-second write latency four days after a weekly
trim, with several GB of build output deleted in between.

After activation and reboot, check:

```sh
lsblk -D
cat /sys/block/nvme0n1/queue/scheduler
sysctl vm.dirty_background_bytes vm.dirty_bytes
systemctl status fstrim.timer
systemctl --failed
systemctl --user --failed
```

`cryptroot` must show nonzero discard support. Python, smartmontools and
cryptsetup are installed declaratively for diagnostics.

The September 12 storage-stall mitigation sets writeback thresholds of
64 MiB (background) / 256 MiB (writer participation). These are latency
settings, not hard caps; the
[kernel writeback documentation](https://docs.kernel.org/admin-guide/sysctl/vm.html#dirty-background-bytes)
describes them. The `mq-deadline` scheduler chosen at the same time has since
been replaced, see below.

Since December 1 the disk uses BFQ instead of `mq-deadline`. mq-deadline
honours ionice classes but not cgroup I/O weights, so a Docker test database
froze the desktop while writing at full priority. BFQ boosts interactive
processes and honours `IOWeight`; Docker containers run in `containers.slice`
with `IOWeight=25` and `CPUWeight=25`. `cryptroot` also bypasses dm-crypt's
workqueues (`bypassWorkqueues`), which takes effect after a reboot. BFQ's
spinning-disk `slice_idle` is disabled (`0`) on NVMe, readahead is bounded to
128 KiB, and `/` mounts with `noatime,lazytime,commit=30` to reduce QLC write
amplification. After activation `cat /sys/block/nvme0n1/queue/scheduler` should
show `[bfq]`, and `systemctl status containers.slice` should list the running
containers.

Interactive CPU and memory latency are further tuned for 16 GiB RAM on the
CachyOS kernel: `zswap.enabled=0` avoids double `zstd` compression in front of
`zram0`, `transparent_hugepage=madvise` plus `vm.watermark_scale_factor=125`
and `vm.compaction_proactiveness=0` prevent direct-reclaim and compaction
stalls, `scx_lavd` (via `services.scx-loader`) and `irqbalance` schedule
interactive work across Alder Lake P/E-cores, `intel_pstate/hwp_dynamic_boost`
is enabled, and `power-profile-auto` uses `performance` on AC and `balanced` on
battery (dropping to `power-saver` only at <= 20 %). The 10-minute Google Drive
bisync service runs in the idle CPU and I/O scheduling classes.

## Short-term stability monitoring

`desktop-health-monitor.service` samples every five seconds with low CPU/I/O
priority. It records cumulative global and per-group pressure, disk counters,
memory events and occasional blocked process names, without command lines or
privileged kernel stacks. It reads an explicit expiry timestamp from
`~/.local/state/desktop-health-monitor/until`; absent or expired means exit.
It resumes on login only while that observation window is still valid.
Logs are private and bounded to two 32 MiB files.

To start a new 24-hour observation window after activation:

```sh
python3 -c 'from pathlib import Path; import time; p=Path.home()/".local/state/desktop-health-monitor"; p.mkdir(parents=True, exist_ok=True); (p/"until").write_text(str(time.time()+86400))'
systemctl --user restart desktop-health-monitor.service
```

Check with `systemctl --user status desktop-health-monitor.service`. To stop
and prevent resumption, remove the `until` file and stop the service.
Compare counter deltas only within one boot and account for suspend gaps.
Global I/O pressure can include deliberately throttled background jobs; it is
not by itself proof of slow hardware or a frozen desktop. Do not sum byte
counters from both `nvme0n1` and `dm-0` as physical traffic.

## Google Drive sync

Home Manager creates an rclone remote stub for the Vedtak shared drive
(`vedtak-shared`, team drive ID `0ANLilboyAAoHUk9PVA`), a `~/gdrive` folder, and
a user timer that runs filtered `rclone bisync` every ten minutes.

After a fresh install, authorize the remote once:

```sh
rclone config reconnect vedtak-shared:
```

Then either wait for the timer or run the first sync directly:

```sh
rclone-vedtak-gdrive-sync --resync
```

The automatic first run only performs `--resync` when `~/gdrive` is empty. If it
is not empty, inspect the folder first and run the command above when the Drive
side should be treated as the source of truth.

## Roll back

Temporarily switch back:

```sh
sudo nixos-rebuild switch --rollback
```

Or pick an older generation from the systemd-boot menu.

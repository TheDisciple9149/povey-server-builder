# Povey's Server Builder

Turn a fresh Arch Linux install into a home server — one script, one run.

It installs an admin user and an LXQt desktop, a firewall and SSH hardening,
RAID storage for photos/videos/backups, a Jellyfin media server you can open
from any device on your network, a daily Minecraft backup, a NeoForge
Minecraft server with mods, and a live status dashboard.

Written in Bash, for a first home server. No Docker, no extra tooling —
just `pacman`, `systemd`, and `ufw`.

## Requirements

- **Arch Linux** (a fresh install is best — the script takes over firewall,
  SSH, and storage).
- **An internet connection** (packages, the NeoForge installer, and mods
  all download during setup).
- **Root** (or sudo — the script re-runs itself with sudo if needed).
- **At least one spare drive** for the media storage. Two or more gives you
  RAID; see [Storage](#storage) below.
- **An SSH key, before you run it** (see [SSH](#ssh--security) below).
  If you don't have one yet, the script skips the key-only hardening and
  tells you how to add one — then re-run it.

## Quick start

```bash
# Clone the repo and run it (as root, or it will ask for sudo):
git clone https://github.com/TheDisciple9149/povey-server-builder.git
cd povey-server-builder/arch-server-scripts
sudo ./server-build.sh
```

The script asks a few questions as it goes (admin user, desktop look,
which drives to use, the Minecraft EULA, the mod list). Read the prompts —
the storage step erases the drives you pick.

Re-running the script later is safe: once installed, a plain re-run only
updates the system and checks health instead of reinstalling. You can also
re-run it to add new drives to an existing RAID array.

## Flags

| Flag | What it does |
|---|---|
| _(none)_ | Install (first run) or health check + update (later runs) |
| `--install` | Force a full install, even if already installed |
| `--health` | Health check + update only — never reinstalls |
| `--dry-run` | **Rehearse the install.** Prints every destructive step instead of doing it. Prompts and read-only checks still run for real, so you can pick drives, type YES, and answer the Minecraft questions and see exactly what would happen. Nothing on the machine is changed: no files written, no users created, no services started, no disks touched. |
| `--dry-run --health` | Rehearse a health check instead of an install |

Try `--dry-run` first if you want to see what the script does before
committing to it. It is the same script and the same code path — there is
no separate test version to keep in sync.

## What it installs (modules)

Each module lives in `arch-server-scripts/modules/` and runs in this order:

| Module | What it does |
|---|---|
| `basicupdate` | `pacman -Sy` + `pacman -Su`; prints a status check (user, network, internet, firewall) and logs problems to `system_status.log` |
| `setup` | Installs sudo + wheel group; creates (or updates) the admin user; optionally installs the LXQt desktop (dark theme, breeze icons, black background, bundled wallpaper) with SDDM login |
| `config` | Base packages; UFW firewall (deny incoming, SSH from LAN only, Minecraft 25565 open); SSH hardening (key-only, **only if a key already exists**); fail2ban; weekly/monthly SMART disk tests; MOTD |
| `storage` | Detects spare disks and builds `/mnt/media`: 1 drive = plain mount, 2 drives = RAID1 mirror, 3+ = RAID5 parity (level can be overridden at the prompt). Re-runnable to add drives later |
| `media` | Jellyfin media server — see [Media server](#media-server) below |
| `backup` | Daily 04:00 backup of the Minecraft world + config to `/mnt/media/backups`, 14-day retention, plus a dated manifest of photos/videos |
| `mcserver` | NeoForge 1.21.1 Minecraft server (pinned 21.1.265) at `/srv/minecraft` as the `minecraft` user, with a systemd service and a pinned modpack (Create, Sophisticated Backpacks/Core, Waystones, Balm — SHA-1 verified). Prints the mod list and asks before downloading |
| `status` | Installs `poveyserverstatus`, the live dashboard |

## Media server

Jellyfin serves the photos and videos in `/mnt/media` to any device on your
home network — phone, laptop, TV, anything with a browser or the free
Jellyfin app. Nothing leaves your house and there is no subscription.

- **Packages:** `jellyfin-server` + `jellyfin-web` (both from the Arch
  `extra` repo — there is no single `jellyfin` package on Arch, and the
  web UI only exists if you install `jellyfin-web`).
- **Service:** `jellyfin.service`, on port **8096/tcp**, opened from the
  LAN only.
- **Library:** `/mnt/media` (or `/mnt/media/photos` and `/mnt/media/videos`
  separately).

First run, from any device on your network:

1. Open `http://<your-server's-LAN-IP>:8096` in a browser.
2. Pick a language, then create the admin account.
3. Add a media library pointing at `/mnt/media`.
4. On your phone, install the free **Jellyfin** app and connect to the same
   address — or just keep using the browser, that works too.

If `/mnt/media` isn't mounted yet when the module runs (no drives found),
Jellyfin still installs — add the library in the web UI once storage is
set up.

## Storage

The storage module scans for whole disks that are not removable, not the
OS disk, not already in an array, and have nothing mounted on them. It
shows you the list and you pick by number (or `all`).

- **2 drives → RAID1** (mirror). **3+ drives → RAID5** (parity). You can
  type a different level (1, 5, or 6) at the prompt; RAID6 needs 4+ drives.
- The array is formatted ext4 (label `media`), recorded in
  `/etc/mdadm.conf`, and mounted at `/mnt/media` with
  `photos/`, `videos/`, and `backups/` folders.
- **Buying drives in stages?** Re-run the script later — it offers to add
  the new drives to the existing array (and grows a RAID5 to fit).

**RAID is not a backup.** It only survives one disk dying. The backup
module copies the Minecraft world daily; copy `/mnt/media/backups`
off-site (external drive, cloud) at least weekly for anything that matters.

## Minecraft server

- NeoForge **21.1.265** for Minecraft **1.21.1**, Java 21, at
  `/srv/minecraft`, running as the `minecraft` system user with 4G–8G RAM.
- **Mods (pinned, SHA-1 verified):** Create 6.0.10, Sophisticated Backpacks
  1.21.1-3.26.23.2263, Sophisticated Core 1.21.1-1.5.44.2506, Waystones
  21.1.47, Balm 21.0.67. The script prints the list and asks before
  downloading anything.
- **Players need these mods too** (they add blocks/items). The script writes
  `/srv/minecraft/CLIENT_MODS.md` with the exact list to send them.
  Xaero's Minimap / World Map are client-only — they go on the player's
  game, not the server.
- First start: run it once by hand (generates configs), set `eula=true` in
  `/srv/minecraft/eula.txt`, then `sudo systemctl start minecraft-server`.
  Logs: `journalctl -u minecraft-server -f`.

## Status dashboard

```bash
poveyserverstatus          # live view, refreshes every 2s, q to quit
poveyserverstatus --once   # one snapshot, good for scripts and testing
```

Shows network (interface/Wi-Fi, connected/secured, LAN + public IP),
Minecraft service state and players online, RAID + disk usage, CPU/memory/
GPU, and service states (sshd, ufw, fail2ban, minecraft-server, jellyfin)
plus the last backup date.

## SSH & security

- **Install an SSH key first.** Run `ssh-copy-id <user>@<server-ip>` from
  your PC while password auth still works, then test a login in a new
  session. Only then does the script switch SSH to key-only auth (no root
  login, no passwords, max 3 tries). If no key exists, it skips that step
  and tells you — it will never lock you out by itself.
- **SSH is LAN-only.** The firewall allows port 22 from your LAN subnet
  only. If you need SSH from outside, use a VPN (Tailscale/WireGuard) —
  do not open port 22 to the internet.
- **Jellyfin (8096) is LAN-only** for the same reason.
- **Minecraft port 25565 is open** (the script assumes you want friends to
  join). If you port-forward it on your router, use the in-game whitelist.
- **RCON (25575) is deliberately not opened** — localhost tools only.

## Safety notes

- **The storage module erases disks.** It shows you exactly which disks it
  will use and makes you type `YES` before it touches them. Read the list.
  It will not touch the OS disk, a mounted disk, or a disk already in an
  array — but it cannot know a disk holds something you care about if that
  disk looks spare. When in doubt, unplug the drive first.
- **Test before you commit:** `./server-build.sh --dry-run` rehearses the
  whole install and changes nothing. For the real thing, a VM snapshot
  (VirtualBox, 2 CPU / 2 GB RAM / 20 GB disk, snapshot after the clean Arch
  install) lets you roll back and try again.
- **Re-runs are safe** (health check instead of reinstall), except the
  storage module will still ask before changing any disk.
- `ufw --force reset` in the config module wipes existing UFW rules on
  every run — intended for a first install, but be aware of it on re-runs.

## Layout

```
povey-server-builder/
├── README.md
├── arch-server-scripts/
│   ├── server-build.sh          # main script — run this
│   ├── poveyserverstatus        # live dashboard (installed to /usr/local/bin)
│   └── modules/
│       ├── basicupdate-module.sh
│       ├── setup-module.sh
│       ├── config-module.sh
│       ├── storage-module.sh
│       ├── media-module.sh
│       ├── backup-module.sh
│       ├── mcserver-module.sh
│       └── status-module.sh
└── server-images/
    └── default-wallpaper.jpg    # desktop wallpaper
```

## License

MIT — do what you want with it. If it breaks your server, you get to keep
both pieces.

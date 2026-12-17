![Server icon](server-images/README-header.png)

Turn a fresh Arch Linux install into a complete home server in one guided
run. You answer plain yes/no prompts; the script does the rest. Nothing is
installed silently that you didn't ask for, and anything you skip can be
added later through the updater — no reinstall.

Written in Bash (Python only where Bash genuinely can't, in the dashboard).
No Docker, no containers — just `pacman`, `systemd`, and `ufw`, so every
piece is readable and fixable by hand.

## Changelog

## 1.1.0 — Dashboard API + Command Router

- New **api module, auto-installed** (no prompt — the phone app and
  dashboard depend on it): `server-build.sh` runs it right after config,
  and `serverupdate` auto-installs it on existing servers instead of
  re-prompting. Installs `serverapi`, a stdlib-only Python service
  exposing `GET /api/v1/status` (CPU, RAM, storage, Minecraft / Jellyfin
  state, last backup) and an allowlist command router at
  `POST /api/v1/command`.
- **HTTPS from day one** on port 8443: the installer generates a
  self-signed certificate (kept across re-runs so it never changes
  under paired devices), prints its SHA-256 fingerprint for pinning in
  the app, and saves it in server state. Plain HTTP is refused;
  `GET /api/v1/fingerprint` and `serverapi.py fingerprint` report the
  fingerprint for pairing checks.
- Commands are named intents in risk tiers: 0 read-only, 1 reversible
  (restart Minecraft/Jellyfin, backup now, update check), 2 destructive
  (shutdown, reboot) requiring an explicit confirmation step
  (confirm-only; no PIN). Unknown intents are refused; there is no
  shell endpoint. *(Command list provisional pending final review.)*
- Per-device pairing tokens, stored hashed in
  `/etc/thedisciple-server/api.conf`; revoke by deleting a line.
- Every command attempt is audit-logged to
  `/var/log/thedisciple-server/api-audit.log`.
- API binds to the LAN address only, LAN-only firewall rule. Remote
  access via Tailscale/VPN; never port-forward.
- `serverapi` runs unprivileged; privileged intents go through a sudoers
  allowlist of exact commands.
- Health check and `serverupdate` reports now include the `api` module
  and `serverapi` service.
- Foundation for the 1.2 phone app (multi-server by design) and voice
  assistant, which become thin clients of this API; the dashboard
  starts reading from the API in 1.2.
- Build notes updated: `docs/buildnotes-1.1.0.pdf` replaces 1.0.x.

Full version history: [CHANGELOG.md](CHANGELOG.md).

## What this is and requirements

- **Arch Linux**, fresh install strongly recommended — the builder takes
  over firewall, SSH, and storage configuration.
- **Internet connection.** Packages and downloads come from the Arch
  repositories and the internet; the very first thing the builder does is
  check the network and stop with a clear message if it's down.
- **Root** (or sudo — the installer re-runs itself with sudo if needed).
- **Spare drive(s)** for media storage if you want RAID: 2 drives mirror
  (RAID1), 3+ use parity (RAID5), 1 works as a plain mount.
- **An SSH key, ideally before you run it** (see SSH below). Without one,
  key-only hardening is skipped and you're told how to add a key — the
  builder will never lock you out by itself.

Honest warning, same as the installer's: this changes hardware
configuration and software across the system and **cannot be undone**.
Every script runs under `set -euo pipefail`, which stops at the first
error — it does **not** reverse changes already made, and nothing here
will claim it does. Safety comes from checkpoints before destructive steps
(especially drive erasure), idempotent modules that are safe to re-run,
and `--dry-run` rehearsal. Test in a VM first if you're unsure. Never
test the storage module against real drives you care about.

## Quick start

```bash
git clone https://github.com/TheDisciple9149/thedisciple9149-server-builder.git
cd thedisciple9149-server-builder/arch-server-scripts
sudo ./server-build.sh --dry-run   # rehearse first: changes nothing
sudo ./server-build.sh             # the real run
```

| Flag | What it does |
|---|---|
| _(none)_ | Install (first run) or health check + update (later runs) |
| `--install` | Force a full install walk-through, even if already installed |
| `--health` | Health check + update only — never reinstalls |
| `--dry-run` | Rehearse: every prompt appears in order, every destructive step is printed instead of run, nothing on the machine changes |

## Walkthrough — what happens, prompt by prompt

Read along on your phone or a second computer. In order:

1. **100%-sure warning.** Read it. Default answer is No; nothing runs
   until you say yes.
2. **basicupdate** (no prompt): network check first — no connection, it
   stops here instead of failing halfway later. Then health check, drive
   report, CPU/GPU/RAM detection, full system update.
3. **config**: asks for an admin username (creates or updates that user,
   password prompt). Installs base packages, sets the firewall (SSH from
   your LAN only, Minecraft 25565 open, media 8096 LAN-only), hardens SSH
   to key-only **only if a key already exists**, sets up fail2ban, SMART
   drive-health timers, and the login MOTD.
4. **Storage** — *"Would you like to set up storage (RAID)…?"* It lists the
   spare drives it found; you pick by number or `all`. 2 drives = RAID1,
   3+ = RAID5 (you can choose another level where valid). It shows the
   exact drive list and makes you type `YES` before erasing anything.
   The array mounts at `/mnt/media` with Photos, Videos, Music, Movies,
   and backups folders. No spare drives? Skip it and add drives later —
   re-running offers to grow the array. **RAID is not a backup.**
5. **Display**: *"Which desktop would you like?"* LXQt is the default and
   the recommendation — light, leaves RAM for the server. Xfce, KDE
   Plasma, and GNOME are offered; headless (no GUI) is a first-class
   choice, and the dashboard works over SSH either way. The bundled
   wallpaper and icon are applied.
6. **Minecraft** — *"Would you like to install a Minecraft Server on your
   Arch Linux Server? (Y/n)"* Then *"Would you like to use TheDisciple's
   recommended setup? (Y/n)"* with its parameters listed. See the
   Minecraft section below. You accept the Minecraft EULA yourself at a
   prompt — it is never auto-accepted.
7. **Media** — *"Would you like to install a Media Server…? (Y/n)"*
   Jellyfin, reachable from phone/laptop/TV on your home network at
   `http://<server-LAN-IP>:8096`. First run: open that address, create the
   admin account, add `/mnt/media` as a library. If storage isn't set up
   yet, this skips cleanly instead of half-installing.
8. **Backups** — *"Would you like daily backups? (Y/n)"* Recommended yes.
   One archive per day at 04:00, kept 14 days. See Backups below.
9. **AI (experimental)** — default **No**, the most optional part of the
   setup. Local image generation on the server's own GPU, no payments or
   tokens. If the hardware can't run it, it says so and exits cleanly
   without touching anything else.

At the end you get a summary of what installed and what was skipped, and
two new plain commands: `serverstatus` and `serverupdate`.

## Minecraft

### TheDisciple's recommended setup

NeoForge **21.1.265** on Minecraft **1.21.1**, Java 21, at `/srv/minecraft`,
running as the `minecraft` system user with 4G–8G RAM, systemd service
`minecraft`. Mods are pinned and SHA-1 verified; the module prints the list
and asks before downloading anything. There is no downloadable modpack —
players install the mods below themselves, which keeps versions exact.

**Required on server AND every player's client** (they add blocks/items, so
NeoForge won't let a player join without them):

| Mod | Version | Get it |
|---|---|---|
| Create | 6.0.10 | https://www.curseforge.com/minecraft/mc-mods/create |
| Sophisticated Backpacks | 1.21.1-3.26.23.2263 | https://www.curseforge.com/minecraft/mc-mods/sophisticated-backpacks |
| Sophisticated Core | 1.21.1-1.5.44.2506 | https://www.curseforge.com/minecraft/mc-mods/sophisticated-core |
| Waystones | 21.1.47 | https://www.curseforge.com/minecraft/mc-mods/waystones |
| Balm | 21.0.67 | https://www.curseforge.com/minecraft/mc-mods/balm |

**Client-only** (player's game only, never on the server — they do nothing
server-side):

| Mod | Get it |
|---|---|
| Xaero's Minimap | https://www.curseforge.com/minecraft/mc-mods/xaeros-minimap |
| Xaero's World Map | https://www.curseforge.com/minecraft/mc-mods/xaeros-world-map |

Players: install NeoForge for Minecraft 1.21.1 (https://neoforged.net/, or
a CurseForge profile with NeoForge 1.21.1 as modloader), drop the required
mods — the **1.21.1 NeoForge** version of each — into your `mods` folder,
and join at the server's address on port 25565. Don't add other mods or
different versions; mismatched mods will stop you from joining. The module
also writes `/srv/minecraft/CLIENT_MODS.md` with this list to send friends.

**Client/server compatibility, plainly:** a mod that adds blocks, items, or
GUIs must exist on both sides at the same version. A purely server-side mod
(performance, admin tools) can live on the server alone. A client-only mod
(minimap, shaders) belongs only on the player's game and can break a server
if dropped into its `mods` folder. When in doubt, check which side the
mod's CurseForge page says it's for.

### Custom setup and custom modpacks

Decline the recommended setup and the module asks for a game version and a
modloader — vanilla, Forge, Fabric, or NeoForge — and installs that
instead. To use your own modpack:

1. Run the module once (custom path) so `/srv/minecraft` and the
   `modpack-drop` folder exist.
2. Copy your pack's mod jars into `/srv/minecraft/modpack-drop/` (or point
   the module at a folder/.zip when it prompts).
3. Re-run the module (or `serverupdate` and accept the Minecraft prompt)
   and the drop-folder jars are copied into `mods/`.
4. Every player must install the same pack, same versions. Client-only
   mods in the pack stay out of the server's `mods` folder.

Either path records a manifest (`/etc/thedisciple-server/minecraft-manifest.json`):
loader, version, every mod with its version, and whether the server is
vanilla or modded. The dashboard and updater depend on that record —
don't delete it.

### Minecraft updates

- **Vanilla**: `serverupdate` prompts for every newer release. If you're
  exactly one version behind (running the second-newest, e.g. 26.3 while
  27.1 exists) it **highly recommends** updating — vanilla plus one version
  behind is the safest update there is. Further behind, you still get the
  prompt with a stronger backup warning. The world is backed up first,
  always, and nothing updates without you saying yes.
- **Modded**: the server version is **never** offered an update — a new
  Minecraft release would break the pack, and that decision is yours,
  manually, after a backup. Instead the dashboard shows which mods have
  updates, and `serverupdate` walks through them one by one, a y/n for
  each, backing up before the first change. Players must update their
  copy of any mod you update.

## Dashboard API + command router (1.1.0)

The API installs automatically with the server (no prompt — the phone
app and dashboard depend on it) and on existing servers the first
`serverupdate` run after upgrading installs it for you. It is the one
door into the server for anything that is not you at a keyboard:

- **Status** — `GET /api/v1/status` returns CPU, RAM, storage, Minecraft
  and Jellyfin state, and last backup time as structured data.
- **Commands** — `POST /api/v1/command` runs *named* actions from a fixed
  allowlist (`mc.restart`, `backup.now`, `server.shutdown`, …). There is
  no shell access and no way for a client to invent a command. Unknown
  intents are refused.
- **Risk tiers** — Tier 0 is read-only. Tier 1 (restart a service, run a
  backup) needs a paired device token. Tier 2 (shutdown, reboot) needs a
  token *and* an explicit confirmation step.
- **HTTPS from day one** — the installer generates a self-signed
  certificate and prints its SHA-256 fingerprint. When you pair the app,
  it shows a fingerprint too: they must match exactly. That comparison
  is what proves you're talking to your server and not something in the
  middle. If the fingerprint ever changes and you didn't regenerate the
  certificate, don't accept the new one — re-pair instead. Plain HTTP
  is refused outright.
- **Pairing** — each device gets its own token:
  `sudo python3 /usr/local/lib/thedisciple-server/serverapi.py pair phone`
  The token is shown once and stored only as a hash. Lost phone? Delete
  its line from `/etc/thedisciple-server/api.conf` and restart the service.
  Check the fingerprint any time with
  `sudo python3 /usr/local/lib/thedisciple-server/serverapi.py fingerprint`.
- **Audit log** — every command attempt, allowed or refused, is recorded
  in `/var/log/thedisciple-server/api-audit.log`.

The API listens on your home network only (HTTPS port 8443, LAN-only
firewall rule). For access away from home, use Tailscale or another
VPN — **never port-forward the API port to the internet.**

## Dashboard — `serverstatus`

```bash
serverstatus          # fullscreen dashboard, Ctrl-Q to quit
serverstatus --once   # one snapshot, good for scripts and testing
serverstatus --check  # service health lines with exit code
```

Minecraft status and updates top-left; a real, usable **Command Prompt**
panel bottom-left (type commands, they run; `help` lists builtins like
`check`, `backup`, `restart`, `restore`); RAM usage with ASCII sticks
top-right; network and service status middle-right — connected/secured,
network name, Ethernet or WiFi, **no password is ever displayed**; GPU/CPU
usage, models, cores and threads bottom-right. Works over SSH on a
headless box. A module you didn't install shows as offline, not as an
error.

## Updater — `serverupdate`

```bash
serverupdate              # update everything, offer what's missing
serverupdate --check-only # report only, change nothing
serverupdate --dry-run    # rehearse, print every step
```

`serverupdate` is its own program, not a module. It checks the network,
reports what modules are installed (from state markers), updates the
system and each installed module, handles Minecraft per the rules above,
and **re-prompts for every module you skipped** at install time — say yes
and it installs on the spot. A server built small can grow without a
reinstall.

## Backups and restore

Daily at 04:00, one archive per day in `/mnt/media/backups/`, kept 14
days: system configuration, the Minecraft world and server files, Jellyfin
metadata, and a dated manifest of your media files. Minecraft pauses
briefly during its copy so the world can't change mid-backup.

Restore with `server-restore` (or `restore` inside the dashboard's Command
Prompt): pick an archive, confirm, and those ever-changing parts return to
that earlier known-good state. This is **not** full-system rollback and
isn't described as such — it won't undo a bad package upgrade, it brings
back your configs, world, and metadata.

**RAID is not a backup, and a backup on the same array is only half of
one.** Copy `/mnt/media/backups` to an external drive or off-site at least
weekly for anything that matters.

## SSH & security

- Install a key first: `ssh-copy-id <user>@<server-ip>` from your PC while
  password auth still works, test it in a new session, then re-run the
  builder (or `serverupdate`) to get key-only hardening. No key, no
  hardening — you will not be locked out by this script.
- SSH (22) and Jellyfin (8096) are LAN-only. For access from outside, use
  a VPN (Tailscale/WireGuard) — do not open them to the internet.
- Minecraft 25565 is open; if you port-forward it, use the in-game
  whitelist. RCON (25575) is deliberately not opened.
- No network password is ever displayed in the dashboard, logs, or docs.

## Repository layout

```
thedisciple9149-server-builder/
├── README.md                  # this file (Changelog = newest entry only)
├── CHANGELOG.md               # full version history, newest on top
├── LICENSE                    # MIT
├── docs/
│   └── buildnotes-1.0.0.pdf   # contributor build notes (versioned name)
├── arch-server-scripts/
│   ├── server-build.sh        # main installer — run this
│   ├── serverupdate.sh        # standalone updater (serverupdate command)
│   ├── serverstatus           # dashboard (serverstatus command)
│   ├── lib/common.sh          # shared helpers, prompts, state markers
│   └── modules/
│       ├── basicupdate-module.sh
│       ├── config-module.sh
│       ├── storage-module.sh
│       ├── display-module.sh
│       ├── mcserver-module.sh
│       ├── mediaserver-module.sh
│       ├── backup-module.sh
│       └── ai-module.sh       # experimental
└── server-images/
    ├── default-wallpaper.jpg  # server wallpaper
    └── icon.png               # server logo
```

Contributing, patching, writing a module, or just stuck on why something
works the way it does? Read `docs/buildnotes-1.0.1.pdf` — it's written
for exactly that. Versions follow [Semantic Versioning](https://semver.org/)
and ship as GitHub Releases (`v1.0.0`, `v1.1.0`, …); each release updates
this README's Changelog section, prepends a CHANGELOG.md entry, and
replaces the build-notes PDF with the new versioned filename, all in one
commit.

## About the author

I'm Liam Povey. Programming is a fun hobby of mine, but my real passion
is the ministry behind [frontlinedisciples.org](https://frontlinedisciples.org).
If this project helped you and you want to support what I do, the donation
page and merchandise over there both support me and the mission. No
pressure either way; the software is free and MIT-licensed regardless.
If the website reads that it is down, it's possible that Squarespace
has taken the page down due to lack of funds. I apologize for the
incovenience.

## License

MIT — do what you want with it. If it breaks your server, you get to keep
both pieces.

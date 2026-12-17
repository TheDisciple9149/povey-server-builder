# Changelog

Every version of TheDisciple9149's Server Builder and what changed in it,
newest at the top, oldest at the bottom. Version numbers follow
[Semantic Versioning](https://semver.org/): MAJOR for breaking changes,
MINOR for new backward-compatible features or modules, PATCH for bug fixes.

## 1.0.1 - 2026-12-18

Small patches and changes made to v1.0.0 of the Server Installer Program:

- **Updated Icon**: Icon has been updated due to preference, and now uses
the `.png` extension.
- **Updated Namesakes**: `serverstatus` now reads with the `.py`
extension, and chnaged all references to it within the code so the
program doesn't break.
- **Changelog Formatting**: 1.0.0 will NOT contain changes to the formatting
of it's changelog. For future references, an indentation change has been made
to the 1.0.0 changelog for consistency betwee it and 1.0.1.
- **README updates**: README has recieved an update to remain consistent
to all other changes.
- **Changelog updated on README**: Changelog on README shows most recent
version.s

## 1.0.0 — 2026-12-16

First official release. A fresh Arch Linux install becomes a complete home
server in one guided run.

- **Main installer** (`server-build.sh`): run as root, prompt before every
optional part, honest 100%-sure warning up front (changes cannot be
undone; `set -euo pipefail` stops on error and does not reverse anything;
safety is checkpoints, idempotent re-runs, and `--dry-run` rehearsal).
Flags: `--install`, `--health`, `--dry-run`.
- **basicupdate module**: network check first, health check, drive report,
CPU/GPU/RAM detection, full system update.
- **config module**: admin user, base packages, UFW firewall (SSH LAN-only,
Minecraft 25565, media 8096 LAN-only), SSH key-only hardening only after
a key exists, fail2ban, SMART drive-health timers, MOTD.
- **storage module**: its own module, before anything that stores. Detects
data drives; 1 = plain mount, 2 = RAID1, 3+ = RAID5; type-YES erase
checkpoint; mounts `/mnt/media`; re-runnable to add drives.
- **display module**: LXQt by default (recommended), Xfce / KDE Plasma /
GNOME alternatives, or headless. Default wallpaper and icon included.
- **mcserver module**: TheDisciple's recommended setup (NeoForge 21.1.265,
Minecraft 1.21.1, Create, Sophisticated Backpacks/Core, Waystones, Balm;
Xaero's Minimap/World Map client-side) or a custom path (version +
vanilla/Forge/Fabric/NeoForge + custom modpack drop folder). Records a
mod/version manifest including vanilla-vs-modded classification.
- **mediaserver module**: Jellyfin on port 8096, LAN-only, with Photos /
Videos / Music / Movies library folders on `/mnt/media`.
- **backup module**: one archive per day at 04:00, kept 14 days — system
config, Minecraft world and files, Jellyfin metadata, dated media
manifest. `server-restore` returns those ever-changing parts to an
earlier known-good state (not full-system rollback).
- **ai module** (experimental, most optional, default No): local image
generation on the server's own GPU. No payments, no tokens, no account.
Fails cleanly on hardware that can't run it.
- **serverstatus**: fullscreen terminal dashboard — Minecraft status and
updates, a usable Command Prompt panel, RAM sticks, network/services
(no password ever displayed), GPU/CPU. Plain command, works over SSH.
- **serverupdate**: standalone updater. Detects installed modules, updates
them, re-prompts for the ones you skipped. Vanilla Minecraft gets update
prompts for every newer release — HIGHLY RECOMMENDED when exactly one
version behind, stronger backup warning further behind. Modded servers
are never offered a server-version update; mod updates are prompted one
by one, backup first.
- **Docs**: consolidated README, this CHANGELOG, and
`docs/buildnotes-1.0.0.pdf` for contributors, patchers, and anyone
troubleshooting.

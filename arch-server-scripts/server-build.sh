#!/usr/bin/env bash
# =============================================================================
# server-build.sh — Povey's Server Builder: Arch Linux home-server setup.
#
# WHAT IT DOES
#   Turns a fresh Arch Linux install into a home server: system updates, an
#   admin user, an LXQt desktop, firewall + SSH hardening, RAID storage for
#   photos/videos/backups, a Jellyfin media server, daily Minecraft backups,
#   a NeoForge Minecraft server, and a live status dashboard.
#
# USAGE (run as root, or it re-runs itself with sudo)
#   sudo ./server-build.sh              install (first run) or health+update
#   sudo ./server-build.sh --install    force a full install
#   sudo ./server-build.sh --health     health check + update only
#   sudo ./server-build.sh --dry-run    rehearse the install: prints every
#                                       destructive step instead of doing it.
#                                       Nothing on the machine is changed.
#   sudo ./server-build.sh --dry-run --health
#                                       rehearse a health check instead
#
# MODULES (in install order — each one lives in modules/)
#   basicupdate  system update + status check
#   setup        admin user + LXQt desktop
#   config       base packages, UFW firewall, SSH hardening, SMART, MOTD
#   storage      RAID / plain mount for data drives -> /mnt/media
#   media        Jellyfin media server (phone, laptop, any browser)
#   backup       daily 04:00 Minecraft backup, 14-day retention
#   mcserver     NeoForge 1.21.1 Minecraft server + modpack
#   status       poveyserverstatus live dashboard
#
# RE-RUNS ARE SAFE: after the first install, a plain re-run only updates
# the system and checks health instead of reinstalling. The storage module
# can also add drives to an existing array on a later run.
#
# REQUIREMENTS: Arch Linux, an internet connection, root (or sudo).
# DANGER: the storage module ERASES any drive you pick for RAID. It asks
# you to type YES before it touches a disk — read the list it shows you.
# =============================================================================

set -euo pipefail

INSTALL_MARKER="/etc/povey-server/installed"

# --- Dry-run support --------------------------------------------------------
# DRY_RUN=1 means "rehearse": every destructive command is printed instead
# of run, and no file is written. Prompts and read-only checks still run
# for real, so you can walk through the whole install — pick drives, type
# YES, answer the Minecraft questions — and see exactly what would happen.
# Exported so every module can see it.
DRY_RUN=0
export DRY_RUN

# run — execute a command, or just print it in dry-run mode.
# Destructive commands (pacman, useradd, mdadm, mkfs, systemctl, ufw, ...)
# go through this. Read-only checks (lsblk, ip, ping, df, ...) run as-is.
# NOTE: run never reads stdin. Do NOT pipe into it (e.g. a password piped
# to chpasswd): in dry-run mode there is nothing reading the pipe, and in
# real mode the pipe belongs to the command itself. Commands that take
# piped input get an explicit dry-run branch at the call site instead.
run() {
    if [[ "$DRY_RUN" == "1" ]]; then
        echo "[DRY-RUN] $*"
    else
        "$@"
    fi
}

# write_file — write stdin to a file, or just say what would be written.
# Usage: write_file /path/to/file <<'EOF' ... EOF
#   or:  { generate the content; } | write_file /path/to/file
write_file() {
    local dest="$1"
    if [[ "$DRY_RUN" == "1" ]]; then
        echo "[DRY-RUN] would write $dest"
        cat > /dev/null
    else
        cat > "$dest"
    fi
}

# append_file — same as write_file, but appends instead of overwriting.
# Usage: append_file /path/to/file <<'EOF' ... EOF
append_file() {
    local dest="$1"
    if [[ "$DRY_RUN" == "1" ]]; then
        echo "[DRY-RUN] would append to $dest"
        cat > /dev/null
    else
        cat >> "$dest"
    fi
}

if [[ $EUID -ne 0 ]]; then
    echo "Re-running with sudo..."
    exec sudo "$0" "$@"
fi

FORCE_INSTALL=0
FORCE_HEALTH=0
for arg in "$@"; do
    case "$arg" in
        --install) FORCE_INSTALL=1 ;;
        --health) FORCE_HEALTH=1 ;;
        --dry-run) DRY_RUN=1 ;;
        *) echo "Unknown option: $arg (try --dry-run, --health or --install)"; exit 1 ;;
    esac
done

if [[ "$DRY_RUN" == "1" ]]; then
    echo "DRY RUN — nothing on this machine will be changed."
    echo
fi

SCRIPT_DIR="$(dirname "$0")"

# --- Health mode: re-run after install ------------------------------------
# If the server is already installed, a plain re-run just updates the system
# and checks that everything is healthy, instead of reinstalling.
HEALTH_MODE=0
if [[ "$FORCE_HEALTH" -eq 1 ]]; then
    HEALTH_MODE=1
elif [[ -f "$INSTALL_MARKER" && "$FORCE_INSTALL" -eq 0 ]]; then
    HEALTH_MODE=1
fi

if [[ "$HEALTH_MODE" -eq 1 ]]; then
    echo "Povey's Server Builder — health check + update."
    echo
    echo "Starting basic system update..."
    source "$SCRIPT_DIR/modules/basicupdate-module.sh"
    echo
    echo "Checking services..."
    for svc in sshd ufw fail2ban minecraft-server jellyfin; do
        SVC_STATE="$(systemctl is-active "$svc" 2>/dev/null || true)"
        [[ -z "$SVC_STATE" ]] && SVC_STATE="unknown"
        printf '  %-18s %s\n' "$svc" "$SVC_STATE"
    done
    echo
    if [[ -e /dev/md0 ]]; then
        echo "RAID /dev/md0:"
        grep -A2 '^md0' /proc/mdstat 2>/dev/null | sed 's/^/  /' || true
    else
        echo "RAID: no array found."
    fi
    echo
    echo "Disk space:"
    df -h / /mnt/media 2>/dev/null | sed 's/^/  /' || true
    echo
    LAST_BACKUP="$(ls -1d /mnt/media/backups/minecraft/*/ 2>/dev/null | sort | tail -1 || true)"
    if [[ -n "$LAST_BACKUP" ]]; then
        echo "Last backup: $(basename "$LAST_BACKUP")"
    else
        echo "Last backup: none yet"
    fi
    echo
    echo "Health check done. For the live dashboard, run: poveyserverstatus"
    echo "To force a full reinstall, run: $0 --install"
    if [[ "$DRY_RUN" == "1" ]]; then
        echo "[DRY-RUN] nothing was changed."
    fi
    exit 0
fi

# --- Full install ----------------------------------------------------------
sleep 1
echo "Povey's Server Builder is running."
sleep 1
echo "Welcome!"
sleep 2
echo "This script will set up your server environment."
sleep 2

echo "Starting basic system update..."
source "$SCRIPT_DIR/modules/basicupdate-module.sh"
sleep 1

echo "Starting system setup..."
source "$SCRIPT_DIR/modules/setup-module.sh"
sleep 1

echo "Starting hardware/software configuration..."
source "$SCRIPT_DIR/modules/config-module.sh"
sleep 1

echo "Starting storage setup..."
source "$SCRIPT_DIR/modules/storage-module.sh"
sleep 1

echo "Starting media server setup..."
source "$SCRIPT_DIR/modules/media-module.sh"
sleep 1

echo "Starting backup setup..."
source "$SCRIPT_DIR/modules/backup-module.sh"
sleep 1

echo "Starting Minecraft server setup..."
source "$SCRIPT_DIR/modules/mcserver-module.sh"
sleep 1

echo "Installing the status monitor..."
source "$SCRIPT_DIR/modules/status-module.sh"
sleep 1

# The marker is what makes a later re-run a health check instead of a
# reinstall. Never written in dry-run mode — a rehearsal must not change
# how the next real run behaves.
if [[ "$DRY_RUN" == "1" ]]; then
    echo
    echo "[DRY-RUN] nothing was changed — no files written, no users created,"
    echo "[DRY-RUN] no services started, no disks touched."
else
    mkdir -p /etc/povey-server
    touch "$INSTALL_MARKER"
fi

echo
echo "Install done."
echo "  Re-run this script any time to update the system and check health."
echo "  Live dashboard: poveyserverstatus"
echo "  Media server: open http://<this-server's-LAN-IP>:8096 in any browser"
echo "  Minecraft: first run it once by hand (generates configs), set eula=true,"
echo "    then: sudo systemctl start minecraft-server"

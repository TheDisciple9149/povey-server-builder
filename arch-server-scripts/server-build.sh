#!/usr/bin/env bash
# Povey's Server Builder — Arch Linux home server setup.
# Run once to install; re-run any time to update the system and check health.
#   sudo ./server-build.sh            install (first run) or health+update (later runs)
#   sudo ./server-build.sh --health   health check + update only
#   sudo ./server-build.sh --install  force a full install

set -euo pipefail

INSTALL_MARKER="/etc/povey-server/installed"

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
        *) echo "Unknown option: $arg (try --health or --install)"; exit 1 ;;
    esac
done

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
    for svc in sshd ufw fail2ban minecraft-server; do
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

echo "Starting backup setup..."
source "$SCRIPT_DIR/modules/backup-module.sh"
sleep 1

echo "Starting Minecraft server setup..."
source "$SCRIPT_DIR/modules/mcserver-module.sh"
sleep 1

echo "Installing the status monitor..."
source "$SCRIPT_DIR/modules/status-module.sh"
sleep 1

mkdir -p /etc/povey-server
touch "$INSTALL_MARKER"

echo
echo "Install done."
echo "  Re-run this script any time to update the system and check health."
echo "  Live dashboard: poveyserverstatus"
echo "  Minecraft: first run it once by hand (generates configs), set eula=true,"
echo "    then: sudo systemctl start minecraft-server"

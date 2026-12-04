#!/usr/bin/env bash
# =============================================================================
# media-module.sh — Jellyfin media server.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   Installs Jellyfin so your movies, shows, and music on /mnt/media are
#   reachable from any device on your home network — phone, laptop, TV,
#   anything with a browser or the free Jellyfin app. No account, no
#   subscription, nothing leaves your house.
#
#   1. Installs jellyfin-server + jellyfin-web from the Arch extra repo.
#      (There is no single "jellyfin" package on Arch — the server backend
#      and the web interface are two packages, and the web UI only exists
#      if you install jellyfin-web. Both are installed here.)
#   2. Enables and starts jellyfin.service (web UI on port 8096).
#   3. Opens port 8096/tcp from the LAN only, reusing the LAN subnet the
#      config module detected. Nothing is opened to the internet.
#   4. Makes sure the jellyfin user can read /mnt/media, and prints the
#      first-run setup steps (create the admin account, add /mnt/media
#      as a library).
#
# WHAT IT CHANGES: installed packages (jellyfin-server, jellyfin-web),
# the jellyfin service, one UFW rule (8096 from LAN only).
#
# FIRST RUN (after install, from any device on your network):
#   1. Open http://<this-server's-LAN-IP>:8096 in a browser.
#   2. The wizard asks for a language and an admin username/password.
#   3. Add a media library: point it at /mnt/media (or /mnt/media/photos
#      and /mnt/media/videos separately, if you want them split up).
#   4. On your phone, install the free "Jellyfin" app and point it at the
#      same address — or just use the browser, that works too.
#
# NOTE: if /mnt/media isn't mounted yet (the storage module didn't run or
# found no drives), Jellyfin still installs — but the wizard will have
# nothing to add as a library until storage is set up. Re-run the builder
# after adding drives.
# =============================================================================

set -euo pipefail

MEDIA_MOUNT="/mnt/media"
JELLYFIN_PORT="8096"

echo "Media server module running."
sleep 1

# LAN subnet: reuse the one the config module detected; if this module is
# ever run on its own, detect it the same way instead.
if [[ -z "${LAN_SUBNET:-}" ]]; then
    LAN_SUBNET="$(ip -o -f inet route show scope link 2>/dev/null | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1; exit}' || true)"
    if [[ -z "$LAN_SUBNET" ]]; then
        LAN_SUBNET="192.168.1.0/24"
        echo "Could not detect the LAN subnet, using $LAN_SUBNET — change it if your router uses a different range."
    fi
fi

# The server's LAN address, for the setup instructions at the end.
LAN_IP="$(ip -o -f inet addr show "$(ip route show default 2>/dev/null | awk '{print $5; exit}')" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || true)"
[[ -z "$LAN_IP" ]] && LAN_IP="<this-server's-LAN-IP>"

# --- Install ----------------------------------------------------------------
echo "Installing Jellyfin (jellyfin-server + jellyfin-web)..."
run pacman -S --needed --noconfirm jellyfin-server jellyfin-web

# --- Media library location -------------------------------------------------
if mountpoint -q "$MEDIA_MOUNT" 2>/dev/null; then
    echo "Media library found at $MEDIA_MOUNT."
    # Let the jellyfin user read the library (traverse the top folder;
    # files inside are world-readable by default when copied in).
    run chmod a+rX "$MEDIA_MOUNT"
else
    echo "WARNING: $MEDIA_MOUNT is not mounted — the storage module hasn't"
    echo "set up the media drive yet, so there is no library to point"
    echo "Jellyfin at right now."
    echo "Jellyfin will still install. Once storage is set up, re-run the"
    echo "builder (or just add $MEDIA_MOUNT as a library in the Jellyfin"
    echo "web UI) and your media will show up."
fi

# --- Service + firewall -----------------------------------------------------
run systemctl enable --now jellyfin.service
# LAN only — your media stays inside your house. To reach it from outside
# your network, use a VPN (Tailscale/WireGuard), never a port forward.
run ufw allow from "$LAN_SUBNET" to any port "$JELLYFIN_PORT" proto tcp comment 'Jellyfin media server (LAN only)'

echo
echo "Jellyfin is installed. Set it up from any device on your network:"
echo "  1. Open http://$LAN_IP:$JELLYFIN_PORT in a browser"
echo "  2. Pick a language, then create the admin account"
echo "  3. Add a media library pointing at $MEDIA_MOUNT"
echo "     (or $MEDIA_MOUNT/photos and $MEDIA_MOUNT/videos separately)"
echo "  4. On your phone, install the free Jellyfin app and connect to"
echo "     the same address — or just keep using the browser"
echo
echo "Media server module done."

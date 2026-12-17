# shellcheck shell=bash
# =============================================================================
# mediaserver-module.sh — Jellyfin media server.
# Part of TheDisciple9149's Server Builder 1.0.0. Sourced by server-build.sh;
# sourcing this file only defines mediaserver_module() and executes nothing.
#
# WHAT IT DOES
#   Installs Jellyfin so the Photos, Videos, Music, and Movies on
#   /mnt/media are reachable from any device on the home network — phone,
#   laptop, TV, anything with a browser or the free Jellyfin app. No
#   account, no subscription, nothing leaves the house.
#
#   1. Installs jellyfin-server + jellyfin-web from the Arch extra repo.
#      (There is no single "jellyfin" package on Arch — the server backend
#      and the web interface are two packages, and the web UI only exists
#      if jellyfin-web is installed. Both are installed here.)
#   2. Enables and starts jellyfin.service (web UI on port 8096).
#   3. Opens port 8096/tcp from the LAN only. Nothing is opened to the
#      internet; for outside access use a VPN, never a port forward.
#   4. Makes sure the library folders exist on /mnt/media and that the
#      jellyfin user can read them, then prints the first-run steps.
#
# WHAT IT CHANGES: installed packages (jellyfin-server, jellyfin-web),
# the jellyfin service, one UFW rule (8096 from LAN only), the library
# folders' ownership/permissions, and jellyfin's group membership.
#
# NOTE: if /mnt/media isn't mounted yet (storage hasn't run or found no
# drives), this module warns and skips cleanly WITHOUT marking itself
# installed, so re-running the builder after storage is set up installs
# Jellyfin then. In dry-run mode it rehearses the install anyway.
# =============================================================================

mediaserver_module() {
    local mount_point="/mnt/media"
    local port="8096"
    local dry=0
    if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-}" == "true" ]]; then
        dry=1
    fi

    log "Media server module running."

    if ! mountpoint -q "$mount_point" 2>/dev/null; then
        if [[ "$dry" -eq 0 ]]; then
            warn "$mount_point is not mounted — storage setup hasn't run yet,"
            warn "so there is no media library to serve. Skipping Jellyfin for now."
            warn "Re-run the builder after the storage module has set up the drives."
            return 0
        fi
        log "[DRY-RUN] $mount_point is not mounted; rehearsing the install anyway."
    else
        log "Media library found at $mount_point."
    fi

    # LAN subnet/address: reuse the globals if the caller set them,
    # otherwise ask the common library to detect them.
    local lan_subnet="${LAN_SUBNET:-}" lan_ip="${LAN_IP:-}"
    if [[ -z "$lan_subnet" ]] && declare -F detect_lan_subnet >/dev/null; then
        lan_subnet="$(detect_lan_subnet 2>/dev/null || true)"
    fi
    if [[ -z "$lan_subnet" ]]; then
        lan_subnet="192.168.1.0/24"
        warn "Could not detect the LAN subnet, using $lan_subnet for the firewall"
        warn "rule — adjust it if your router uses a different range."
    fi
    if [[ -z "$lan_ip" ]] && declare -F detect_lan_ip >/dev/null; then
        lan_ip="$(detect_lan_ip 2>/dev/null || true)"
    fi
    [[ -z "$lan_ip" ]] && lan_ip="<this-server's-LAN-IP>"

    if [[ "$dry" -eq 0 ]] && declare -F check_network >/dev/null; then
        check_network || warn "Network check failed; package install may fail."
    fi

    log "Installing Jellyfin (jellyfin-server + jellyfin-web)..."
    run pacman -S --needed --noconfirm jellyfin-server jellyfin-web

    # --- Library folders + read access for the jellyfin user --------------
    run mkdir -p "$mount_point/Photos" "$mount_point/Videos" \
        "$mount_point/Music" "$mount_point/Movies"
    local admin="${ADMIN_USER:-}"
    if [[ -n "$admin" ]] && { [[ "$dry" -eq 1 ]] || id "$admin" >/dev/null 2>&1; }; then
        run chown "$admin:$admin" "$mount_point/Photos" "$mount_point/Videos" \
            "$mount_point/Music" "$mount_point/Movies"
        # Put jellyfin in the admin's group so it can read media the admin
        # copies in; setgid on the folders makes new files inherit that
        # group. (The jellyfin user exists once the package is installed;
        # in dry-run the command is only printed.)
        if [[ "$dry" -eq 1 ]] || getent group "$admin" >/dev/null 2>&1; then
            run usermod -aG "$admin" jellyfin
        fi
        run chmod 2775 "$mount_point/Photos" "$mount_point/Videos" \
            "$mount_point/Music" "$mount_point/Movies"
    else
        warn "No admin user set; making the library folders world-readable instead."
        run chmod -R a+rX "$mount_point/Photos" "$mount_point/Videos" \
            "$mount_point/Music" "$mount_point/Movies"
    fi
    # Traverse permission on the mount itself, whatever the folders use.
    run chmod a+rX "$mount_point"

    # --- Service + firewall -------------------------------------------------
    run systemctl enable --now jellyfin.service
    # LAN only — the media stays inside the house. To reach it from outside
    # the network, use a VPN (Tailscale/WireGuard), never a port forward.
    run ufw allow from "$lan_subnet" to any port "$port" proto tcp \
        comment 'Jellyfin media server (LAN only)'

    state_set mediaserver_url "http://$lan_ip:$port"
    mark_installed mediaserver

    log "Jellyfin is installed. Set it up from any device on your network:"
    log "  1. Open http://$lan_ip:$port in a browser"
    log "  2. Pick a language, then create the admin account"
    log "  3. Add media libraries pointing at:"
    log "       $mount_point/Photos   (photos)"
    log "       $mount_point/Videos   (home videos)"
    log "       $mount_point/Music    (music)"
    log "       $mount_point/Movies   (movies)"
    log "  4. On your phone, install the free Jellyfin app and connect to"
    log "     http://$lan_ip:$port — or just keep using the browser"
    log "Media server module done."
}

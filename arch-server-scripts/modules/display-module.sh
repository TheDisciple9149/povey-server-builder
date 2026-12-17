# shellcheck shell=bash
# =============================================================================
# display-module.sh — optional desktop environment for the server console.
# Part of TheDisciple9149's Server Builder 1.0.0. Sourced by server-build.sh;
# sourcing this file only defines display_module() and executes nothing.
#
# WHAT IT DOES
#   Asks which desktop (if any) to install:
#     1) LXQt        — default and recommended: lightweight, leaves the most
#                      RAM and CPU free for Minecraft and Jellyfin.
#     2) Xfce        — also light, a bit more traditional.
#     3) KDE Plasma  — full-featured and heavier.
#     4) GNOME       — full-featured and heavier.
#     5) Headless    — no desktop at all; administer over SSH. A perfectly
#                      good choice for a server that lives in a closet.
#   Installs the desktop plus its display manager (SDDM for LXQt/KDE,
#   LightDM for Xfce, GDM for GNOME) and enables that service. The bundled
#   wallpaper and icon (server-images/default-wallpaper.jpg and icon.jpg)
#   are copied system-wide, and for LXQt the wallpaper is applied to the
#   admin user's config right away; on the other desktops the files are in
#   place to pick after first login.
#
# WHAT IT CHANGES: installed packages, the display-manager service,
# /usr/share/backgrounds/thedisciple9149-default-wallpaper.jpg,
# /usr/share/pixmaps/thedisciple9149-icon.jpg, and (LXQt) the admin user's
# ~/.config/lxqt and ~/.config/pcmanfm-qt files. Headless installs nothing
# graphical — it only records the choice, and still counts as installed so
# the updater does not ask again on every run.
# =============================================================================

display_module() {
    local dry=0
    if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-}" == "true" ]]; then
        dry=1
    fi
    local repo_dir="${REPO_DIR:-}"
    if [[ -z "$repo_dir" && -n "${SCRIPT_DIR:-}" ]]; then
        repo_dir="$(dirname "$SCRIPT_DIR")"
    fi
    local wallpaper_src="${repo_dir:+$repo_dir/}server-images/default-wallpaper.jpg"
    local icon_src="${repo_dir:+$repo_dir/}server-images/icon.jpg"
    local wallpaper_dest="/usr/share/backgrounds/thedisciple9149-default-wallpaper.jpg"
    local icon_dest="/usr/share/pixmaps/thedisciple9149-icon.jpg"

    log "Display module running."
    log "Which desktop should this server have?"
    log "  1) LXQt       (default, recommended — lightest, best for a server)"
    log "  2) Xfce       (light, traditional)"
    log "  3) KDE Plasma (full-featured, heavier)"
    log "  4) GNOME      (full-featured, heavier)"
    log "  5) Headless   (no desktop — SSH only)"

    local choice="" desktop=""
    while [[ -z "$desktop" ]]; do
        if ! read -rp "Desktop [1]: " choice; then
            choice=""
        fi
        case "${choice,,}" in
            ""|1|lxqt) desktop="lxqt" ;;
            2|xfce) desktop="xfce" ;;
            3|kde|plasma|"kde plasma") desktop="kde" ;;
            4|gnome) desktop="gnome" ;;
            5|headless|none) desktop="headless" ;;
            *)
                warn "Please enter 1-5 (or press Enter for LXQt)."
                # EOF on stdin: don't spin forever, take the default.
                if [[ ! -t 0 ]]; then
                    desktop="lxqt"
                fi
                ;;
        esac
    done

    if [[ "$desktop" == "headless" ]]; then
        log "Headless it is — no desktop, no display manager, SSH only."
        state_set display_choice "headless"
        mark_installed display
        log "Display module done (headless)."
        return 0
    fi

    if [[ "$dry" -eq 0 ]] && declare -F check_network >/dev/null; then
        check_network || warn "Network check failed; package install may fail."
    fi

    local dm_service=""
    case "$desktop" in
        lxqt)
            log "Installing LXQt with SDDM..."
            run pacman -S --needed --noconfirm xorg lxqt sddm qterminal firefox breeze-icons
            dm_service="sddm.service"
            ;;
        xfce)
            log "Installing Xfce with LightDM..."
            run pacman -S --needed --noconfirm xorg xfce4 xfce4-goodies \
                lightdm lightdm-gtk-greeter xfce4-terminal firefox
            dm_service="lightdm.service"
            ;;
        kde)
            log "Installing KDE Plasma with SDDM..."
            run pacman -S --needed --noconfirm xorg plasma sddm konsole firefox
            dm_service="sddm.service"
            ;;
        gnome)
            log "Installing GNOME with GDM..."
            run pacman -S --needed --noconfirm xorg gnome gdm firefox
            dm_service="gdm.service"
            ;;
    esac
    # Enable (but don't start) the login screen: it comes up on next boot,
    # so the rest of the builder keeps running in this console undisturbed.
    run systemctl enable "$dm_service"

    # --- Bundled wallpaper + icon -----------------------------------------
    local have_wallpaper=0
    run mkdir -p /usr/share/backgrounds /usr/share/pixmaps
    if [[ -f "$wallpaper_src" ]]; then
        run cp "$wallpaper_src" "$wallpaper_dest"
        have_wallpaper=1
    else
        warn "Wallpaper not found at $wallpaper_src; skipping it."
    fi
    if [[ -f "$icon_src" ]]; then
        run cp "$icon_src" "$icon_dest"
    else
        warn "Icon not found at $icon_src; skipping it."
    fi

    # --- Apply the wallpaper where that can be done before first login ----
    if [[ "$desktop" == "lxqt" && "$have_wallpaper" -eq 1 ]]; then
        local admin="${ADMIN_USER:-}"
        local home_dir=""
        if [[ -n "$admin" ]]; then
            home_dir="$(getent passwd "$admin" 2>/dev/null | cut -d: -f6 || true)"
            [[ -z "$home_dir" ]] && home_dir="/home/$admin"
        fi
        if [[ -n "$admin" && -n "$home_dir" ]]; then
            local user_config="$home_dir/.config"
            run mkdir -p "$user_config/lxqt" "$user_config/pcmanfm-qt/lxqt"
            # Only seed the LXQt theme/icon config if there isn't one yet,
            # so re-running never stomps on the user's own tweaks. In
            # dry-run, show what would be written either way.
            if [[ "$dry" -eq 1 || ! -f "$user_config/lxqt/lxqt.conf" ]]; then
                write_file "$user_config/lxqt/lxqt.conf" 0644 <<'EOF'
[General]
theme=dark
iconTheme=breeze
EOF
            else
                log "Keeping existing $user_config/lxqt/lxqt.conf."
            fi
            write_file "$user_config/pcmanfm-qt/lxqt/settings.conf" 0644 <<EOF
[Desktop]
WallpaperMode=stretch
BgColor=#000000
Wallpaper=$wallpaper_dest
EOF
            if [[ "$dry" -eq 1 ]] || id "$admin" >/dev/null 2>&1; then
                run chown -R "$admin:$admin" "$user_config/lxqt" "$user_config/pcmanfm-qt"
            fi
            log "LXQt wallpaper applied for $admin ($wallpaper_dest)."
        else
            warn "No admin user set; wallpaper copied to $wallpaper_dest but not applied."
        fi
    elif [[ "$have_wallpaper" -eq 1 ]]; then
        log "Wallpaper is at $wallpaper_dest — pick it in the desktop's"
        log "background settings after first login."
    fi

    state_set display_choice "$desktop"
    mark_installed display
    log "Desktop '$desktop' installed; $dm_service starts on next boot."
    log "Display module done."
}

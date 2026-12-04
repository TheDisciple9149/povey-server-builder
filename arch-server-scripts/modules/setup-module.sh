#!/usr/bin/env bash
# =============================================================================
# setup-module.sh — admin user + LXQt desktop.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   1. Installs sudo and enables the wheel group, so the admin user created
#      below can actually use it.
#   2. Creates a new user, or updates an existing one: sets the password
#      and adds the user to the wheel (admin) group.
#   3. Optionally installs the LXQt desktop (lightweight — leaves the most
#      RAM free for the server) with SDDM login, Firefox, and a terminal,
#      and applies a look: theme, icon theme, background color, wallpaper.
#      Defaults are dark theme, breeze icons, black background, and the
#      wallpaper in server-images/ next to this repo. Pick "custom" at the
#      prompt to choose your own.
#
# WHAT IT CHANGES: /etc/sudoers (wheel line), a user account, installed
# packages (sudo, xorg, lxqt, sddm, qterminal, firefox), the SDDM service,
# and the user's ~/.config/lxqt files. It sets $username, which later
# modules use as the server's admin/owner.
#
# NOTE: the LXQt theme and icon theme are only applied if they exist —
# a name that isn't installed falls back to the default, with a message.
# =============================================================================

set -euo pipefail

echo "Setup Module running."
sleep 1

# Set up sudo first, so any admin created below can actually use it.
run pacman -S --needed --noconfirm sudo
run sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers
visudo -c

echo "Existing users:"
getent passwd | awk -F: '$3 >= 1000 {print " - " $1}'

read -rp "Create a new user, or modify an existing one? (new/existing): " choice
read -rp "Username: " username

if ! [[ "$username" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "Invalid username. Use lowercase letters, numbers, _ and -."
    exit 1
fi

case "${choice,,}" in
    new)
        if id "$username" &>/dev/null; then
            echo "That user already exists."
            exit 1
        fi
        read -rsp "Password: " password
        echo
        if [[ -z "$password" ]]; then
            echo "Password can't be empty."
            exit 1
        fi
        run useradd -m -G wheel -s /bin/bash "$username"
        # chpasswd reads the password from stdin, so it can't go through
        # run() (a pipe into run would have no reader in dry-run mode).
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
            echo "[DRY-RUN] chpasswd (set password for $username)"
        else
            echo "$username:$password" | chpasswd
        fi
        echo "User $username created and added to wheel."
        ;;
    existing)
        if ! id "$username" &>/dev/null; then
            echo "No user named $username."
            exit 1
        fi
        read -rsp "New password (leave blank to keep the current one): " password
        echo
        if [[ -n "$password" ]]; then
            # See the note above: chpasswd takes piped input, so it gets
            # an explicit dry-run branch instead of going through run().
            if [[ "${DRY_RUN:-0}" == "1" ]]; then
                echo "[DRY-RUN] chpasswd (change password for $username)"
            else
                echo "$username:$password" | chpasswd
            fi
        fi
        run usermod -aG wheel "$username"
        echo "User $username updated and added to wheel."
        ;;
    *)
        echo "Answer new or existing."
        exit 1
        ;;
esac

# --- Desktop setup (LXQt) -------------------------------------------
# Change these to change the default look.
DEFAULT_THEME="dark"                    # an LXQt theme, see /usr/share/lxqt/themes/
DEFAULT_ICON_THEME="breeze"             # an icon theme, see /usr/share/icons/
DEFAULT_BG_COLOR="#000000"              # background color behind the wallpaper
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DEFAULT_WALLPAPER_SRC="$(echo "$REPO_DIR"/server-images/default-wallpaper.*)"
# Note: this section uses $username from the user section above.

read -rp "Install the LXQt desktop? (y/n): " install_desktop
if [[ "${install_desktop,,}" != "y" && "${install_desktop,,}" != "yes" ]]; then
    echo "Skipping desktop."
else
    run pacman -S --needed --noconfirm xorg lxqt sddm qterminal firefox
    run systemctl enable sddm.service

    read -rp "Use the default look, or customize it? (default/custom): " look_choice

    theme="$DEFAULT_THEME"
    icon_theme="$DEFAULT_ICON_THEME"
    bg_color="$DEFAULT_BG_COLOR"
    wallpaper_src="$DEFAULT_WALLPAPER_SRC"

    if [[ "${look_choice,,}" == "custom" ]]; then
        echo "Available themes:"
        ls /usr/share/lxqt/themes/
        read -rp "Theme (press Enter for $DEFAULT_THEME): " theme_input
        [[ -n "$theme_input" ]] && theme="$theme_input"

        echo "Available icon themes:"
        ls /usr/share/icons/
        read -rp "Icon theme (press Enter for $DEFAULT_ICON_THEME): " icon_input
        [[ -n "$icon_input" ]] && icon_theme="$icon_input"

        read -rp "Background color, hex like #1a1a2e (press Enter for $DEFAULT_BG_COLOR): " bg_input
        [[ -n "$bg_input" ]] && bg_color="$bg_input"

        read -rp "Wallpaper path (press Enter for the default wallpaper): " wallpaper_input
        if [[ -n "$wallpaper_input" ]]; then
            if [[ -f "$wallpaper_input" ]]; then
                wallpaper_src="$wallpaper_input"
            else
                echo "No file at $wallpaper_input, using the default wallpaper."
            fi
        fi
    fi

    # Fall back to the defaults if a typed name doesn't exist.
    [[ -d "/usr/share/lxqt/themes/$theme" ]] || { echo "No theme named $theme, using $DEFAULT_THEME."; theme="$DEFAULT_THEME"; }
    [[ -d "/usr/share/icons/$icon_theme" ]] || { echo "No icon theme named $icon_theme, using $DEFAULT_ICON_THEME."; icon_theme="$DEFAULT_ICON_THEME"; }

    # Install the wallpaper system-wide so the setting points at one known file.
    wallpaper_dest=""
    if [[ -f "$wallpaper_src" ]]; then
        run mkdir -p /usr/share/backgrounds
        wallpaper_dest="/usr/share/backgrounds/$(basename "$wallpaper_src")"
        run cp "$wallpaper_src" "$wallpaper_dest"
    else
        echo "Warning: default wallpaper not found, skipping wallpaper."
    fi

    # Apply the look to the user created earlier in this script.
    user_config="/home/$username/.config"
    run mkdir -p "$user_config/lxqt" "$user_config/pcmanfm-qt/lxqt"

    write_file "$user_config/lxqt/lxqt.conf" <<EOF
[General]
theme=$theme
iconTheme=$icon_theme
EOF

    write_file "$user_config/pcmanfm-qt/lxqt/settings.conf" <<EOF
[Desktop]
WallpaperMode=stretch
BgColor=$bg_color
EOF
    [[ -n "$wallpaper_dest" ]] && append_file "$user_config/pcmanfm-qt/lxqt/settings.conf" <<< "Wallpaper=$wallpaper_dest"

    run chown -R "$username:$username" "$user_config"
    echo "Desktop installed with the $theme theme."
fi

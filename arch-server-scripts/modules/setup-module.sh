#!/usr/bin/env bash
# Setup module — create or modify a user and make them an admin (wheel).

set -euo pipefail

echo "Setup Module running."
sleep 1

# Set up sudo first, so any admin created below can actually use it.
pacman -S --needed --noconfirm sudo
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers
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
        useradd -m -G wheel -s /bin/bash "$username"
        echo "$username:$password" | chpasswd
        echo "User $username created and added to wheel."
        ;;
    existing)
        if ! id "$username" &>/dev/null; then
            echo "No user named $username."
            exit 1
        fi
        read -rsp "New password (leave blank to keep the current one): " password
        echo
        [[ -n "$password" ]] && echo "$username:$password" | chpasswd
        usermod -aG wheel "$username"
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
    pacman -S --needed --noconfirm xorg lxqt sddm qterminal firefox
    systemctl enable sddm.service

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
        mkdir -p /usr/share/backgrounds
        wallpaper_dest="/usr/share/backgrounds/$(basename "$wallpaper_src")"
        cp "$wallpaper_src" "$wallpaper_dest"
    else
        echo "Warning: default wallpaper not found, skipping wallpaper."
    fi

    # Apply the look to the user created earlier in this script.
    user_config="/home/$username/.config"
    mkdir -p "$user_config/lxqt" "$user_config/pcmanfm-qt/lxqt"

    cat > "$user_config/lxqt/lxqt.conf" <<EOF
[General]
theme=$theme
iconTheme=$icon_theme
EOF

    cat > "$user_config/pcmanfm-qt/lxqt/settings.conf" <<EOF
[Desktop]
WallpaperMode=stretch
BgColor=$bg_color
EOF
    [[ -n "$wallpaper_dest" ]] && echo "Wallpaper=$wallpaper_dest" >> "$user_config/pcmanfm-qt/lxqt/settings.conf"

    chown -R "$username:$username" "$user_config"
    echo "Desktop installed with the $theme theme."
fi

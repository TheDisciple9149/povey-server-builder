#!/usr/bin/env bash
# =============================================================================
# modules/config-module.sh — admin user, base packages, firewall, SSH
# hardening, fail2ban, disk health, MOTD. Part of TheDisciple9149's Server
# Builder 1.0.0.
#
# Sourced by server-build.sh / serverupdate.sh; defines config_module() and
# executes nothing on source. Requires lib/common.sh to be sourced first.
# (This folds in the old setup module's user logic, minus the desktop —
# the display module owns the desktop choice now.)
#
# WHAT IT DOES
#   1. Detects the LAN subnet/IP and saves them (state + globals) for the
#      modules that open firewall ports later.
#   2. Admin user: prompt for a username, create it or update the existing
#      account, add it to wheel, enable wheel sudo, set a password.
#      Sets $ADMIN_USER.
#   3. Base packages: build tools, git, curl, rsync, htop, smartmontools,
#      mdadm, UFW, fail2ban, OpenSSH, Java 21 (Minecraft), jq, python3,
#      tmux, neovim, and friends.
#   4. UFW firewall: deny incoming by default; SSH from the LAN only;
#      Minecraft 25565 open (port-forward it on the router only with the
#      whitelist on); Jellyfin 8096 from the LAN only. RCON 25575 is
#      deliberately NOT opened — localhost tools only.
#   5. SSH hardening to key-only auth — but ONLY if a public key is already
#      installed for root or the admin user. No key yet? It skips the
#      hardening, prints ssh-copy-id instructions, and applies it on the
#      next run. Deliberate: key-only auth with no key = locked out.
#   6. fail2ban: bans IPs after 5 failed SSH logins in 10 minutes.
#   7. SMART disk health: weekly short test, monthly long test, on every
#      non-removable disk found at run time.
#   8. A short MOTD shown at login.
#
# WHAT IT CHANGES: a user account, /etc/sudoers.d/10-wheel, installed
# packages, UFW rules (enabled), /etc/ssh/sshd_config.d/10-home-server.conf
# (key permitting), /etc/fail2ban/jail.local, systemd units for SMART +
# smartd, /etc/motd, settings in $CONFIG_DIR/server.conf.
# Idempotent: safe to re-run; existing users/rules/files are updated in
# place, never duplicated.
# =============================================================================

config_module() {
    local mc_port=25565 jellyfin_port=8096
    local default_user username password key_found existing_users

    log ""
    log "=== Config: admin user, base packages, firewall, SSH ==="

    # --- LAN detection (saved for later modules) ----------------------------
    LAN_SUBNET="${LAN_SUBNET:-$(detect_lan_subnet)}"
    LAN_IP="${LAN_IP:-$(detect_lan_ip)}"
    if [[ -z "$LAN_SUBNET" ]]; then
        LAN_SUBNET="192.168.1.0/24"
        warn "could not detect the LAN subnet, using $LAN_SUBNET."
        warn "If your router uses a different range, fix lan_subnet in $CONFIG_DIR/server.conf and re-run."
    fi
    log "LAN subnet: $LAN_SUBNET   LAN IP: ${LAN_IP:-unknown}"
    state_set lan_subnet "$LAN_SUBNET"
    [[ -n "$LAN_IP" ]] && state_set lan_ip "$LAN_IP"

    # --- Admin user -----------------------------------------------------------
    # sudo first, so the admin created below can actually use it. Wheel is
    # enabled via a sudoers.d drop-in (idempotent, never edits /etc/sudoers).
    run pacman -S --needed --noconfirm sudo
    printf '%%wheel ALL=(ALL:ALL) ALL\n' | write_file /etc/sudoers.d/10-wheel 0440
    if [[ "$DRY_RUN" != "1" ]] && command -v visudo >/dev/null 2>&1; then
        visudo -c >/dev/null || die "sudoers check failed — fix /etc/sudoers.d/10-wheel before continuing."
    fi

    existing_users="$(getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 {print " - " $1}')"
    if [[ -n "$existing_users" ]]; then
        log "Existing users:"
        log "$existing_users"
    fi

    default_user="${ADMIN_USER:-$(state_get admin_user)}"
    if [[ -z "$default_user" && -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        default_user="$SUDO_USER"
    fi
    [[ -n "$default_user" ]] || default_user="admin"

    username="$(read_input "Admin username (created if new, updated if it exists)" "$default_user")"
    if ! [[ "$username" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
        die "invalid username '$username'. Use lowercase letters, numbers, _ and -."
    fi
    ADMIN_USER="$username"
    export ADMIN_USER

    if id "$username" >/dev/null 2>&1; then
        log "User $username already exists — updating it."
        run usermod -aG wheel "$username"
        if prompt_yes_no "Set a new password for $username?" N; then
            password="$(read_secret "New password for $username")"
            if [[ -z "$password" ]]; then
                warn "empty password — keeping the current one."
            elif [[ "$DRY_RUN" == "1" ]]; then
                log "[DRY-RUN] chpasswd (change password for $username)"
            else
                # chpasswd reads from stdin, so it cannot go through run()
                # (a pipe into run would have no reader in dry-run mode).
                printf '%s:%s\n' "$username" "$password" | chpasswd
            fi
            password=""
        fi
    else
        log "Creating user $username."
        password="$(read_secret "Password for $username")"
        if [[ -z "$password" && "$DRY_RUN" != "1" ]]; then
            die "password cannot be empty for a new user."
        fi
        run useradd -m -G wheel -s /bin/bash "$username"
        if [[ "$DRY_RUN" == "1" ]]; then
            log "[DRY-RUN] chpasswd (set password for $username)"
        else
            printf '%s:%s\n' "$username" "$password" | chpasswd
        fi
        password=""
        log "User $username created and added to wheel (sudo)."
    fi
    state_set admin_user "$ADMIN_USER"

    # --- Base packages --------------------------------------------------------
    log "Installing base packages..."
    run pacman -S --needed --noconfirm \
        base-devel git curl wget rsync htop iotop smartmontools \
        mdadm btrfs-progs dosfstools exfatprogs \
        ufw fail2ban openssh \
        jdk21-openjdk \
        jq python3 \
        tmux neovim man-db bash-completion \
        iw pciutils usbutils

    # --- Firewall (UFW) -------------------------------------------------------
    # No `ufw reset`: re-running config must not wipe rules other modules
    # added. UFW itself skips rules that already exist, so this is idempotent.
    log "Configuring UFW firewall..."
    run ufw default deny incoming
    run ufw default allow outgoing
    # SSH: LAN only. Need it from outside? Use a VPN (Tailscale/WireGuard) —
    # do NOT open port 22 to the internet.
    run ufw allow from "$LAN_SUBNET" to any port 22 proto tcp comment 'SSH from LAN only'
    # Minecraft: open; reachable from the world ONLY if you port-forward
    # 25565 on your router AND use the whitelist (see server.properties).
    run ufw allow "$mc_port"/tcp comment 'Minecraft server'
    # Jellyfin: LAN only — phone, laptop, any browser on the home network.
    run ufw allow from "$LAN_SUBNET" to any port "$jellyfin_port" proto tcp comment 'Jellyfin from LAN only'
    # RCON (25575) is deliberately NOT opened — localhost tools only.
    run ufw --force enable
    if [[ "$DRY_RUN" == "1" ]]; then
        log "[DRY-RUN] would show: ufw status verbose"
    else
        ufw status verbose
    fi

    # --- SSH hardening --------------------------------------------------------
    log "Hardening SSH..."
    key_found=0
    [[ -s /root/.ssh/authorized_keys ]] && key_found=1
    if [[ -s "/home/$ADMIN_USER/.ssh/authorized_keys" ]]; then
        key_found=1
    fi

    if [[ "$key_found" -eq 1 ]]; then
        # Arch's sshd_config includes sshd_config.d/*.conf by default.
        write_file /etc/ssh/sshd_config.d/10-home-server.conf 0644 <<'EOF'
# Home-server SSH hardening. Key-only auth; no root login; no password auth.
PermitRootLogin no
PasswordAuthentication no
PubkeyAuthentication yes
ChallengeResponseAuthentication no
UsePAM yes
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
EOF
        log "SSH key found — enabling sshd with key-only auth."
        run systemctl enable sshd.service
        if ! run systemctl restart sshd.service; then
            warn "sshd restart failed — check 'systemctl status sshd' before logging out."
        fi
    else
        warn "no SSH public key found for root or $ADMIN_USER — skipping key-only hardening for now."
        log "Install a key first, then re-run and it will apply:"
        log "  ssh-copy-id $ADMIN_USER@${LAN_IP:-<server-ip>}   (from your PC, while password auth still works)"
        log "Then test login in a NEW session before closing the old one."
        run systemctl enable --now sshd.service
    fi

    # --- fail2ban -------------------------------------------------------------
    write_file /etc/fail2ban/jail.local 0644 <<'EOF'
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
[sshd]
enabled = true
EOF
    run systemctl enable --now fail2ban.service

    # --- Disk health (SMART) --------------------------------------------------
    # The helper lists disks at run time, so drives added later are covered too.
    write_file /usr/local/bin/smart-test.sh 0755 <<'EOF'
#!/usr/bin/env bash
# Run a SMART self-test ($1 = short|long) on every non-removable disk.
MODE="${1:-short}"
for d in $(lsblk -dn -o NAME,TYPE,RM | awk '$2=="disk" && $3=="0" {print "/dev/"$1}'); do
    echo "SMART $MODE test on $d"
    smartctl -t "$MODE" "$d" || true
done
EOF

    write_file /etc/systemd/system/smart-short.service 0644 <<'EOF'
[Unit]
Description=Weekly SMART short test on all disks
[Service]
Type=oneshot
ExecStart=/usr/local/bin/smart-test.sh short
EOF
    write_file /etc/systemd/system/smart-short.timer 0644 <<'EOF'
[Unit]
Description=Weekly SMART short test
[Timer]
OnCalendar=Sun 03:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    write_file /etc/systemd/system/smart-long.service 0644 <<'EOF'
[Unit]
Description=Monthly SMART long test on all disks
[Service]
Type=oneshot
ExecStart=/usr/local/bin/smart-test.sh long
EOF
    write_file /etc/systemd/system/smart-long.timer 0644 <<'EOF'
[Unit]
Description=Monthly SMART long test (first Sunday)
[Timer]
OnCalendar=Sun *-*-1..7 04:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    run systemctl daemon-reload
    run systemctl enable --now smart-short.timer smart-long.timer
    if ! run systemctl enable --now smartd.service; then
        warn "smartd did not start (no SMART-capable disks?) — the timers still cover testing."
    fi

    # --- MOTD -----------------------------------------------------------------
    write_file /etc/motd 0644 <<'EOF'
Home server — Arch Linux, built with TheDisciple9149's Server Builder.
Status: serverstatus    Update / add modules: serverupdate
Media: /mnt/media (Jellyfin on port 8096, LAN only). Minecraft: port 25565.
RAID is not a backup — keep a copy off-site.
EOF

    mark_installed config
    log "Config module done. Admin user: $ADMIN_USER"
    return 0
}

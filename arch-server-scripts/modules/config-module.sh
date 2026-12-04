#!/usr/bin/env bash
# =============================================================================
# config-module.sh — base packages, firewall, SSH hardening, disk health.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   1. Installs the base toolset: build tools, git, curl, rsync, htop,
#      smartmontools, mdadm, UFW, fail2ban, OpenSSH, Java 21, tmux, neovim.
#   2. Configures the UFW firewall: deny incoming by default, SSH from the
#      LAN only, Minecraft port 25565 open. (RCON port 25575 is deliberately
#      NOT opened — localhost tools only.)
#   3. Hardens SSH to key-only auth — but ONLY if a public key is already
#      installed for root or the admin user. No key yet? It skips the
#      hardening, prints ssh-copy-id instructions, and applies it on the
#      next run. This is deliberate: key-only auth with no key = locked out.
#   4. Sets up fail2ban (bans IPs after 5 failed SSH logins in 10 minutes).
#   5. Sets up SMART disk health: weekly short test, monthly long test,
#      on every non-removable disk found at run time.
#   6. Writes a short MOTD shown at login.
#
# WHAT IT CHANGES: installed packages, UFW rules (enabled), /etc/ssh/
# sshd_config.d/10-home-server.conf, /etc/fail2ban/jail.local, systemd
# units for SMART + smartd, /etc/motd. It sets $LAN_SUBNET, which the
# media module reuses for its firewall rule.
# =============================================================================

set -euo pipefail

echo "Config module running."
sleep 1

MC_PORT="25565"

# --- Base packages --------------------------------------------------------
echo "Installing base packages..."
run pacman -Syu --noconfirm
run pacman -S --needed --noconfirm \
    base-devel git curl wget rsync htop iotop smartmontools \
    mdadm btrfs-progs dosfstools exfatprogs \
    ufw fail2ban openssh \
    jdk21-openjdk \
    tmux neovim man-db bash-completion \
    python3 iw

# --- Firewall (UFW) -------------------------------------------------------
echo "Configuring UFW firewall..."
# Find our LAN subnet from the connected network (e.g. 192.168.1.0/24).
LAN_SUBNET="$(ip -o -f inet route show scope link 2>/dev/null | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1; exit}' || true)"
if [[ -z "$LAN_SUBNET" ]]; then
    LAN_SUBNET="192.168.1.0/24"
    echo "Could not detect the LAN subnet, using $LAN_SUBNET — change it if your router uses a different range."
fi
echo "LAN subnet: $LAN_SUBNET"

run ufw --force reset
run ufw default deny incoming
run ufw default allow outgoing
# SSH: LAN only. Need it from outside? Use a VPN (Tailscale/WireGuard) —
# do NOT open port 22 to the internet.
run ufw allow from "$LAN_SUBNET" to any port 22 proto tcp comment 'SSH from LAN only'
# Minecraft: open to the LAN; open to the world ONLY if you port-forward
# 25565 on your router AND use the whitelist (see server.properties).
run ufw allow "$MC_PORT"/tcp comment 'Minecraft server'
# RCON (25575) is deliberately NOT opened — localhost tools only.
run ufw --force enable
# Read-only status print. Skipped in dry-run: UFW was never installed or
# enabled there, so the real command would fail for a rehearsal-only reason.
if [[ "${DRY_RUN:-0}" == "1" ]]; then
    echo "[DRY-RUN] would show: ufw status verbose"
else
    ufw status verbose
fi

# --- SSH hardening --------------------------------------------------------
echo "Hardening SSH..."
# Key-only auth locks you out if no key exists, so only apply it once a
# public key is actually installed. No key yet? This module skips the
# hardening and tells you how to add one — re-run the script after that
# and it will apply on the next run.
KEY_FOUND=0
[[ -s /root/.ssh/authorized_keys ]] && KEY_FOUND=1
if [[ -n "${username:-}" && -s "/home/$username/.ssh/authorized_keys" ]]; then
    KEY_FOUND=1
fi

if [[ "$KEY_FOUND" -eq 1 ]]; then
    # Back up the original config first (idempotent: only once).
    [ -f /etc/ssh/sshd_config.orig ] || run cp /etc/ssh/sshd_config /etc/ssh/sshd_config.orig
    write_file /etc/ssh/sshd_config.d/10-home-server.conf <<'EOF'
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
    echo "SSH key found — restarting sshd with key-only auth."
    run systemctl enable sshd.service
    run systemctl restart sshd.service || echo "WARNING: sshd restart failed — check 'systemctl status sshd'."
else
    echo "WARNING: no SSH public key found for any user — skipping key-only hardening for now."
    echo "Install a key first, then re-run the script and it will apply:"
    echo "  ssh-copy-id <your-user>@<server-ip>   (from your PC, while password auth still works)"
    echo "Then test login in a NEW session before closing the old one."
    run systemctl enable sshd.service
fi

# fail2ban: bans IPs after repeated failed SSH logins.
write_file /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
[sshd]
enabled = true
EOF
run systemctl enable --now fail2ban.service

# --- Disk health (SMART) --------------------------------------------------
# Weekly short self-test, monthly long self-test, on every non-removable disk.
# The helper lists disks at run time, so drives added later are covered too.
write_file /usr/local/bin/smart-test.sh <<'EOF'
#!/usr/bin/env bash
# Run a SMART self-test ($1 = short|long) on every non-removable disk.
MODE="${1:-short}"
for d in $(lsblk -dn -o NAME,TYPE,RM | awk '$2=="disk" && $3=="0" {print "/dev/"$1}'); do
    echo "SMART $MODE test on $d"
    smartctl -t "$MODE" "$d" || true
done
EOF
run chmod +x /usr/local/bin/smart-test.sh

write_file /etc/systemd/system/smart-short.service <<'EOF'
[Unit]
Description=Weekly SMART short test on all disks
[Service]
Type=oneshot
ExecStart=/usr/local/bin/smart-test.sh short
EOF
write_file /etc/systemd/system/smart-short.timer <<'EOF'
[Unit]
Description=Weekly SMART short test
[Timer]
OnCalendar=Sun 03:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
write_file /etc/systemd/system/smart-long.service <<'EOF'
[Unit]
Description=Monthly SMART long test on all disks
[Service]
Type=oneshot
ExecStart=/usr/local/bin/smart-test.sh long
EOF
write_file /etc/systemd/system/smart-long.timer <<'EOF'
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
run systemctl enable --now smartd.service || true

# --- MOTD -----------------------------------------------------------------
write_file /etc/motd <<'EOF'
Home server — Arch Linux. Media: /mnt/media. Minecraft: systemctl status minecraft-server
Backups run daily at 04:00. RAID is not a backup — copy off-site weekly.
Live dashboard: poveyserverstatus
EOF

echo "Config module done."

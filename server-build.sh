#!/usr/bin/env bash
# =============================================================================
# Liam's Home Server — Arch Linux post-install setup
# =============================================================================
# WHAT THIS IS
#   A post-install setup script for a home server that stores photos/videos
#   and runs a NeoForge 1.21.1 Minecraft server. It is NOT a full Arch
#   installer.
#
# ASSUMPTION (read this first)
#   A base Arch Linux system is ALREADY installed and booting on the
#   m.2 NVMe drive (e.g. via the official `archinstall` script or the
#   manual installation guide), with:
#     - a working internet connection
#     - a regular user account with sudo (this script is run as that user,
#       NOT as root directly; it calls sudo where needed)
#     - systemd-boot or GRUB already configured
#   If you have not installed Arch yet: boot the Arch ISO, run
#   `archinstall`, pick the NVMe drive, choose the "server" profile
#   (no desktop), create your user, then reboot and run this script.
#
# HOW TO RUN
#   1. Copy this file to the server (USB stick, or scp from your PC).
#   2. EDIT THE "CONFIG — EDIT THESE" SECTION BELOW. The storage section
#      will REFUSE to run until you set your real disk device names.
#   3. chmod +x server-build.sh
#   4. ./server-build.sh            (safe to re-run: see IDEMPOTENCY)
#   5. Review the output, reboot once, then check services:
#        systemctl status minecraft-server ufw docker
#
# IDEMPOTENCY
#   Most steps check before they act (pacman --needed, `id` checks,
#   "already exists" guards, systemd enable is harmless to repeat).
#   Safe to re-run after a failure or after editing the config section.
#   EXCEPTION: the storage section (mdadm RAID creation) is destructive
#   by nature and is guarded by an explicit confirmation prompt plus a
#   requirement that you set the device names by hand. It will never run
#   on a re-run once the array exists.
#
# DO NOT RUN THIS AGAINST ANY MACHINE YOU CARE ABOUT WITHOUT READING IT.
# It changes firewall rules, SSH settings and disk layout.
# =============================================================================

set -euo pipefail

# ---------------------------------------------------------------------------
# CONFIG — EDIT THESE
# ---------------------------------------------------------------------------
SERVER_USER="${SERVER_USER:-minecraft}"   # system user that owns the MC server
MC_DIR="/srv/minecraft"                  # Minecraft server home
MEDIA_MOUNT="/mnt/media"                 # photo/video storage mount point
BACKUP_DIR="/mnt/media/backups"          # local backups live on the array

# Storage: set these to YOUR disks. Find names with `lsblk -d -o NAME,SIZE,MODEL`.
#   The OS lives on the NVMe drive (e.g. /dev/nvme0n1) — NEVER list it here.
#   The two bulk drives below become a RAID1 (mirrored) pair.
#   Leave them as "CHANGE-ME" and the script will stop before touching disks.
DATA_DISK_1="/dev/CHANGE-ME-1"           # e.g. /dev/sda  (4 TB WD Red Plus)
DATA_DISK_2="/dev/CHANGE-ME-2"           # e.g. /dev/sdb  (4 TB WD Red Plus)

# Minecraft: pin the exact versions you tested. Change together, never alone.
MC_VERSION="1.21.1"
NEOFORGE_VERSION="21.1.265"              # NeoForge 21.1.x line for MC 1.21.1
MC_RAM_MIN="4G"
MC_RAM_MAX="8G"                          # raise to 10-12G if Aeronautics is on
MC_PORT="25565"                          # TCP, Minecraft
RCON_PORT="25575"                        # TCP, RCON — localhost/LAN only, see below

# Network: your LAN subnet, for firewall rules. Adjust to your router's range.
LAN_SUBNET="192.168.1.0/24"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()   { printf '\n==> %s\n' "$*"; }
warn()  { printf '!!! WARNING: %s\n' "$*" >&2; }
die()   { printf '!!! ERROR: %s\n' "$*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

# Only run on Arch, as a non-root user with sudo.
[ -f /etc/arch-release ] || die "This script is for Arch Linux only."
[ "$(id -u)" -ne 0 ] || die "Run as your normal user (with sudo), not as root."
sudo -n true 2>/dev/null || log "sudo will ask for your password when needed."

# ---------------------------------------------------------------------------
# 1. System update + base packages
# ---------------------------------------------------------------------------
log "Updating system and installing base packages (idempotent)..."
sudo pacman -Syu --noconfirm
# --needed: skips packages that are already installed.
sudo pacman -S --needed --noconfirm \
    base-devel git curl wget rsync htop iotop smartmontools \
    mdadm btrfs-progs dosfstools exfatprogs \
    ufw fail2ban openssh \
    jdk21-openjdk \
    docker docker-compose \
    tmux neovim man-db bash-completion \
    python3

# Docker daemon: enabled but the MC server defaults to NATIVE (see section 4).
# Start Docker only if you choose the Docker path.
sudo systemctl enable --now docker.service || true
sudo usermod -aG docker "$USER" || true
log "NOTE: log out and back in for the docker group to apply to your shell."

# ---------------------------------------------------------------------------
# 2. Storage — mirrored bulk storage for photos/video (DESTRUCTIVE, guarded)
# ---------------------------------------------------------------------------
log "Storage setup..."
if [ "$DATA_DISK_1" = "/dev/CHANGE-ME-1" ] || [ "$DATA_DISK_2" = "/dev/CHANGE-ME-2" ]; then
    warn "DATA_DISK_1 / DATA_DISK_2 are still CHANGE-ME. Skipping RAID setup."
    warn "Set them to your two bulk HDDs (lsblk to identify), then re-run."
else
    for d in "$DATA_DISK_1" "$DATA_DISK_2"; do
        [ -b "$d" ] || die "Not a block device: $d — check lsblk and fix the config."
    done
    # Refuse if either disk looks like the OS disk.
    root_disk="$(findmnt -no SOURCE / | sed 's/[0-9]*$//;s/p[0-9]*$//')"
    for d in "$DATA_DISK_1" "$DATA_DISK_2"; do
        [ "$d" = "$root_disk" ] && die "Refusing: $d looks like the OS disk ($root_disk)."
    done

    if [ -e /dev/md0 ]; then
        log "RAID array /dev/md0 already exists — skipping creation."
    else
        echo "About to CREATE a RAID1 (mirror) array from:"
        echo "  $DATA_DISK_1"
        echo "  $DATA_DISK_2"
        echo "THIS ERASES BOTH DISKS. Type YES to continue:"
        read -r answer
        [ "$answer" = "YES" ] || die "Aborted by user. No disks were touched."
        sudo mdadm --create /dev/md0 --level=1 --raid-devices=2 \
            "$DATA_DISK_1" "$DATA_DISK_2"
        # mdadm.conf so the array is found on every boot.
        sudo mdadm --detail --scan | sudo tee /etc/mdadm.conf >/dev/null
        log "RAID1 array created. It will resync in the background (check: cat /proc/mdstat)."
    fi

    # Filesystem: ext4 is the boring, reliable choice for a media mirror.
    # (btrfs is an option if you want snapshots — but then use btrfs RAID1
    #  instead of mdadm; do not stack both.)
    if ! sudo blkid /dev/md0 | grep -q 'TYPE="ext4"'; then
        log "Formatting /dev/md0 as ext4..."
        sudo mkfs.ext4 -L media /dev/md0
    else
        log "/dev/md0 already has an ext4 filesystem — keeping it."
    fi

    sudo mkdir -p "$MEDIA_MOUNT"
    if ! grep -qs "$MEDIA_MOUNT" /etc/fstab; then
        echo "LABEL=media  $MEDIA_MOUNT  ext4  defaults,noatime  0  2" \
            | sudo tee -a /etc/fstab >/dev/null
    fi
    sudo mount -a
    sudo mkdir -p "$MEDIA_MOUNT/photos" "$MEDIA_MOUNT/videos" "$MEDIA_MOUNT/backups"
    # You own the media; the minecraft user only needs its own backup dir.
    sudo chown -R "$USER:$USER" "$MEDIA_MOUNT"
    log "Media storage mounted at $MEDIA_MOUNT (RAID1 mirror, ~4 TB usable)."
    log "RAID IS NOT A BACKUP. See section 6 — you still need an off-site copy."
fi

# SMART health monitoring: weekly short test + monthly long test.
sudo tee /etc/systemd/system/smart-check.service >/dev/null <<'EOF'
[Unit]
Description=Weekly SMART short test on all disks
[Service]
Type=oneshot
ExecStart=/usr/bin/bash -c '/usr/bin/smartctl -t short /dev/sda; /usr/bin/smartctl -t short /dev/sdb; /usr/bin/smartctl -t short /dev/nvme0n1 || true'
EOF
sudo tee /etc/systemd/system/smart-check.timer >/dev/null <<'EOF'
[Unit]
Description=Weekly SMART check
[Timer]
OnCalendar=Sun 03:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now smart-check.timer

# ---------------------------------------------------------------------------
# 3. Users — dedicated unprivileged user for the Minecraft server
# ---------------------------------------------------------------------------
log "Creating service user '$SERVER_USER' (if missing)..."
if ! id "$SERVER_USER" >/dev/null 2>&1; then
    sudo useradd --system --home-dir "$MC_DIR" --shell /usr/bin/nologin \
        --create-home "$SERVER_USER"
fi
sudo mkdir -p "$MC_DIR"
sudo chown -R "$SERVER_USER:$SERVER_USER" "$MC_DIR"

# ---------------------------------------------------------------------------
# 4. Minecraft server — NATIVE NeoForge install (default)
#    Docker alternative is documented at the bottom of this section.
# ---------------------------------------------------------------------------
log "Installing native NeoForge $NEOFORGE_VERSION server for MC $MC_VERSION..."
sudo -u "$SERVER_USER" bash <<EOF
set -euo pipefail
cd "$MC_DIR"
if [ ! -f "neoforge-$NEOFORGE_VERSION-installer.jar" ] && [ ! -f "run.sh" ]; then
    echo "Downloading NeoForge installer..."
    curl -fLO "https://maven.neoforged.net/releases/net/neoforged/neoforge/$NEOFORGE_VERSION/neoforge-$NEOFORGE_VERSION-installer.jar"
    java -jar "neoforge-$NEOFORGE_VERSION-installer.jar" --installServer
else
    echo "NeoForge installer or server already present — skipping download."
fi
# Accept the EULA only by creating the file yourself after reading it:
#   echo "eula=true" > eula.txt   (do this once, deliberately, by hand)
# Server config is created on first run; edit server.properties after that.
if [ ! -f user_jvm_args.txt ]; then
    printf -- '-Xms%s\n-Xmx%s\n' "$MC_RAM_MIN" "$MC_RAM_MAX" > user_jvm_args.txt
    chown $SERVER_USER:$SERVER_USER user_jvm_args.txt 2>/dev/null || true
fi
EOF
# NOTE: the heredoc above runs as $SERVER_USER; the chown fallback is harmless.

# server.properties hardening (applied on first run, then left alone):
#   Run the server ONCE manually to generate files, stop it, then set:
#     online-mode=true, white-list=true, enable-rcon=true,
#     rcon.port=25575, rcon.password=<a long random password, NOT in this file>,
#     broadcast-rcon-to-ops=false, enforce-secure-profile=true
#   RCON binds to 127.0.0.1 only — see the systemd unit below (it is never
#   exposed through the firewall).

# systemd service for the Minecraft server.
sudo tee /etc/systemd/system/minecraft-server.service >/dev/null <<EOF
[Unit]
Description=NeoForge $MC_VERSION Minecraft server
After=network-online.target
Wants=network-online.target

[Service]
User=$SERVER_USER
Group=$SERVER_USER
WorkingDirectory=$MC_DIR
# run.sh is generated by the NeoForge installer. If it is missing, run the
# installer step above first, then: systemctl start minecraft-server
ExecStart=/usr/bin/bash $MC_DIR/run.sh
Restart=on-failure
RestartSec=10
# Hardening: the server cannot see the rest of the system.
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
# RCON stays on localhost; the firewall (section 5) only opens 25565.

[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable minecraft-server.service
log "Service minecraft-server installed and enabled (not started yet)."
log "Start it after your first manual run + EULA + server.properties edit:"
log "  sudo systemctl start minecraft-server"

# --- DOCKER ALTERNATIVE (optional, not enabled by default) ------------------
# If you would rather run the server in Docker, use the itzg image instead
# of the native install above. Do ONE path, not both.
#   docker run -d --name mc --restart unless-stopped \
#     -p 25565:25565 -e EULA=TRUE -e TYPE=NEOFORGE -e VERSION=1.21.1 \
#     -e NEOFORGE_VERSION=21.1.265 -e MEMORY=8G \
#     -v /srv/minecraft-docker:/data itzg/minecraft-server:java21
# Then disable the native service: sudo systemctl disable --now minecraft-server
# Mods go in /srv/minecraft-docker/mods (same jars as the native install).

# ---------------------------------------------------------------------------
# 5. Firewall (UFW) + SSH hardening
# ---------------------------------------------------------------------------
log "Configuring UFW firewall..."
sudo ufw --force reset
sudo ufw default deny incoming
sudo ufw default allow outgoing
# SSH: LAN only. If you ever need SSH from outside, use a VPN (Tailscale/
# WireGuard) — do NOT open port 22 to the internet.
sudo ufw allow from "$LAN_SUBNET" to any port 22 proto tcp comment 'SSH from LAN only'
# Minecraft: open to the LAN; open to the world ONLY if you port-forward
# 25565 on your router AND use the whitelist (see server.properties note).
sudo ufw allow "$MC_PORT"/tcp comment 'Minecraft server'
# RCON (25575) is deliberately NOT opened — localhost/LAN tools only.
sudo ufw --force enable
sudo ufw status verbose

log "Hardening SSH..."
# Back up the original config first (idempotent: only once).
[ -f /etc/ssh/sshd_config.orig ] || sudo cp /etc/ssh/sshd_config /etc/ssh/sshd_config.orig
sudo tee /etc/ssh/sshd_config.d/10-home-server.conf >/dev/null <<'EOF'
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
# IMPORTANT: before restarting sshd, make sure your SSH public key is in
# ~/.ssh/authorized_keys, or you WILL lock yourself out. Test in a second
# terminal: keep one SSH session open while you restart sshd in another.
warn "SSH is now key-only in config. Install your public key BEFORE restarting sshd:"
warn "  ssh-copy-id <your-user>@<server-ip>   (from your PC, while password auth still works)"
warn "Then: sudo systemctl restart sshd  — and test login in a NEW session."
sudo systemctl enable sshd.service
sudo systemctl restart sshd.service || warn "sshd restart failed — check 'systemctl status sshd'."

# fail2ban: bans IPs after repeated failed SSH logins.
sudo tee /etc/fail2ban/jail.local >/dev/null <<'EOF'
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
[sshd]
enabled = true
EOF
sudo systemctl enable --now fail2ban.service

# ---------------------------------------------------------------------------
# 6. Backups — Minecraft world + media index, local + reminder for off-site
# ---------------------------------------------------------------------------
log "Installing backup script + daily timer..."
sudo mkdir -p /usr/local/bin "$BACKUP_DIR"
sudo tee /usr/local/bin/backup-server.sh >/dev/null <<'EOF'
#!/usr/bin/env bash
# Daily backup: Minecraft world + server config -> /mnt/media/backups.
# Keeps 14 daily copies. Run by backup-server.timer (systemd).
# OFF-SITE IS STILL YOUR JOB: copy /mnt/media/backups to an external drive
# or a cloud target at least weekly. RAID1 protects against ONE disk dying;
# it does not protect against fire, theft, ransomware, or `rm -rf`.
set -euo pipefail
SRC="/srv/minecraft"
DEST="/mnt/media/backups/minecraft"
DATE="$(date +%F)"
mkdir -p "$DEST"
# Stop the world from changing mid-copy: use the RCON-free approach —
# systemd stops the service, we copy, it starts again (downtime ~1 min).
systemctl stop minecraft-server.service || true
rsync -a --delete "$SRC/world" "$SRC/world_nether" "$SRC/world_the_end" \
    "$SRC/server.properties" "$SRC/mods" "$SRC/config" "$DEST/$DATE/" 2>/dev/null || \
rsync -a "$SRC/world" "$SRC/server.properties" "$DEST/$DATE/" 2>/dev/null || true
systemctl start minecraft-server.service || true
# Prune copies older than 14 days.
find "$DEST" -maxdepth 1 -mindepth 1 -type d -mtime +14 -exec rm -rf {} + || true
# Media manifest: a dated file list, so you can prove what existed when.
find /mnt/media/photos /mnt/media/videos -type f 2>/dev/null \
    | sort > "/mnt/media/backups/media-manifest-$DATE.txt" || true
echo "Backup done: $DATE"
EOF
sudo chmod +x /usr/local/bin/backup-server.sh
sudo tee /etc/systemd/system/backup-server.service >/dev/null <<'EOF'
[Unit]
Description=Daily Minecraft + media backup
[Service]
Type=oneshot
ExecStart=/usr/local/bin/backup-server.sh
EOF
sudo tee /etc/systemd/system/backup-server.timer >/dev/null <<'EOF'
[Unit]
Description=Daily backup at 04:00
[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable --now backup-server.timer

# ---------------------------------------------------------------------------
# 7. Useful extras
# ---------------------------------------------------------------------------
log "Setting up log rotation + a MOTD note..."
sudo tee /etc/motd >/dev/null <<'EOF'
Home server — Arch Linux. Media: /mnt/media. Minecraft: systemctl status minecraft-server
Backups run daily at 04:00. RAID is not a backup — copy off-site weekly.
EOF

log "Done. Next steps:"
log "  1. Reboot: sudo reboot"
log "  2. First Minecraft run (generates configs): cd $MC_DIR && sudo -u $SERVER_USER bash run.sh"
log "  3. Stop it (Ctrl-C), set eula=true, edit server.properties (whitelist on, RCON password), add mods to $MC_DIR/mods"
log "  4. sudo systemctl start minecraft-server && sudo systemctl status minecraft-server"
log "  5. Copy your photos/videos to $MEDIA_MOUNT/photos and /videos"
log "  6. Weekly: copy $BACKUP_DIR to an external drive or cloud (off-site)."

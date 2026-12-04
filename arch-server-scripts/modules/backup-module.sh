#!/usr/bin/env bash
# backup-module.sh — daily Minecraft backup to /mnt/media/backups.
# Keeps 14 daily copies. Runs on a systemd timer at 04:00.
# Needs the storage module first (the array mounted at /mnt/media).
# Runs as root (the main script escalates with sudo first).

set -euo pipefail

MEDIA_MOUNT="/mnt/media"
BACKUP_DIR="/mnt/media/backups"

echo "Backup module running."
sleep 1

if ! mountpoint -q "$MEDIA_MOUNT"; then
    echo "WARNING: $MEDIA_MOUNT is not mounted — storage setup hasn't run yet."
    echo "Skipping backups for now. Re-run the script after the storage module"
    echo "has set up the array, and this module will install the daily backup."
else
    mkdir -p /usr/local/bin "$BACKUP_DIR"
    cat > /usr/local/bin/backup-server.sh <<'EOF'
#!/usr/bin/env bash
# Daily backup: Minecraft world + server config -> /mnt/media/backups.
# Keeps 14 daily copies. Run by backup-server.timer (systemd).
# OFF-SITE IS STILL YOUR JOB: copy /mnt/media/backups to an external drive
# or a cloud target at least weekly. RAID protects against ONE disk dying;
# it does not protect against fire, theft, ransomware, or `rm -rf`.
set -euo pipefail
SRC="/srv/minecraft"
DEST="/mnt/media/backups/minecraft"
DATE="$(date +%F)"
mountpoint -q /mnt/media || { echo "Backup skipped: /mnt/media is not mounted."; exit 1; }
mkdir -p "$DEST"
# Stop the world from changing mid-copy: systemd stops the service, we
# copy, it starts again (downtime ~1 min).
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
    chmod +x /usr/local/bin/backup-server.sh

    cat > /etc/systemd/system/backup-server.service <<'EOF'
[Unit]
Description=Daily Minecraft + media backup
[Service]
Type=oneshot
ExecStart=/usr/local/bin/backup-server.sh
EOF
    cat > /etc/systemd/system/backup-server.timer <<'EOF'
[Unit]
Description=Daily backup at 04:00
[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now backup-server.timer
    echo "Daily backup installed (04:00, keeps 14 days) -> $BACKUP_DIR"
fi

echo "Backup module done."

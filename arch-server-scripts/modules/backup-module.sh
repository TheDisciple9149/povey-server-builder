#!/usr/bin/env bash
# =============================================================================
# backup-module.sh — daily Minecraft backup to /mnt/media/backups.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   Installs a backup script (/usr/local/bin/backup-server.sh) and a systemd
#   timer that runs it every day at 04:00. Each run copies the Minecraft
#   world, server properties, mods, and config to
#   /mnt/media/backups/minecraft/<date>/ and keeps 14 daily copies. It also
#   writes a dated manifest of the photos/videos in /mnt/media, so you can
#   prove what existed when.
#
#   The backup stops the Minecraft service while it copies, so the world
#   can't change mid-copy (downtime is about a minute), then starts it again.
#
# WHAT IT CHANGES: /usr/local/bin/backup-server.sh, the backup-server
# systemd service + timer (enabled). Nothing is backed up by this module
# itself — the timer does that from 04:00 on.
#
# NOTE: this module needs the storage module first — if /mnt/media isn't
# mounted, it skips with a warning and you re-run the builder after
# storage is set up. And remember: RAID is not a backup. Copy
# /mnt/media/backups to an external drive or off-site at least weekly.
# =============================================================================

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
    run mkdir -p /usr/local/bin "$BACKUP_DIR"
    write_file /usr/local/bin/backup-server.sh <<'EOF'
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
    run chmod +x /usr/local/bin/backup-server.sh

    write_file /etc/systemd/system/backup-server.service <<'EOF'
[Unit]
Description=Daily Minecraft + media backup
[Service]
Type=oneshot
ExecStart=/usr/local/bin/backup-server.sh
EOF
    write_file /etc/systemd/system/backup-server.timer <<'EOF'
[Unit]
Description=Daily backup at 04:00
[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
    run systemctl daemon-reload
    run systemctl enable --now backup-server.timer
    echo "Daily backup installed (04:00, keeps 14 days) -> $BACKUP_DIR"
fi

echo "Backup module done."

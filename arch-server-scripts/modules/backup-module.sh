# shellcheck shell=bash
# =============================================================================
# backup-module.sh — daily backup archive + restore helper.
# Part of TheDisciple9149's Server Builder 1.0.0. Sourced by server-build.sh;
# sourcing this file only defines backup_module() and executes nothing.
#
# WHAT IT DOES
#   Installs:
#     /usr/local/bin/backup-server.sh   the backup itself
#     /usr/local/bin/server-restore     interactive restore helper
#     backup-server.service/.timer      runs the backup daily at 04:00
#
#   Each backup is ONE archive per day,
#   /mnt/media/backups/server-YYYY-MM-DD.tar.gz, containing the parts of
#   the server that change and would hurt to lose:
#     - system config: /etc/thedisciple-server, the sshd / fail2ban / ufw
#       configs, /etc/fstab, /etc/mdadm.conf
#     - Minecraft: /srv/minecraft world* folders, server.properties, mods,
#       config, and the mod manifest
#     - Jellyfin metadata (/var/lib/jellyfin/metadata, if present)
#     - a dated manifest listing every file in Photos/Videos/Music/Movies,
#       so you can prove what existed when (the media itself is NOT in the
#       archive — it already lives on the array; copy it off-site)
#   The Minecraft service is paused while its files are copied (so the
#   world can't change mid-copy) and restarted afterwards, even if the
#   backup fails. Archives older than 14 days are pruned.
#
#   server-restore lists the archives, asks which one, confirms, stops
#   the Minecraft/Jellyfin services, extracts those ever-changing parts
#   back into place, and restarts the services. It is NOT a full OS
#   rollback: packages, users, and the base system are not restored.
#
# NOTE: RAID is not a backup, and neither is an archive on the same array.
# Copy /mnt/media/backups to an external drive or off-site at least
# weekly — that copy is the one that survives fire, theft, and ransomware.
# =============================================================================

backup_module() {
    local mount_point="/mnt/media"
    local backup_dir="/mnt/media/backups"
    local dry=0
    if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-}" == "true" ]]; then
        dry=1
    fi

    log "Backup module running."

    run mkdir -p /usr/local/bin
    if mountpoint -q "$mount_point" 2>/dev/null || [[ "$dry" -eq 1 ]]; then
        run mkdir -p "$backup_dir"
    else
        warn "$mount_point is not mounted yet. Installing the backup timer anyway;"
        warn "each run will refuse to back up until storage is set up and mounted."
    fi

    # --- The backup script (standalone: no common.sh, runs from systemd) ---
    write_file /usr/local/bin/backup-server.sh 0755 <<'BACKUP_EOF'
#!/usr/bin/env bash
# backup-server.sh — daily backup for TheDisciple9149's home server.
# Installed by TheDisciple9149's Server Builder 1.0.0; run by
# backup-server.timer (systemd) at 04:00, or by hand: backup-server.sh
#
# Writes ONE archive per day: /mnt/media/backups/server-YYYY-MM-DD.tar.gz
# with the server config, the Minecraft world/mods/config, Jellyfin
# metadata, and a dated manifest of the media library. Keeps 14 days.
#
# OFF-SITE IS STILL YOUR JOB: copy /mnt/media/backups to an external drive
# or a cloud target at least weekly. RAID protects against ONE disk dying;
# it does not protect against fire, theft, ransomware, or `rm -rf`.
set -euo pipefail

BACKUP_DIR="/mnt/media/backups"
DATE="$(date +%F)"
ARCHIVE="$BACKUP_DIR/server-$DATE.tar.gz"
TMP_ARCHIVE="$BACKUP_DIR/.server-$DATE.tar.gz.tmp.$$"
MANIFEST_NAME="media-manifest-$DATE.txt"
STAGE="$(mktemp -d)"
PAUSED_SERVICES=()

restart_paused() {
    local svc
    for svc in "${PAUSED_SERVICES[@]}"; do
        systemctl start "$svc" || true
    done
    PAUSED_SERVICES=()
}
cleanup() {
    restart_paused
    rm -rf "$STAGE"
    rm -f "$TMP_ARCHIVE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mountpoint -q /mnt/media || {
    echo "Backup skipped: /mnt/media is not mounted." >&2
    exit 1
}
mkdir -p "$BACKUP_DIR"

# Pause Minecraft while its files are copied, so the world can't change
# mid-copy. Both historical unit names are checked; only a service that
# is actually running is stopped (and restarted by the trap, even on
# failure).
for svc in minecraft.service minecraft-server.service; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        echo "Pausing $svc for the backup..."
        systemctl stop "$svc"
        PAUSED_SERVICES+=("$svc")
    fi
done

# Dated media manifest: every file in the library, with sizes.
{
    echo "# Media manifest for $DATE"
    echo "# Photos/Videos/Music/Movies on /mnt/media (paths and sizes in bytes)"
    for dir in Photos Videos Music Movies; do
        if [[ -d "/mnt/media/$dir" ]]; then
            find "/mnt/media/$dir" -type f -printf '%p\t%s\n' 2>/dev/null || true
        fi
    done | sort
} > "$STAGE/$MANIFEST_NAME"

# Collect what goes in the archive — only paths that actually exist.
PATHS=()
add_path() {
    local p="$1" existing
    [[ -e "$p" ]] || return 0
    for existing in "${PATHS[@]}"; do
        [[ "$existing" == "$p" ]] && return 0
    done
    PATHS+=("$p")
}

# System config.
add_path /etc/thedisciple-server
add_path /etc/ssh/sshd_config
add_path /etc/ssh/sshd_config.d
add_path /etc/fail2ban
add_path /etc/ufw
add_path /etc/default/ufw
add_path /etc/fstab
add_path /etc/mdadm.conf

# Minecraft: worlds, properties, mods, config, manifest.
shopt -s nullglob
for p in /srv/minecraft/world* /srv/minecraft/*manifest* \
         /srv/minecraft/manifest* /srv/minecraft/PLAYER_MODS.md; do
    add_path "$p"
done
shopt -u nullglob
add_path /srv/minecraft/server.properties
add_path /srv/minecraft/mods
add_path /srv/minecraft/config

# Jellyfin metadata (library database, images, watched state).
add_path /var/lib/jellyfin/metadata

# Archive with paths relative to / (etc/..., srv/..., var/...), plus the
# manifest at the top level. Written to a temp name and moved into place
# so a half-written archive never looks like a good one; re-running on
# the same day simply replaces that day's archive.
REL_PATHS=()
for p in "${PATHS[@]}"; do
    REL_PATHS+=("${p#/}")
done
echo "Backing up ${#REL_PATHS[@]} path(s) to $ARCHIVE ..."
tar_status=0
tar -czf "$TMP_ARCHIVE" -C / "${REL_PATHS[@]}" -C "$STAGE" "$MANIFEST_NAME" || tar_status=$?
# tar exit 1 just means a file changed while being read (Jellyfin
# metadata is live); the archive is still usable. Anything worse fails.
if [[ "$tar_status" -gt 1 ]]; then
    echo "Backup FAILED: tar exited with status $tar_status." >&2
    exit "$tar_status"
elif [[ "$tar_status" -eq 1 ]]; then
    echo "Note: some files changed during backup; archive is still usable."
fi
mv -f "$TMP_ARCHIVE" "$ARCHIVE"

# Minecraft can come back up now; pruning doesn't need it down.
restart_paused

# Prune archives older than 14 days.
find "$BACKUP_DIR" -maxdepth 1 -name 'server-*.tar.gz' -mtime +14 -delete

echo "Backup done: $ARCHIVE"
BACKUP_EOF
    run chmod +x /usr/local/bin/backup-server.sh

    # --- The restore helper (standalone, interactive) ----------------------
    write_file /usr/local/bin/server-restore 0755 <<'RESTORE_EOF'
#!/usr/bin/env bash
# server-restore — restore a daily backup archive on TheDisciple9149's
# home server. Installed by TheDisciple9149's Server Builder 1.0.0.
#
# This restores the ever-changing parts captured by backup-server.sh:
# server config, the Minecraft world/mods/config, and Jellyfin metadata.
# It is NOT a full OS rollback — packages, user accounts, and the base
# system are not touched. Restored fstab/mdadm.conf/sshd/fail2ban/ufw
# configs take effect on reboot or service restart, not instantly.
set -euo pipefail

BACKUP_DIR="/mnt/media/backups"
STOPPED_SERVICES=()

restart_stopped() {
    local svc
    for svc in "${STOPPED_SERVICES[@]}"; do
        echo "Restarting $svc..."
        systemctl start "$svc" || true
    done
    STOPPED_SERVICES=()
}
trap restart_stopped EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "server-restore must run as root: sudo server-restore" >&2
    exit 1
fi
mountpoint -q /mnt/media || {
    echo "/mnt/media is not mounted, so the backups aren't reachable." >&2
    exit 1
}

shopt -s nullglob
ARCHIVES=("$BACKUP_DIR"/server-*.tar.gz)
shopt -u nullglob
if [[ "${#ARCHIVES[@]}" -eq 0 ]]; then
    echo "No backup archives found in $BACKUP_DIR."
    exit 1
fi
# Oldest first, newest last.
mapfile -t ARCHIVES < <(printf '%s\n' "${ARCHIVES[@]}" | sort)

echo "Available backups (newest last):"
for i in "${!ARCHIVES[@]}"; do
    printf '  %d) %s  (%s)\n' "$((i + 1))" "$(basename "${ARCHIVES[$i]}")" \
        "$(du -h "${ARCHIVES[$i]}" 2>/dev/null | cut -f1)"
done
read -rp "Restore which one? Enter a number, or press Enter to cancel: " choice
if [[ -z "$choice" ]]; then
    echo "Cancelled. Nothing was changed."
    exit 0
fi
if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#ARCHIVES[@]} )); then
    echo "Invalid choice: $choice" >&2
    exit 1
fi
ARCHIVE="${ARCHIVES[$((choice - 1))]}"

echo
echo "About to restore: $ARCHIVE"
echo "This overwrites the current server config, Minecraft world/mods/config,"
echo "and Jellyfin metadata with the versions in that archive."
echo "It is NOT a full OS rollback: packages, users, and the base system"
echo "are not restored, and media files in Photos/Videos/Music/Movies are"
echo "not touched."
echo "Top-level contents:"
tar -tzf "$ARCHIVE" | cut -d/ -f1-2 | sort -u | sed 's/^/  /'
read -rp "Type YES to restore: " answer
if [[ "$answer" != "YES" ]]; then
    echo "Cancelled. Nothing was changed."
    exit 0
fi

# Refuse archives with absolute or parent-escaping paths — a restore
# should only ever write the relative etc/srv/var paths the backup made.
if grep -qE '^/|(^|/)\.\.(/|$)' <<< "$(tar -tzf "$ARCHIVE")"; then
    echo "Refusing to restore: archive contains unsafe paths." >&2
    exit 1
fi

# Stop the services whose files are about to be replaced; the trap
# restarts them even if the extract fails.
for svc in minecraft.service minecraft-server.service jellyfin.service; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        echo "Stopping $svc..."
        systemctl stop "$svc"
        STOPPED_SERVICES+=("$svc")
    fi
done

echo "Extracting $ARCHIVE ..."
# The dated media manifest is a record, not something to restore, so it
# is excluded instead of landing in /.
tar -xzf "$ARCHIVE" -C / --overwrite --exclude='media-manifest-*.txt'

restart_stopped
echo
echo "Restore complete from $(basename "$ARCHIVE")."
echo "Notes:"
echo "  - Restored fstab / mdadm.conf / sshd / fail2ban / ufw configs take"
echo "    effect on reboot or when those services restart — review them"
echo "    before rebooting, especially if networking or SSH looks off."
echo "  - Check the game and media servers: systemctl status minecraft jellyfin"
RESTORE_EOF
    run chmod +x /usr/local/bin/server-restore

    # --- systemd service + daily 04:00 timer --------------------------------
    write_file /etc/systemd/system/backup-server.service 0644 <<'EOF'
[Unit]
Description=Daily server backup (config, Minecraft, Jellyfin metadata)
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/backup-server.sh
EOF

    write_file /etc/systemd/system/backup-server.timer 0644 <<'EOF'
[Unit]
Description=Daily server backup at 04:00

[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

    run systemctl daemon-reload
    run systemctl enable --now backup-server.timer

    state_set backup_schedule "daily 04:00, 14-day retention"
    mark_installed backup

    log "Daily backup installed: 04:00, one archive per day in $backup_dir,"
    log "kept for 14 days. Run one now any time with: backup-server.sh"
    log "Restore with: sudo server-restore"
    warn "RAID is not a backup, and an archive on the same array isn't either —"
    warn "copy $backup_dir off-site (external drive or cloud) at least weekly."
    log "Backup module done."
}

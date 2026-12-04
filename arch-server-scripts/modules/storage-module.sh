#!/usr/bin/env bash
# =============================================================================
# storage-module.sh — detect data drives and build the RAID array.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   Finds spare whole disks (not removable, not the OS disk, not already in
#   an array, nothing mounted on them) and, with your say-so, builds storage
#   at /mnt/media for photos, videos, and backups:
#     - 1 drive:  offers a plain mount, no RAID.
#     - 2 drives: RAID1 mirror. 3+ drives: RAID5 parity.
#     - You can pick a different level (1, 5, or 6) at the prompt.
#   No fixed drive count: it builds from whatever suitable drives are
#   present right now. Buying drives in stages? Re-run the script later
#   and it offers to add the new ones to the existing array.
#   If /dev/md0 already exists, it offers to add new drives instead.
#
# WHAT IT CHANGES (only after you type YES): the picked disks are ERASED
# and formatted ext4 (label "media"), the array is recorded in
# /etc/mdadm.conf, /etc/fstab mounts it at /mnt/media, and
# /mnt/media/{photos,videos,backups} are created.
#
# SAFETY: nothing is erased until you type YES at the prompt. The module
# also refuses any disk that isn't a real block device. RAID IS NOT A
# BACKUP — it only survives one disk dying. See the backup module.
# =============================================================================

set -euo pipefail

MEDIA_MOUNT="/mnt/media"
MEDIA_LABEL="media"

echo "Storage module running."
sleep 1

# Owner for the media files: the admin user from the setup module if it ran,
# otherwise whoever invoked the script with sudo.
MEDIA_OWNER="${username:-${SUDO_USER:-root}}"

# --- Find candidate data disks -------------------------------------------
# Whole disks, not removable, not the OS disk, not already in an array,
# and with no mounted partitions.
ROOT_DISK="$(findmnt -no SOURCE / | sed 's/[0-9]*$//;s/p[0-9]*$//' || true)"
mapfile -t ALL_DISKS < <(lsblk -dn -o NAME,TYPE,RM | awk '$2=="disk" && $3=="0" {print "/dev/"$1}')
CANDIDATES=()
for d in "${ALL_DISKS[@]}"; do
    [[ "$d" == "$ROOT_DISK" ]] && continue
    if grep -q "$(basename "$d")" /proc/mdstat 2>/dev/null; then
        continue
    fi
    if findmnt -no SOURCE 2>/dev/null | grep -q "^$d"; then
        continue
    fi
    CANDIDATES+=("$d")
done

# Shared step: make sure the array is mounted at /mnt/media with the
# photos/videos/backups folders.
storage_mount_media() {
    run mkdir -p "$MEDIA_MOUNT"
    if ! grep -qs "$MEDIA_MOUNT" /etc/fstab; then
        append_file /etc/fstab <<EOF
LABEL=$MEDIA_LABEL  $MEDIA_MOUNT  ext4  defaults,noatime  0  2
EOF
    fi
    run mount -a
    run mkdir -p "$MEDIA_MOUNT/photos" "$MEDIA_MOUNT/videos" "$MEDIA_MOUNT/backups"
    run chown -R "$MEDIA_OWNER:$MEDIA_OWNER" "$MEDIA_MOUNT"
    echo "Media storage mounted at $MEDIA_MOUNT."
}

# --- An array already exists: offer to add new drives --------------------
if [[ -e /dev/md0 ]]; then
    echo "RAID array /dev/md0 already exists."
    if [[ "${#CANDIDATES[@]}" -eq 0 ]]; then
        echo "No new drives found to add. Storage is done."
        storage_mount_media
    else
        echo "New drive(s) found:"
        for i in "${!CANDIDATES[@]}"; do
            echo "  $((i+1))) ${CANDIDATES[$i]}  $(lsblk -dn -o SIZE,MODEL "${CANDIDATES[$i]}" | tr -s ' ')"
        done
        read -rp "Add these to the array? (y/n): " add_choice
        if [[ "${add_choice,,}" == "y" || "${add_choice,,}" == "yes" ]]; then
            # Only real block devices can join the array.
            ADDABLE=()
            for d in "${CANDIDATES[@]}"; do
                if [ -b "$d" ]; then ADDABLE+=("$d"); else echo "Skipping $d — not a block device."; fi
            done
            if [[ "${#ADDABLE[@]}" -eq 0 ]]; then
                echo "No usable drives to add."
            else
            # In dry-run there is no array to read the level from — the
            # mdadm --detail check below would fail on a missing /dev/md0.
            LEVEL=""
            if [[ "${DRY_RUN:-0}" != "1" ]]; then
                LEVEL="$(mdadm --detail /dev/md0 | awk '/Raid Level/{print $NF}')"
            fi
            for d in "${ADDABLE[@]}"; do
                echo "Adding $d ..."
                run mdadm --add /dev/md0 "$d"
            done
            if [[ "${DRY_RUN:-0}" == "1" ]]; then
                echo "[DRY-RUN] would check the array level and grow a RAID5 array to fit the new drive(s)"
            elif [[ "$LEVEL" == "raid5" ]]; then
                CURRENT="$(mdadm --detail /dev/md0 | awk '/Raid Devices/{print $NF}')"
                NEW_COUNT=$((CURRENT + ${#ADDABLE[@]}))
                echo "Growing RAID5 to $NEW_COUNT devices (this takes a while)..."
                run mdadm --grow /dev/md0 --raid-devices="$NEW_COUNT"
            fi
            echo "Drives added. Check progress: cat /proc/mdstat"
            fi
        else
            echo "Leaving the array as-is."
        fi
        storage_mount_media
    fi

# --- No array yet: build one from whatever is present --------------------
elif [[ "${#CANDIDATES[@]}" -eq 0 ]]; then
    echo "No suitable data drives found. Skipping storage setup."
    echo "Add drives and re-run the script later."
else
    echo "Data drives found:"
    for i in "${!CANDIDATES[@]}"; do
        echo "  $((i+1))) ${CANDIDATES[$i]}  $(lsblk -dn -o SIZE,MODEL "${CANDIDATES[$i]}" | tr -s ' ')"
    done
    echo "Enter the numbers to use (e.g. 1 2), 'all' for all of them, or press Enter to skip:"
    read -rp "Drives: " pick

    SELECTED=()
    if [[ -z "$pick" ]]; then
        echo "Skipping storage setup."
    elif [[ "${pick,,}" == "all" ]]; then
        SELECTED=("${CANDIDATES[@]}")
    else
        for n in $pick; do
            if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#CANDIDATES[@]} )); then
                SELECTED+=("${CANDIDATES[$((n-1))]}")
            else
                echo "Ignoring invalid choice: $n"
            fi
        done
        # Deduplicate, keeping order.
        DEDUP=()
        for d in "${SELECTED[@]}"; do
            [[ " ${DEDUP[*]} " == *" $d "* ]] || DEDUP+=("$d")
        done
        SELECTED=("${DEDUP[@]}")
    fi

    # Safety: refuse anything that isn't a real block device.
    # Skipped in dry-run: the rehearsal may run on a machine where the
    # picked disks don't exist yet, and the check would abort the run.
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "[DRY-RUN] would check each picked disk is a real block device"
    else
        for d in "${SELECTED[@]}"; do
            if ! [ -b "$d" ]; then
                echo "ERROR: $d is not a block device — check lsblk and try again."
                exit 1
            fi
        done
    fi

    if [[ "${#SELECTED[@]}" -eq 0 ]]; then
        echo "No drives selected. Skipping storage setup."
    elif [[ "${#SELECTED[@]}" -eq 1 ]]; then
        # One drive can't be a RAID — offer a plain mount instead.
        echo "Only one drive selected (${SELECTED[0]}) — a RAID needs at least two."
        read -rp "Mount it directly at $MEDIA_MOUNT without RAID? (y/n): " single_choice
        if [[ "${single_choice,,}" == "y" || "${single_choice,,}" == "yes" ]]; then
            echo "THIS ERASES ALL DATA ON ${SELECTED[0]}. Type YES to continue:"
            read -r answer
            if [[ "$answer" == "YES" ]]; then
                if ! blkid "${SELECTED[0]}" | grep -q 'TYPE="ext4"'; then
                    run mkfs.ext4 -L "$MEDIA_LABEL" "${SELECTED[0]}"
                fi
                storage_mount_media
            else
                echo "Aborted. No disks were touched."
            fi
        else
            echo "Skipping storage setup."
        fi
    else
        # Two or more drives: RAID level follows the count.
        # 2 drives -> mirror (RAID1). 3+ drives -> parity (RAID5).
        if [[ "${#SELECTED[@]}" -eq 2 ]]; then
            LEVEL=1
        else
            LEVEL=5
        fi
        echo "RAID level will be $LEVEL for ${#SELECTED[@]} drives."
        echo "Type a different level (1, 5, or 6) or press Enter to keep $LEVEL:"
        read -rp "RAID level [$LEVEL]: " level_choice
        if [[ -n "$level_choice" ]]; then
            case "$level_choice" in
                1|5|6) LEVEL="$level_choice" ;;
                *) echo "Invalid level '$level_choice' — keeping $LEVEL." ;;
            esac
        fi
        if [[ "$LEVEL" -eq 6 && "${#SELECTED[@]}" -lt 4 ]]; then
            echo "RAID6 needs at least 4 drives — falling back to RAID5."
            LEVEL=5
        fi
        if [[ "$LEVEL" -eq 5 && "${#SELECTED[@]}" -lt 3 ]]; then
            echo "RAID5 needs at least 3 drives — falling back to RAID1."
            LEVEL=1
        fi

        echo "About to CREATE a RAID$LEVEL array from:"
        for d in "${SELECTED[@]}"; do echo "  $d"; done
        echo "THIS ERASES ALL DATA ON THESE DISKS. Type YES to continue:"
        read -r answer
        if [[ "$answer" != "YES" ]]; then
            echo "Aborted by user. No disks were touched."
        else
            run mdadm --create /dev/md0 --level="$LEVEL" --raid-devices="${#SELECTED[@]}" "${SELECTED[@]}"
            # The checks below read the array that was just created — in
            # dry-run it doesn't exist, so say what would happen instead.
            if [[ "${DRY_RUN:-0}" == "1" ]]; then
                echo "[DRY-RUN] would save the array to /etc/mdadm.conf and format /dev/md0 as ext4"
            else
                # mdadm.conf so the array is found on every boot.
                mdadm --detail --scan > /etc/mdadm.conf
                echo "RAID$LEVEL array created. It will resync in the background (check: cat /proc/mdstat)."
                # Filesystem: ext4 is the boring, reliable choice for a media mirror.
                if ! blkid /dev/md0 | grep -q 'TYPE="ext4"'; then
                    echo "Formatting /dev/md0 as ext4..."
                    mkfs.ext4 -L "$MEDIA_LABEL" /dev/md0
                else
                    echo "/dev/md0 already has an ext4 filesystem — keeping it."
                fi
            fi
            storage_mount_media
            echo "RAID IS NOT A BACKUP. The backup module copies the Minecraft world daily —"
            echo "you still need an off-site copy for anything that matters."
        fi
    fi
fi

echo "Storage module done."

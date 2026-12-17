# shellcheck shell=bash
# =============================================================================
# storage-module.sh — detect data drives and build media storage at /mnt/media.
# Part of TheDisciple9149's Server Builder 1.0.0. Sourced by server-build.sh;
# sourcing this file only defines storage_module() and executes nothing.
#
# WHAT IT DOES
#   Finds spare whole disks (not removable, not the OS disk, not already in
#   an array, nothing mounted on them) and, with your say-so, builds storage
#   at /mnt/media for Photos, Videos, Music, Movies, and backups:
#     - 1 drive:  offers a plain mount, no RAID.
#     - 2 drives: RAID1 mirror. 3+ drives: RAID5 parity.
#     - You can pick a different level (1, 5, or 6) where the drive count
#       allows it (RAID5 needs 3+, RAID6 needs 4+).
#   No fixed drive count: it builds from whatever suitable drives are
#   present right now. Buying drives in stages? Re-run later and, if the
#   array already exists, it offers to add the new drives to it.
#
# WHAT IT CHANGES (only after you type YES): the picked disks are ERASED
# and formatted ext4 (label "media"); for RAID the array is /dev/md0 and is
# recorded in /etc/mdadm.conf; /etc/fstab mounts it at /mnt/media; and
# /mnt/media/{Photos,Videos,Music,Movies,backups} are created, owned by
# the admin user.
#
# SAFETY: nothing is erased until you type YES at a checkpoint that lists
# the exact drives — that prompt happens in dry-run mode too. If no
# suitable drives are found, the module warns and returns cleanly without
# marking itself installed, so a later re-run tries again.
#
# RAID IS NOT A BACKUP — it only survives a disk dying. It does not protect
# against fire, theft, ransomware, or `rm -rf`. See the backup module, and
# keep an off-site copy of anything that matters.
# =============================================================================

storage_module() {
    local mount_point="/mnt/media"
    local label="media"
    local owner="${ADMIN_USER:-${SUDO_USER:-root}}"
    local dry=0
    if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-}" == "true" ]]; then
        dry=1
    fi

    log "Storage module running."

    # --- Find candidate data disks ---------------------------------------
    # Whole disks, not removable, not the OS disk, not already in an array,
    # and with nothing mounted on them or their partitions.
    local root_src root_disk root_pk
    root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
    root_src="${root_src%%[*}"
    root_pk=""
    if [[ -n "$root_src" ]]; then
        root_pk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n 1 || true)"
    fi
    if [[ -n "$root_pk" ]]; then
        root_disk="/dev/$root_pk"
    else
        # Fallback for simple layouts: /dev/sda1 -> /dev/sda,
        # /dev/nvme0n1p2 -> /dev/nvme0n1, /dev/mmcblk0p2 -> /dev/mmcblk0.
        root_disk="$(printf '%s' "$root_src" | sed 's/[0-9]*$//;s/p[0-9]*$//')"
    fi

    local -a all_disks=() candidates=()
    local disk base
    mapfile -t all_disks < <(lsblk -dn -o NAME,TYPE,RM 2>/dev/null | awk '$2 == "disk" && $3 == "0" {print "/dev/" $1}')
    for disk in "${all_disks[@]}"; do
        [[ "$disk" == "$root_disk" ]] && continue
        base="$(basename "$disk")"
        # Already a member of an md array?
        if grep -qE "(^|[[:space:]])${base}(\[[0-9]+\]|[[:space:]])" /proc/mdstat 2>/dev/null; then
            continue
        fi
        if lsblk -nr -o FSTYPE "$disk" 2>/dev/null | grep -qx 'linux_raid_member'; then
            continue
        fi
        # Anything mounted from this disk or its partitions?
        if lsblk -nr -o MOUNTPOINTS "$disk" 2>/dev/null | grep -q '[^[:space:]]'; then
            continue
        fi
        if findmnt -no SOURCE 2>/dev/null | grep -q "^${disk}"; then
            continue
        fi
        candidates+=("$disk")
    done

    local already_mounted=0 array_exists=0
    if mountpoint -q "$mount_point" 2>/dev/null; then
        already_mounted=1
    fi
    if [[ -e /dev/md0 ]]; then
        array_exists=1
    fi

    # Flags for the shared finish-up step at the bottom.
    local setup_ok=0 write_mdadm_conf=0
    local fstab_spec="LABEL=$label"
    local i answer

    if [[ "$already_mounted" -eq 1 || "$array_exists" -eq 1 ]]; then
        # --- Re-run: storage already exists ------------------------------
        # Use the mounted filesystem's UUID in fstab if we can read it, so
        # the entry matches even if its label is not "media".
        if [[ "$already_mounted" -eq 1 ]]; then
            local mounted_src mounted_uuid
            mounted_src="$(findmnt -no SOURCE "$mount_point" 2>/dev/null || true)"
            mounted_src="${mounted_src%%[*}"
            mounted_uuid=""
            if [[ -n "$mounted_src" ]]; then
                mounted_uuid="$(blkid -o value -s UUID "$mounted_src" 2>/dev/null || true)"
            fi
            if [[ -n "$mounted_uuid" ]]; then
                fstab_spec="UUID=$mounted_uuid"
            fi
            log "$mount_point is already mounted${mounted_src:+ from $mounted_src}."
        fi
        if [[ "$array_exists" -eq 1 ]]; then
            log "RAID array /dev/md0 already exists."
            if [[ ! -s /etc/mdadm.conf ]]; then
                write_mdadm_conf=1
            fi
            # Resume an interrupted first run: array created but never
            # formatted. Formatting is destructive, so it gets the same
            # type-YES checkpoint as a fresh build.
            if [[ "$already_mounted" -eq 0 && "$dry" -eq 0 ]]; then
                local array_type array_label
                array_type="$(blkid -o value -s TYPE /dev/md0 2>/dev/null || true)"
                if [[ "$array_type" != "ext4" ]]; then
                    warn "/dev/md0 has no ext4 filesystem yet (interrupted setup?)."
                    log "Formatting it ERASES everything on the array. Type YES to format /dev/md0:"
                    read -r answer || answer=""
                    if [[ "$answer" != "YES" ]]; then
                        warn "Aborted. No disks were touched."
                        return 0
                    fi
                    run mkfs.ext4 -F -L "$label" /dev/md0
                    write_mdadm_conf=1
                else
                    array_label="$(blkid -o value -s LABEL /dev/md0 2>/dev/null || true)"
                    if [[ "$array_label" != "$label" ]]; then
                        run e2label /dev/md0 "$label"
                    fi
                fi
            fi
        fi

        if [[ "${#candidates[@]}" -eq 0 ]]; then
            log "No new drives found to add. Existing storage is fine as-is."
        elif [[ "$array_exists" -eq 0 ]]; then
            log "New drive(s) found, but $mount_point is a plain single-disk mount,"
            log "so drives cannot be added without rebuilding it as RAID. Leaving it as-is."
            for i in "${!candidates[@]}"; do
                log "  $((i + 1))) ${candidates[$i]}  $(lsblk -dn -o SIZE,MODEL "${candidates[$i]}" 2>/dev/null | tr -s ' ')"
            done
        else
            log "New drive(s) found:"
            for i in "${!candidates[@]}"; do
                log "  $((i + 1))) ${candidates[$i]}  $(lsblk -dn -o SIZE,MODEL "${candidates[$i]}" 2>/dev/null | tr -s ' ')"
            done
            if prompt_yes_no "Add these drives to the existing array /dev/md0?" N; then
                log "About to ADD these drives to /dev/md0 (their contents will be ERASED):"
                for disk in "${candidates[@]}"; do
                    log "  $disk"
                done
                log "Type YES to continue:"
                read -r answer || answer=""
                if [[ "$answer" != "YES" ]]; then
                    warn "Aborted adding drives. The existing array was not touched."
                else
                    if [[ "$dry" -eq 0 ]] && declare -F check_network >/dev/null; then
                        check_network || warn "Network check failed; package install may fail."
                    fi
                    run pacman -S --needed --noconfirm mdadm
                    local level="" current=0 new_count=0
                    if [[ "$dry" -eq 0 ]]; then
                        level="$(mdadm --detail /dev/md0 2>/dev/null | awk '/Raid Level/ {print $NF}')"
                        current="$(mdadm --detail /dev/md0 2>/dev/null | awk '/Raid Devices/ {print $NF}')"
                    fi
                    for disk in "${candidates[@]}"; do
                        if [[ "$dry" -eq 0 && ! -b "$disk" ]]; then
                            warn "Skipping $disk — not a block device."
                            continue
                        fi
                        log "Adding $disk ..."
                        run wipefs -a "$disk"
                        run mdadm --add /dev/md0 "$disk"
                    done
                    if [[ "$dry" -eq 1 ]]; then
                        log "[DRY-RUN] would check the array level and grow a RAID5/6 array to fit the new drive(s)"
                    elif [[ "$level" == "raid5" || "$level" == "raid6" ]]; then
                        new_count=$((current + ${#candidates[@]}))
                        log "Growing ${level} to $new_count devices (this takes a while)..."
                        run mdadm --grow /dev/md0 --raid-devices="$new_count"
                        log "When the reshape finishes (watch: cat /proc/mdstat), grow the"
                        log "filesystem to use the new space:  resize2fs /dev/md0"
                    else
                        log "Added as hot spare(s) for the ${level:-existing} array."
                    fi
                    write_mdadm_conf=1
                    log "Check progress: cat /proc/mdstat"
                fi
            else
                log "Leaving the array as-is."
            fi
        fi
        setup_ok=1

    elif [[ "${#candidates[@]}" -eq 0 ]]; then
        # --- Nothing to build on -----------------------------------------
        warn "No suitable data drives found. Skipping storage setup."
        warn "Add drives and re-run the builder later; storage is not marked installed."
        return 0

    else
        # --- Fresh build from whatever drives are present -----------------
        log "Data drives found:"
        for i in "${!candidates[@]}"; do
            log "  $((i + 1))) ${candidates[$i]}  $(lsblk -dn -o SIZE,MODEL "${candidates[$i]}" 2>/dev/null | tr -s ' ')"
        done
        log "Enter the numbers to use (e.g. 1 2), 'all' for all of them, or press Enter to skip:"
        local pick=""
        read -rp "Drives: " pick || pick=""

        local -a selected=() dedup=()
        local n
        if [[ -z "$pick" ]]; then
            warn "No drives selected. Skipping storage setup (not marked installed)."
            return 0
        elif [[ "${pick,,}" == "all" ]]; then
            selected=("${candidates[@]}")
        else
            for n in $pick; do
                if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#candidates[@]} )); then
                    selected+=("${candidates[$((n - 1))]}")
                else
                    warn "Ignoring invalid choice: $n"
                fi
            done
            for disk in "${selected[@]}"; do
                if [[ " ${dedup[*]} " != *" $disk "* ]]; then
                    dedup+=("$disk")
                fi
            done
            selected=("${dedup[@]}")
        fi

        if [[ "${#selected[@]}" -eq 0 ]]; then
            warn "No usable drives selected. Skipping storage setup (not marked installed)."
            return 0
        fi

        # Safety: refuse anything that isn't a real block device. Candidates
        # came from lsblk, so this is a belt-and-braces check. Skipped in
        # dry-run: a rehearsal may run on a machine where the picked disks
        # don't exist as device nodes yet, and the check would abort it.
        if [[ "$dry" -eq 1 ]]; then
            log "[DRY-RUN] would check each picked disk is a real block device"
        else
            for disk in "${selected[@]}"; do
                if [[ ! -b "$disk" ]]; then
                    die "$disk is not a block device — check lsblk and try again."
                    return 1
                fi
            done
        fi

        warn "RAID IS NOT A BACKUP. It survives a disk dying; it does not survive"
        warn "fire, theft, ransomware, or accidental deletion. Keep off-site copies."

        if [[ "${#selected[@]}" -eq 1 ]]; then
            # One drive can't be a RAID — offer a plain mount instead.
            log "Only one drive selected (${selected[0]}) — a RAID needs at least two."
            if ! prompt_yes_no "Mount it directly at $mount_point without RAID?" N; then
                warn "Skipping storage setup (not marked installed)."
                return 0
            fi
            log "About to format this drive as ext4 (label \"$label\") and mount it at $mount_point:"
            log "  ${selected[0]}"
            log "THIS ERASES ALL DATA ON ${selected[0]}. Type YES to continue:"
            read -r answer || answer=""
            if [[ "$answer" != "YES" ]]; then
                warn "Aborted. No disks were touched."
                return 0
            fi
            run wipefs -a "${selected[0]}"
            run mkfs.ext4 -F -L "$label" "${selected[0]}"
            state_set storage_mode "plain"
            setup_ok=1
        else
            # Two or more drives: RAID level follows the count by default —
            # 2 drives mirror (RAID1), 3+ parity (RAID5) — and another
            # level can be picked where the count allows it.
            local level=5 level_choice=""
            if [[ "${#selected[@]}" -eq 2 ]]; then
                level=1
            fi
            log "RAID level will be $level for ${#selected[@]} drives."
            log "Type a different level (1, 5, or 6) or press Enter to keep $level:"
            read -rp "RAID level [$level]: " level_choice || level_choice=""
            if [[ -n "$level_choice" ]]; then
                case "$level_choice" in
                    1|5|6) level="$level_choice" ;;
                    *) warn "Invalid level '$level_choice' — keeping $level." ;;
                esac
            fi
            if [[ "$level" -eq 6 && "${#selected[@]}" -lt 4 ]]; then
                warn "RAID6 needs at least 4 drives — falling back to RAID5."
                level=5
            fi
            if [[ "$level" -eq 5 && "${#selected[@]}" -lt 3 ]]; then
                warn "RAID5 needs at least 3 drives — falling back to RAID1."
                level=1
            fi

            log "About to CREATE a RAID$level array /dev/md0 from:"
            for disk in "${selected[@]}"; do
                log "  $disk"
            done
            log "THIS ERASES ALL DATA ON THESE DISKS. Type YES to continue:"
            read -r answer || answer=""
            if [[ "$answer" != "YES" ]]; then
                warn "Aborted. No disks were touched."
                return 0
            fi

            if [[ "$dry" -eq 0 ]] && declare -F check_network >/dev/null; then
                check_network || warn "Network check failed; package install may fail."
            fi
            run pacman -S --needed --noconfirm mdadm
            for disk in "${selected[@]}"; do
                run wipefs -a "$disk"
            done
            run mdadm --create /dev/md0 --level="$level" \
                --raid-devices="${#selected[@]}" --run "${selected[@]}"
            # The array resyncs in the background; the filesystem can be
            # created and used right away.
            run mkfs.ext4 -F -L "$label" /dev/md0
            write_mdadm_conf=1
            state_set storage_mode "raid$level"
            log "RAID$level array created. It will resync in the background (check: cat /proc/mdstat)."
            setup_ok=1
        fi
    fi

    if [[ "$setup_ok" -ne 1 ]]; then
        warn "Storage setup did not complete; not marked installed."
        return 0
    fi

    # --- Shared finish: mdadm.conf, fstab, mount, folders -----------------
    if [[ "$write_mdadm_conf" -eq 1 ]]; then
        if [[ "$dry" -eq 1 ]]; then
            log "[DRY-RUN] would save the array definition to /etc/mdadm.conf (mdadm --detail --scan)"
        else
            # mdadm.conf so the array is found and assembled on every boot.
            mdadm --detail --scan | write_file /etc/mdadm.conf 0644
        fi
    fi

    run mkdir -p "$mount_point"
    if grep -qsE "[[:space:]]${mount_point}[[:space:]]" /etc/fstab; then
        log "/etc/fstab already has a $mount_point entry; leaving it alone."
    else
        {
            cat /etc/fstab 2>/dev/null || true
            printf '%s  %s  ext4  defaults,noatime  0  2\n' "$fstab_spec" "$mount_point"
        } | write_file /etc/fstab 0644
    fi

    if mountpoint -q "$mount_point" 2>/dev/null; then
        log "$mount_point is already mounted."
    else
        run mount "$mount_point"
    fi

    run mkdir -p "$mount_point/Photos" "$mount_point/Videos" \
        "$mount_point/Music" "$mount_point/Movies" "$mount_point/backups"
    if [[ "$dry" -eq 1 ]] || id "$owner" >/dev/null 2>&1; then
        run chown "$owner:$owner" "$mount_point" "$mount_point/Photos" \
            "$mount_point/Videos" "$mount_point/Music" "$mount_point/Movies" \
            "$mount_point/backups"
    else
        warn "Admin user '$owner' does not exist; leaving $mount_point ownership as-is."
    fi

    state_set storage_mount "$mount_point"
    mark_installed storage
    log "Media storage ready at $mount_point (Photos, Videos, Music, Movies, backups)."
    warn "Reminder: RAID IS NOT A BACKUP — see the backup module and keep an off-site copy."
    log "Storage module done."
}

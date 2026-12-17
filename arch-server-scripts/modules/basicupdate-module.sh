#!/usr/bin/env bash
# =============================================================================
# modules/basicupdate-module.sh — network check, health check, hardware
# report, and a full system update. Part of TheDisciple9149's Server
# Builder 1.0.0.
#
# Sourced by server-build.sh / serverupdate.sh; defines basicupdate_module()
# and executes nothing on source. Requires lib/common.sh to be sourced first.
#
# WHAT IT DOES
#   1. Network check FIRST. Offline = clear error and stop: pacman cannot
#      work without internet, and half-updating is worse than not starting.
#   2. Health check: user/host/kernel, failed systemd units, root-disk and
#      memory usage, firewall state. Problems are collected and logged to
#      $CONFIG_DIR/system_status.log (fresh log each run).
#   3. Drive report: every disk, what is mounted where, free space, RAID.
#   4. Hardware detection: CPU, cores, RAM, GPU — saved to
#      $CONFIG_DIR/hardware.env for the other modules (display/AI sizing).
#   5. Full upgrade: pacman -Syu.
#   6. Pass/fail summary. A failed upgrade is a FAIL and returns nonzero
#      (the installer stops there rather than building on a broken base);
#      lesser problems are listed as warnings.
#
# WHAT IT CHANGES: installed packages (upgrade), hardware.env, the status
# log, and the basicupdate installed-marker. Nothing else.
# =============================================================================

basicupdate_module() {
    local -a problems=()
    local iface ip_addr subnet cpu_model cpu_cores ram_kb ram_gb gpu arch
    local root_use failed_units pacman_ok=1

    log ""
    log "=== Basic update: network, health, hardware, full upgrade ==="

    # --- 1. Network first ---------------------------------------------------
    if ! check_network; then
        die "basic update cannot continue without internet. Fix the connection and re-run."
    fi
    iface="$(_td_default_iface)"
    ip_addr="$(detect_lan_ip)"
    subnet="$(detect_lan_subnet)"
    log "Network: interface ${iface:-unknown}, IP ${ip_addr:-unknown}, subnet ${subnet:-unknown}"
    if [[ -n "$ip_addr" ]]; then
        LAN_IP="${LAN_IP:-$ip_addr}"
    fi
    if [[ -n "$subnet" ]]; then
        LAN_SUBNET="${LAN_SUBNET:-$subnet}"
    fi

    # --- 2. Health check ----------------------------------------------------
    log "User: $(whoami)   Host: $(hostname 2>/dev/null || echo unknown)   Kernel: $(uname -r)"
    if command -v systemctl >/dev/null 2>&1; then
        failed_units="$(timeout 5 systemctl --failed --no-legend --plain 2>/dev/null \
            | awk '{print $1}' | paste -sd' ' - || true)"
        if [[ -n "$failed_units" ]]; then
            problems+=("failed systemd units: $failed_units")
            warn "failed systemd units: $failed_units"
        else
            log "Systemd: no failed units."
        fi
    fi
    root_use="$(df -P / 2>/dev/null | awk 'NR==2 {gsub("%","",$5); print $5}')"
    if [[ -n "$root_use" ]]; then
        log "Root disk: ${root_use}% used."
        if [[ "$root_use" -ge 90 ]]; then
            problems+=("root disk is ${root_use}% full")
            warn "root disk is ${root_use}% full — free space before installing more."
        fi
    fi
    if command -v free >/dev/null 2>&1; then
        log "Memory: $(free -h | awk '/^Mem:/ {print $3 " used of " $2}')"
    fi
    if ! command -v ufw >/dev/null 2>&1; then
        log "Firewall: UFW not installed yet (the config module sets it up)."
    elif ufw status 2>/dev/null | grep -q "Status: active"; then
        log "Firewall: UFW active."
    else
        problems+=("UFW is installed but not active")
        warn "UFW is installed but not active."
    fi

    # --- 3. Drive report ------------------------------------------------------
    log ""
    log "Drives:"
    if command -v lsblk >/dev/null 2>&1; then
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null | sed 's/^/  /' || true
    else
        warn "lsblk not found; cannot list drives."
        problems+=("lsblk missing, drive report skipped")
    fi
    log "Mounted filesystems:"
    df -hT -x tmpfs -x devtmpfs 2>/dev/null | sed 's/^/  /' || true
    if [[ -r /proc/mdstat ]] && grep -q '^md' /proc/mdstat; then
        log "RAID arrays:"
        grep -A2 '^md' /proc/mdstat | sed 's/^/  /' || true
    else
        log "RAID: no array found."
    fi

    # --- 4. Hardware detection ------------------------------------------------
    cpu_model="$(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null || true)"
    [[ -n "$cpu_model" ]] || cpu_model="unknown"
    cpu_cores="$(nproc 2>/dev/null || echo 1)"
    ram_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    ram_gb=$(( (ram_kb + 524288) / 1048576 ))
    gpu="unknown"
    if command -v lspci >/dev/null 2>&1; then
        gpu="$(lspci 2>/dev/null | grep -iE 'vga|3d controller|display controller' \
            | head -1 | sed 's/^[^ ]* //' || true)"
        [[ -n "$gpu" ]] || gpu="none detected"
    else
        gpu="unknown (pciutils not installed yet)"
    fi
    arch="$(uname -m)"

    log ""
    log "Hardware: $cpu_model ($cpu_cores cores), ${ram_gb} GB RAM, GPU: $gpu, arch: $arch"
    {
        printf '# Detected by basicupdate_module — do not edit by hand.\n'
        printf 'CPU_MODEL=%q\n' "$cpu_model"
        printf 'CPU_CORES=%q\n' "$cpu_cores"
        printf 'RAM_GB=%q\n' "$ram_gb"
        printf 'GPU=%q\n' "$gpu"
        printf 'ARCH=%q\n' "$arch"
        printf 'HOSTNAME_DETECTED=%q\n' "$(hostname 2>/dev/null || echo unknown)"
    } | write_file "$CONFIG_DIR/hardware.env" 0644

    # --- 5. Full upgrade --------------------------------------------------------
    log ""
    log "Upgrading all packages (pacman -Syu)..."
    if [[ "$DRY_RUN" != "1" ]] && ! command -v pacman >/dev/null 2>&1; then
        problems+=("pacman not found — this does not look like Arch Linux")
        warn "pacman not found — this does not look like Arch Linux. Skipping upgrade."
        pacman_ok=0
    elif ! run pacman -Syu --noconfirm; then
        problems+=("pacman -Syu failed")
        pacman_ok=0
    fi

    # --- 6. Log problems, pass/fail summary -------------------------------------
    {
        printf 'system status — %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        if [[ ${#problems[@]} -eq 0 ]]; then
            printf 'no problems found\n'
        else
            printf '%s\n' "${problems[@]}"
        fi
    } | write_file "$CONFIG_DIR/system_status.log" 0644

    log ""
    if [[ "$pacman_ok" -ne 1 ]]; then
        warn "Basic update: FAIL — the system upgrade did not complete."
        warn "Fix the problem above, then re-run. Nothing else was installed on top of it."
        return 1
    fi
    if [[ ${#problems[@]} -gt 0 ]]; then
        log "Basic update: PASS with ${#problems[@]} problem(s) noted above (see $CONFIG_DIR/system_status.log)."
    else
        log "Basic update: PASS — all systems running smoothly."
    fi
    mark_installed basicupdate
    return 0
}

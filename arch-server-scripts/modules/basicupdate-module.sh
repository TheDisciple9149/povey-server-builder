#!/usr/bin/env bash
# =============================================================================
# basicupdate-module.sh — system update + status check.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   1. Syncs the package database and upgrades every installed package
#      (pacman -Sy, pacman -Su).
#   2. Prints a status check: current user, network interface and IP,
#      internet reachability, and whether the UFW firewall is active.
#   3. Logs any problem it finds to system_status.log in the directory
#      you ran the script from (fresh log each run). In dry-run mode the
#      log goes to /dev/null instead — a rehearsal writes nothing.
#
# WHAT IT CHANGES: installed packages (upgrade). Nothing else.
# =============================================================================

echo "Basic Update Module running."
sleep 1

echo "Update..."
run pacman -Sy
sleep 2

echo "Upgrade..."
run pacman -Su --noconfirm
sleep 2

# --- System status check --------------------------------------------------
# Lists the current user and network status. If anything looks wrong, the
# problem is logged to system_status.log in the directory you ran the
# script from, so you can check it later.
echo "Checking system status..."
if [[ "${DRY_RUN:-0}" == "1" ]]; then
    STATUS_LOG="/dev/null"
else
    STATUS_LOG="$PWD/system_status.log"
    : > "$STATUS_LOG"   # fresh log each run
fi
ISSUES=0

echo "User: $(whoami)"

# Network: default interface, IP, internet reachability, firewall state.
IFACE="$(ip route show default 2>/dev/null | awk '{print $5; exit}' || true)"
if [[ -z "$IFACE" ]]; then
    echo "Network: No default route — offline"
    echo "Network: no default route" >> "$STATUS_LOG"
    ISSUES=$((ISSUES + 1))
else
    LAN_IP="$(ip -o -f inet addr show "$IFACE" 2>/dev/null | awk '{print $4}' || true)"
    NET_NAME="$IFACE"
    # Wi-Fi name, if this is a wireless interface.
    if command -v iw >/dev/null 2>&1; then
        SSID="$(iw dev "$IFACE" link 2>/dev/null | awk -F': ' '/SSID/{print $2}' || true)"
        [[ -n "$SSID" ]] && NET_NAME="$SSID"
    fi
    if ping -c1 -W2 8.8.8.8 >/dev/null 2>&1; then
        NET_STATE="Connected"
    elif curl -s --max-time 3 ifconfig.me >/dev/null 2>&1; then
        # Ping blocked but the web works — still connected.
        NET_STATE="Connected"
    else
        NET_STATE="No internet"
        echo "Network: no internet on $IFACE" >> "$STATUS_LOG"
        ISSUES=$((ISSUES + 1))
    fi
    if ! command -v ufw >/dev/null 2>&1; then
        NET_SECURED="UFW not installed yet"
    elif ufw status 2>/dev/null | grep -q "Status: active"; then
        NET_SECURED="Secured"
    else
        NET_SECURED="Unprotected (UFW not active)"
        echo "Network: UFW firewall is not active" >> "$STATUS_LOG"
        ISSUES=$((ISSUES + 1))
    fi
    echo "Network: $NET_NAME - $NET_STATE, $NET_SECURED"
    [[ -n "$LAN_IP" ]] && echo "IP address: $LAN_IP"
fi

if [[ "$ISSUES" -eq 0 ]]; then
    echo "All systems running smoothly."
else
    echo "$ISSUES issue(s) found — see $STATUS_LOG"
fi

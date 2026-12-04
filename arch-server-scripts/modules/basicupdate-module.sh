#!/usr/bin/env bash

echo "Basic Update Module running."
sleep 1

echo "Update..."
pacman -Sy
sleep 2

echo "Upgrade..."
pacman -Su --noconfirm
sleep 2

# --- System status check --------------------------------------------------
# Lists the current user and network status. If anything looks wrong, the
# problem is logged to system_status.log in the directory you ran the
# script from, so you can check it later.
echo "Checking system status..."
STATUS_LOG="$PWD/system_status.log"
: > "$STATUS_LOG"   # fresh log each run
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

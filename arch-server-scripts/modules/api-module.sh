#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
# api-module.sh — dashboard API + command router (1.1.0, finalized
# Dec 17, 2026; unreleased). Part of TheDisciple9149's Server Builder.
# Sourced by server-build.sh / serverupdate.sh; sourcing this file only
# defines api_module() and executes nothing.
#
# AUTO-INSTALL (decided Dec 17, 2026): the API is NOT an optional prompt.
# server-build.sh runs this module unconditionally right after config,
# and serverupdate auto-installs it if the marker is missing instead of
# re-prompting — because the phone app (1.2) and the dashboard (which
# starts reading this API in 1.2) both depend on it being there.
# See server-build-1.1.patch / serverupdate-1.1.patch / WIRING.md.
#
# WHAT IT DOES
#   Installs serverapi.py, the one door the phone app (1.2), voice
#   assistant (1.2) and future clients talk to. Status reads + an
#   allowlist of named commands in risk tiers (0 read, 1 reversible,
#   2 destructive, confirm-only). No shell access, ever.
#
#   1. Creates the unprivileged `serverapi` system user.
#   2. Installs serverapi.py to /usr/local/lib/thedisciple-server/ and
#      the serverapi.service systemd unit; enables + starts it.
#   3. TLS from day one: generates a self-signed cert with openssl if
#      none exists (existing cert/key are KEPT, so the fingerprint the
#      app pinned never changes under it), SANs for hostname, localhost,
#      127.0.0.1 and the LAN IP. Key 0640 root:serverapi, cert 0644.
#      Prints the SHA-256 fingerprint + pinning instructions and saves
#      it with state_set (api_tls_fingerprint).
#   4. Writes /etc/thedisciple-server/api.conf (LAN bind, port 8443,
#      tls_cert/tls_key) if it does not exist yet. Existing config and
#      tokens are kept; serverapi defaults tls paths to the same files,
#      so an older api.conf without tls lines still works.
#   5. Writes a sudoers allowlist: serverapi may run ONLY the exact
#      privileged commands the router maps to (restart minecraft /
#      jellyfin, backup, update-check, poweroff, reboot). Nothing else.
#      NOTE: command list is PROVISIONAL — Liam pitches the final list
#      later; update COMMANDS in serverapi.py and this allowlist together.
#   6. Opens 8443/tcp from the LAN only in UFW. Remote access is
#      Tailscale/VPN only — never port-forward this port.
#   7. Prints pairing instructions (one-time device token).
#
#   Guest tokens are NOT installed here. They are a later version, built
#   as guest-tokens-dropin.py beside this file, deliberately unwired
#   until Liam determines when they go in.
#
# WHAT IT CHANGES: one system user, one service, api.conf, api.crt/api.key,
# one sudoers file, one LAN-only UFW rule, audit log under
# /var/log/thedisciple-server. Re-runs are idempotent and keep the cert,
# config and tokens.
# =============================================================================

api_module() {
    local port="8443"
    local dry=0
    if [[ "${DRY_RUN:-0}" == "1" || "${DRY_RUN:-}" == "true" ]]; then
        dry=1
    fi
    local tls_cert="$CONFIG_DIR/api.crt"
    local tls_key="$CONFIG_DIR/api.key"

    log "API module running (dashboard API + command router, HTTPS :$port)."
    log "The API auto-installs (no prompt): the app and dashboard depend on it."

    # LAN subnet/address for bind + firewall; reuse globals or detect.
    local lan_subnet="${LAN_SUBNET:-}" lan_ip="${LAN_IP:-}"
    if [[ -z "$lan_subnet" ]] && declare -F detect_lan_subnet >/dev/null; then
        lan_subnet="$(detect_lan_subnet 2>/dev/null || true)"
    fi
    if [[ -z "$lan_subnet" ]]; then
        lan_subnet="192.168.1.0/24"
        warn "Could not detect the LAN subnet, using $lan_subnet for the"
        warn "firewall rule — adjust it if your router uses a different range."
    fi
    if [[ -z "$lan_ip" ]] && declare -F detect_lan_ip >/dev/null; then
        lan_ip="$(detect_lan_ip 2>/dev/null || true)"
    fi
    # Bind to the LAN address when known; localhost-only otherwise, so the
    # API never accidentally listens on every interface.
    local bind_ip="${lan_ip:-127.0.0.1}"
    if [[ -z "$lan_ip" ]]; then
        warn "Could not detect this server's LAN IP; binding the API to"
        warn "127.0.0.1. Set bind= in api.conf to the LAN IP to use the app."
    fi

    # --- Dependencies: python (service) + openssl (cert) ---------------------
    if ! command -v python3 >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
        run pacman -S --needed --noconfirm python openssl
    fi

    # --- Service user -------------------------------------------------------
    if ! id serverapi >/dev/null 2>&1; then
        run useradd --system --no-create-home --shell /usr/sbin/nologin serverapi
    else
        log "serverapi user already exists."
    fi

    # --- Install serverapi.py ------------------------------------------------
    # Source lives beside server-build.sh in the script tree (SCRIPT_DIR);
    # fall back to modules/ for a tree laid out the other way.
    local src=""
    local candidate
    for candidate in "${SCRIPT_DIR:-.}/serverapi.py" \
                     "${SCRIPT_DIR:-.}/modules/serverapi.py"; do
        if [[ -f "$candidate" ]]; then
            src="$candidate"
            break
        fi
    done
    run mkdir -p "$INSTALL_LIB_DIR" /var/log/thedisciple-server "$CONFIG_DIR"
    if [[ -n "$src" ]]; then
        if [[ "$src" -ef "$INSTALL_LIB_DIR/serverapi.py" ]]; then
            log "serverapi.py already in $INSTALL_LIB_DIR — copy skipped."
        else
            run install -m 0755 "$src" "$INSTALL_LIB_DIR/serverapi.py"
        fi
    elif [[ "$dry" -eq 1 ]]; then
        run install -m 0755 "${SCRIPT_DIR:-.}/serverapi.py" \
            "$INSTALL_LIB_DIR/serverapi.py"
    else
        warn "serverapi.py not found in ${SCRIPT_DIR:-.} — API not installed."
        return 1
    fi
    run chown serverapi:serverapi /var/log/thedisciple-server

    # --- TLS cert: generate self-signed if absent, KEEP existing -------------
    # Keeping the cert is what makes fingerprint pinning work: the app
    # pins this exact fingerprint, so it must not change on re-runs.
    local hostname_short
    hostname_short="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo server)"
    if [[ -f "$tls_cert" && -f "$tls_key" ]]; then
        log "Keeping existing TLS cert/key ($tls_cert) — fingerprint unchanged."
    else
        if [[ -f "$tls_cert" || -f "$tls_key" ]]; then
            # Half a pair is useless (cert/key would not match). Set the
            # orphan aside, never silently delete it, then make a pair.
            local stamp orphan
            stamp="$(date '+%Y%m%d%H%M%S')"
            for orphan in "$tls_cert" "$tls_key"; do
                if [[ -f "$orphan" ]]; then
                    warn "Found $orphan without its pair — moving it to"
                    warn "$orphan.bak-$stamp and generating a fresh pair."
                    run mv "$orphan" "$orphan.bak-$stamp"
                fi
            done
        fi
        local san="DNS:$hostname_short,DNS:localhost,IP:127.0.0.1"
        if [[ -n "$lan_ip" && "$lan_ip" != "127.0.0.1" ]]; then
            san="$san,IP:$lan_ip"
        fi
        log "Generating self-signed TLS cert for $hostname_short (SANs: $san)..."
        # umask so the key is never briefly world-readable.
        if [[ "$dry" -eq 1 ]]; then
            run openssl req -x509 -newkey rsa:3072 -nodes \
                -keyout "$tls_key" -out "$tls_cert" -days 3650 \
                -subj "/CN=$hostname_short" \
                -addext "subjectAltName=$san"
        else
            ( umask 027
              openssl req -x509 -newkey rsa:3072 -nodes \
                  -keyout "$tls_key" -out "$tls_cert" -days 3650 \
                  -subj "/CN=$hostname_short" \
                  -addext "subjectAltName=$san" >/dev/null 2>&1 )
        fi
    fi
    run chown root:serverapi "$tls_cert" "$tls_key"
    run chmod 0644 "$tls_cert"
    run chmod 0640 "$tls_key"

    # Fingerprint: print it, save it, tell the user how pinning works.
    local fingerprint=""
    if [[ -f "$tls_cert" ]] && command -v openssl >/dev/null 2>&1; then
        fingerprint="$(openssl x509 -in "$tls_cert" -noout \
            -fingerprint -sha256 2>/dev/null \
            | sed 's/^[^=]*=//' | tr -d '[:space:]')"
    fi

    # --- Config (keep existing tokens on re-run) -----------------------------
    if [[ -f "$CONFIG_DIR/api.conf" && "$dry" -eq 0 ]]; then
        log "Keeping existing $CONFIG_DIR/api.conf (tokens preserved)."
        log "TLS paths default to $tls_cert / $tls_key if not set there."
    else
        write_file "$CONFIG_DIR/api.conf" 0640 <<EOF
# TheDisciple9149's Server Builder — API config (1.1.0)
# HTTPS only (TLS from day one). LAN bind only; remote access via
# Tailscale/VPN. Never port-forward this port.
bind=$bind_ip
port=$port
tls_cert=$tls_cert
tls_key=$tls_key
# Plain HTTP is refused. allow_plain_http=1 is a developer escape hatch
# for localhost dummy tests only — never set it on a real server.
allow_plain_http=0
audit_log=/var/log/thedisciple-server/api-audit.log
dry_run_commands=0
# Device tokens (hashed). Add with: serverapi.py pair <device>
# token.phone=sha256:<hex>
EOF
        run chown root:serverapi "$CONFIG_DIR/api.conf"
    fi

    # --- Sudoers allowlist: exact commands only ------------------------------
    # PROVISIONAL command list (Liam pitches the final list later) — keep
    # this in sync with COMMANDS in serverapi.py.
    write_file /etc/sudoers.d/thedisciple-serverapi 0440 <<'EOF'
# TheDisciple9149's Server Builder — API router privileges.
# The serverapi user may run ONLY these exact commands, nothing else.
serverapi ALL=(root) NOPASSWD: /usr/bin/systemctl restart minecraft
serverapi ALL=(root) NOPASSWD: /usr/bin/systemctl restart jellyfin
serverapi ALL=(root) NOPASSWD: /usr/local/bin/backup-server.sh
serverapi ALL=(root) NOPASSWD: /usr/local/bin/serverupdate --check-only
serverapi ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff
serverapi ALL=(root) NOPASSWD: /usr/bin/systemctl reboot
EOF
    if [[ "$dry" -eq 0 ]]; then
        if ! visudo -cf /etc/sudoers.d/thedisciple-serverapi >/dev/null 2>&1; then
            warn "sudoers file failed validation — removing it. Tier 1/2"
            warn "commands will fail until this is fixed by hand."
            run rm -f /etc/sudoers.d/thedisciple-serverapi
        fi
    fi

    # --- systemd unit ---------------------------------------------------------
    write_file /etc/systemd/system/serverapi.service 0644 <<EOF
[Unit]
Description=TheDisciple9149 Server Builder — dashboard API + command router (HTTPS)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=serverapi
Group=serverapi
ExecStart=/usr/bin/python3 $INSTALL_LIB_DIR/serverapi.py
Restart=on-failure
RestartSec=5
# NoNewPrivileges must stay false: tier 1/2 intents use the sudoers
# allowlist. Everything else is locked down. TLS cert/key are read from
# $CONFIG_DIR (key mode 0640 root:serverapi).
NoNewPrivileges=false
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/var/log/thedisciple-server

[Install]
WantedBy=multi-user.target
EOF
    run systemctl daemon-reload
    run systemctl enable --now serverapi.service

    # --- Firewall: LAN only ---------------------------------------------------
    run ufw allow from "$lan_subnet" to any port "$port" proto tcp \
        comment "thedisciple-server api (LAN only)"

    state_set api_port "$port"
    state_set api_bind "$bind_ip"
    state_set api_tls_cert "$tls_cert"
    if [[ -n "$fingerprint" ]]; then
        state_set api_tls_fingerprint "$fingerprint"
    fi
    mark_installed api

    log ""
    log "API installed: https://$bind_ip:$port/api/v1/status"
    log ""
    log "TLS fingerprint (SHA-256) — the app pins this exact value:"
    if [[ -n "$fingerprint" ]]; then
        log "  $fingerprint"
    else
        log "  (not available yet — dry run, or read it any time with:)"
        log "  sudo python3 $INSTALL_LIB_DIR/serverapi.py fingerprint"
    fi
    log "Pinning: when you pair the app with this server it will show a"
    log "fingerprint. It must match the one above exactly. The cert is"
    log "self-signed, so there is no certificate authority to vouch for"
    log "it — this fingerprint comparison IS the check. If the app ever"
    log "warns the fingerprint changed and you did not regenerate the"
    log "cert, do not accept it: something is wrong or in the middle."
    log ""
    log "Pair a device (token shown once):"
    log "  sudo python3 $INSTALL_LIB_DIR/serverapi.py pair phone"
    log "Then add the printed token line to $CONFIG_DIR/api.conf and run:"
    log "  sudo systemctl restart serverapi"
    log "Remote access: Tailscale/VPN only. Never port-forward $port."
}

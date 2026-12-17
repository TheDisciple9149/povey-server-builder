#!/usr/bin/env bash
# =============================================================================
# server-build.sh — TheDisciple9149's Server Builder 1.1.0
# Turns a fresh Arch Linux install into a home server.
#
# USAGE (run as root, or it re-runs itself with sudo)
#   sudo ./server-build.sh              install (first run), or
#                                       health check + update (later runs)
#   sudo ./server-build.sh --install    force a full install / re-install
#   sudo ./server-build.sh --health     health check + update only
#   sudo ./server-build.sh --dry-run    rehearse: print every destructive
#                                       step instead of doing it. Nothing
#                                       on the machine is changed; prompts
#                                       and read-only checks still run.
#   ./server-build.sh --help            this text
# Flags combine: --dry-run --health rehearses a health check.
#
# INSTALL ORDER (each step is a module in modules/, prompted as shown)
#   basicupdate   network + health check, hardware report, pacman -Syu
#   config        admin user, base packages, UFW, SSH, fail2ban, SMART
#   api           dashboard API + command router (HTTPS :8443).
#   storage       data drives / RAID            (prompt, default yes)
#   display       desktop choice                (module prompts)
#   mcserver      Minecraft server              (prompt, default yes)
#   mediaserver   Jellyfin media server         (prompt, default yes)
#   backup        automatic backups             (prompt, recommended)
#   ai            experimental AI               (prompt, default NO)
# Always installed: the `serverstatus` dashboard and `serverupdate`
# commands, plus a copy of these scripts in /usr/local/lib/thedisciple-server
# so serverupdate can add modules later without the repo.
#
# RE-RUNS ARE SAFE: modules are idempotent, and a plain re-run after a
# successful install only updates the system and reports health instead of
# reinstalling. Use `serverupdate` to add modules later, `--install` to
# force the full installer again.
#
# REQUIREMENTS: Arch Linux, an internet connection, root (or sudo).
# DANGER: this changes hardware configuration and software and cannot be
# undone automatically. Read the warning it prints before confirming.
# The storage module can ERASE drives you pick for RAID — it makes you
# type YES before it touches a disk. Read the list it shows you.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
export SCRIPT_DIR REPO_DIR

# --- Flags ------------------------------------------------------------------
FORCE_INSTALL=0
FORCE_HEALTH=0
for arg in "$@"; do
    case "$arg" in
        --install) FORCE_INSTALL=1 ;;
        --health)  FORCE_HEALTH=1 ;;
        --dry-run) DRY_RUN=1 ;;
        --help|-h)
            awk 'NR > 2 && /^# =+$/{exit} NR > 2 {sub(/^# ?/, ""); print}' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg (try --install, --health, --dry-run or --help)" >&2
            exit 1
            ;;
    esac
done
DRY_RUN="${DRY_RUN:-0}"
export DRY_RUN

# --- Shared helpers ---------------------------------------------------------
if [[ ! -f "$SCRIPT_DIR/lib/common.sh" ]]; then
    echo "ERROR: $SCRIPT_DIR/lib/common.sh not found — run this from the full arch-server-scripts tree." >&2
    exit 1
fi
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

# --- Root (not needed for a dry-run rehearsal) ------------------------------
if [[ $EUID -ne 0 && "$DRY_RUN" != "1" ]]; then
    if ! command -v sudo >/dev/null 2>&1; then
        die "this installer must run as root, and sudo is not installed. Log in as root and re-run."
    fi
    log "Re-running with sudo..."
    exec sudo DRY_RUN="$DRY_RUN" "$SCRIPT_DIR/server-build.sh" "$@"
fi

# --- Banner + the 100%-sure warning, before anything runs -------------------
log "=============================================================="
log "  TheDisciple9149's Server Builder 1.1.0"
log "  Arch Linux home-server installer"
log "=============================================================="
if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY RUN — nothing on this machine will be changed."
    log "Every destructive step is printed instead of performed."
fi
log ""
log "WARNING — please read this before continuing."
log ""
log "This installer makes real changes to this machine. It changes"
log "hardware configuration (disks, RAID arrays, mounts — depending on"
log "the modules you choose) and software (packages, users, firewall"
log "rules, services)."
log ""
log "These changes CANNOT be undone automatically. There is no"
log "uninstall and no rollback. This script runs with"
log "'set -euo pipefail', which means it stops at the first error —"
log "but stopping does NOT reverse anything that was already done."
log ""
log "Your safety nets are: prompts/checkpoints before destructive"
log "steps, idempotent re-runs (running it again is safe and picks up"
log "cleanly), and --dry-run, which rehearses the whole install"
log "without changing anything."
log ""
log "If you are not sure, stop now, back up anything you care about,"
log "and try --dry-run first."
log ""
if ! prompt_yes_no "Are you 100% sure you want to continue?" N; then
    log "Stopped. Nothing was run and nothing was changed."
    exit 0
fi

# --- Helpers local to the installer -----------------------------------------
INSTALLED_MODULES=()
SKIPPED_MODULES=()

# run_module <name> — source modules/<name>-module.sh and call <name>_module.
# A missing module file is a loud warning + skip, never a silent pass; a
# module that fails stops the install (set -e) so nothing builds on a
# broken step — fix it and re-run, finished steps are idempotent.
run_module() {
    local name="$1" file="$SCRIPT_DIR/modules/$1-module.sh"
    if [[ ! -f "$file" ]]; then
        warn "module file missing: $file — skipping $name."
        SKIPPED_MODULES+=("$name (module file missing)")
        return 0
    fi
    # shellcheck disable=SC1090
    source "$file"
    if ! declare -F "${name}_module" >/dev/null; then
        warn "$file does not define ${name}_module — skipping $name."
        SKIPPED_MODULES+=("$name (no ${name}_module function)")
        return 0
    fi
    "${name}_module"
    # A module that ran but set no marker chose not to install anything
    # (e.g. display = none). Markers are not written in dry-run, so there
    # a completed module counts as installed.
    if [[ "$DRY_RUN" == "1" ]] || is_installed "$name"; then
        INSTALLED_MODULES+=("$name")
    else
        SKIPPED_MODULES+=("$name (nothing installed)")
    fi
}

# ask_module <name> <question> <default Y|N>
ask_module() {
    local name="$1" question="$2" default="$3"
    log ""
    if prompt_yes_no "$question" "$default"; then
        run_module "$name"
    else
        log "Skipping $name."
        SKIPPED_MODULES+=("$name")
    fi
}

# Always install the serverstatus + serverupdate commands and a copy of the
# script tree they run from, so they keep working without the repo.
install_commands() {
    local pair src dst
    log ""
    log "Installing serverstatus + serverupdate commands..."
    run mkdir -p "$INSTALL_LIB_DIR" /usr/local/bin
    if [[ "$SCRIPT_DIR" == "$INSTALL_LIB_DIR" ]]; then
        log "Already running from $INSTALL_LIB_DIR — script tree copy skipped."
    else
        run cp -a "$SCRIPT_DIR/." "$INSTALL_LIB_DIR/"
    fi
    for pair in "serverstatus.py:serverstatus" "serverupdate.sh:serverupdate"; do
        src="${pair%%:*}"
        dst="${pair##*:}"
        if [[ -f "$SCRIPT_DIR/$src" ]]; then
            run install -m 0755 "$SCRIPT_DIR/$src" "/usr/local/bin/$dst"
        else
            warn "$src not found in $SCRIPT_DIR — /usr/local/bin/$dst NOT installed."
        fi
    done
}

# --- Health mode: plain re-run after install, or --health -------------------
health_mode=0
if [[ "$FORCE_HEALTH" -eq 1 ]]; then
    health_mode=1
elif [[ "$FORCE_INSTALL" -eq 0 ]] && is_installed core; then
    health_mode=1
fi

if [[ "$health_mode" -eq 1 ]]; then
    log ""
    log "Already installed — health check + update (use --install to reinstall,"
    log "or serverupdate to add modules)."
    run_module basicupdate

    log ""
    log "Modules:"
    for module in basicupdate config api storage display mcserver mediaserver backup ai core; do
        if is_installed "$module"; then
            printf '  %-14s installed (%s)\n' "$module" "$(cat "$STATE_DIR/$module.installed" 2>/dev/null)"
        else
            printf '  %-14s not installed\n' "$module"
        fi
    done

    log ""
    log "Services:"
    for svc in sshd ufw fail2ban smartd jellyfin minecraft serverapi; # shellcheck source-path=path/to/directory
        svc_state="unknown"
        if command -v systemctl >/dev/null 2>&1; then
            svc_state="$(timeout 5 systemctl is-active "$svc" 2>/dev/null || true)"
            [[ -n "$svc_state" ]] || svc_state="unknown"
        fi
        printf '  %-18s %s\n' "$svc" "$svc_state"
    done

    if [[ -r /proc/mdstat ]] && grep -q '^md' /proc/mdstat; then
        log ""
        log "RAID:"
        grep -A2 '^md' /proc/mdstat | sed 's/^/  /' || true
    fi

    log ""
    log "Disk space:"
    df -h / 2>/dev/null | sed 's/^/  /' || true
    if [[ -d /mnt/media ]]; then
        df -h /mnt/media 2>/dev/null | tail -n +2 | sed 's/^/  /' || true
    fi

    install_commands

    log ""
    log "Health check done."
    log "  Live dashboard:        serverstatus"
    log "  Add/update modules:    serverupdate"
    log "  Force a full reinstall: sudo $SCRIPT_DIR/server-build.sh --install"
    if [[ "$DRY_RUN" == "1" ]]; then
        log "[DRY-RUN] nothing was changed."
    fi
    exit 0
fi

# --- Full install -------------------------------------------------------------
log ""
log "Welcome! Installing your server, step by step."
log "Every module can be re-run safely later with: serverupdate"

run_module basicupdate
run_module config
run_module api

ask_module storage \
    "Would you like to set up storage (data drives / RAID for media and backups)? (Y/n)" Y

# The display module asks its own question (none / desktop choice).
log ""
run_module display

ask_module mcserver \
    "Would you like to install a Minecraft Server on your Arch Linux Server? (Y/n)" Y

ask_module mediaserver \
    "Would you like to install a Media Server (Jellyfin) on your Arch Linux Server? (Y/n)" Y

ask_module backup \
    "Would you like to install automatic backups? (recommended) (Y/n)" Y

ask_module ai \
    "Would you like to install the experimental AI module? It is experimental, may be slow, and may not work reliably on this hardware. (y/N)" N

install_commands

state_set version "1.1.0"
mark_installed core

# --- Summary ------------------------------------------------------------------
LAN_IP="${LAN_IP:-$(detect_lan_ip)}"
log ""
log "=============================================================="
if [[ "$DRY_RUN" == "1" ]]; then
    log "  Dry run complete — nothing was changed."
else
    log "  Install complete."
fi
log "=============================================================="
if [[ ${#INSTALLED_MODULES[@]} -gt 0 ]]; then
    log "Installed: ${INSTALLED_MODULES[*]}"
fi
if [[ ${#SKIPPED_MODULES[@]} -gt 0 ]]; then
    log "Skipped:   ${SKIPPED_MODULES[*]}"
fi
log ""
log "Next steps:"
log "  Live dashboard:     serverstatus"
log "  API (HTTPS):        https://${LAN_IP:-<server-ip>}:8443/api/v1/status"
log "  Add modules later:  serverupdate"
log "  Health + update:    re-run this script (or: serverupdate)"
if is_installed mediaserver || [[ " ${INSTALLED_MODULES[*]} " == *" mediaserver "* ]]; then
    log "  Jellyfin:           http://${LAN_IP:-<server-ip>}:8096 (any browser on your LAN)"
fi
if is_installed mcserver || [[ " ${INSTALLED_MODULES[*]} " == *" mcserver "* ]]; then
    log "  Minecraft:          ${LAN_IP:-<server-ip>}:25565"
    log "                      First run it once by hand (generates configs),"
    log "                      set eula=true, then: sudo systemctl start minecraft"
fi
if [[ "$DRY_RUN" == "1" ]]; then
    log ""
    log "[DRY-RUN] Rehearsal only — no files written, no users created,"
    log "[DRY-RUN] no services started, no disks touched."
fi

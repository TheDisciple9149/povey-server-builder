#!/usr/bin/env bash
# =============================================================================
# serverupdate — update program for a server built by TheDisciple9149
# Server Builder 1.1.0. Installed as /usr/local/bin/serverupdate.
#
# Usage: serverupdate [--dry-run] [--check-only] [--help]
#   (no flags)   Full update run. Must run as root.
#   --dry-run    Print everything that would happen; change nothing.
#                Does not need root. Network reads are still attempted
#                (to report real available updates); fetch failures
#                degrade to warnings.
#   --check-only Report what is installed and what updates exist;
#                change nothing and ask nothing. Must run as root.
#   --help       This text.
#
# WHAT A FULL RUN DOES
#   1. Checks the network first.
#   2. Reports installed modules from their markers.
#   3. Runs pacman -Syu (you confirm pacman's own prompt).
#   4. Updates what is installed, without re-applying anything
#      destructive: refreshes /usr/local/bin/serverstatus and
#      /usr/local/bin/serverupdate from the library folder, verifies the
#      backup timer, and reports jellyfin/minecraft service states.
#   5. Minecraft, driven by the manifest the installer recorded
#      ($CONFIG_DIR/minecraft-manifest.json):
#        VANILLA — checks Mojang's piston-meta release list. If a newer
#          release exists you are prompted. Exactly one release behind
#          (e.g. running 26.3 when 27.1 is latest) gets a HIGHLY
#          RECOMMENDED prompt explaining why; further behind gets a
#          normal prompt with a stronger mandatory-backup warning.
#          On yes: backup first, download + verify the new server jar,
#          swap it in, restart, update the manifest.
#        MODDED — NEVER prompts for a server-version update (a new
#          Minecraft release would break the pack). Instead each mod is
#          checked individually: Modrinth-sourced mods through the
#          Modrinth API, everything else reported for a manual check.
#          You are prompted y/n for EACH available mod update, one by
#          one; a backup is taken before the first change.
#   6. Auto-installs the api module if it is missing (decided Dec 17,
#      2026: the API is not optional — the app and dashboard depend on
#      it), then re-prompts for optional modules that are not installed
#      yet (storage / display / mcserver / mediaserver / backup / ai),
#      with the same wording as the installer, and runs the module on yes.
#   7. Prints a summary.
#
# Library location: lib/ and modules/ next to this script if present,
# otherwise /usr/local/lib/thedisciple-server (where the installer puts
# them). lib/common.sh provides DRY_RUN, STATE_DIR, CONFIG_DIR,
# log/warn/die, run(), write_file(), prompt_yes_no(),
# mark_installed/is_installed, state_set/state_get,
# detect_lan_subnet/ip, check_network, backup_now. Python3 is used only
# to parse JSON (Mojang/Modrinth responses and the manifest).
# =============================================================================

set -euo pipefail

DRY_RUN="${DRY_RUN:-0}"
CHECK_ONLY=0

_su_usage() {
    cat <<'EOF'
serverupdate — TheDisciple9149 Server Builder 1.1.0 update program

Usage: serverupdate [--dry-run] [--check-only] [--help]

  (no flags)   Full update run (root): pacman -Syu, refresh server
               tools, verify backup timer and services, Minecraft
               update checks (vanilla: prompted release update;
               modded: per-mod updates only), auto-install the api
               module if missing, and re-prompt for optional modules
               that are not installed yet.
  --dry-run    Print everything that would happen; change nothing.
               Does not need root.
  --check-only Report installed modules and available updates only;
               change nothing, ask nothing.
  --help       Show this help.
EOF
}

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --check-only) CHECK_ONLY=1 ;;
        --help|-h) _su_usage; exit 0 ;;
        *)
            echo "serverupdate: unknown option '$arg'" >&2
            _su_usage >&2
            exit 2
            ;;
    esac
done
export DRY_RUN

if [[ "${EUID:-$(id -u)}" -ne 0 && "$DRY_RUN" != "1" ]]; then
    echo "serverupdate: must run as root (try: sudo serverupdate), or use --dry-run to preview." >&2
    exit 1
fi

# --- Locate lib/ and modules/ -------------------------------------------------
_su_script_path="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
_su_script_dir="$(cd "$(dirname "$_su_script_path")" && pwd)"
BASE_DIR=""
if [[ -f "$_su_script_dir/lib/common.sh" ]]; then
    BASE_DIR="$_su_script_dir"
elif [[ -f "/usr/local/lib/thedisciple-server/lib/common.sh" ]]; then
    BASE_DIR="/usr/local/lib/thedisciple-server"
elif [[ -f "$_su_script_dir/common.sh" ]]; then
    # Flat layout: common.sh and modules/ beside the script.
    BASE_DIR="$_su_script_dir"
else
    echo "serverupdate: cannot find lib/common.sh next to this script ($_su_script_dir) or in /usr/local/lib/thedisciple-server." >&2
    echo "serverupdate: re-run the installer, or run serverupdate from the Server Builder folder." >&2
    exit 1
fi
if [[ -f "$BASE_DIR/lib/common.sh" ]]; then
    LIB_DIR="$BASE_DIR/lib"
else
    LIB_DIR="$BASE_DIR"
fi
MODULES_DIR="$BASE_DIR/modules"
SCRIPT_DIR="${SCRIPT_DIR:-$BASE_DIR}"
REPO_DIR="${REPO_DIR:-$BASE_DIR}"
export SCRIPT_DIR REPO_DIR

# shellcheck source=/dev/null
source "$LIB_DIR/common.sh"

# Globals the modules expect; fill gaps from state/detection where possible.
ADMIN_USER="${ADMIN_USER:-}"
if [[ -z "$ADMIN_USER" ]] && declare -F state_get &>/dev/null; then
    ADMIN_USER="$(state_get admin_user 2>/dev/null || true)"
fi
[[ -n "$ADMIN_USER" ]] || ADMIN_USER="${SUDO_USER:-}"
LAN_SUBNET="${LAN_SUBNET:-}"
if [[ -z "$LAN_SUBNET" ]] && declare -F detect_lan_subnet &>/dev/null; then
    LAN_SUBNET="$(detect_lan_subnet 2>/dev/null || true)"
fi
LAN_IP="${LAN_IP:-}"
if [[ -z "$LAN_IP" ]] && declare -F detect_lan_ip &>/dev/null; then
    LAN_IP="$(detect_lan_ip 2>/dev/null || true)"
fi
export ADMIN_USER LAN_SUBNET LAN_IP

# Source every module (sourcing only defines functions).
if [[ -d "$MODULES_DIR" ]]; then
    for _su_module_file in "$MODULES_DIR"/*.sh; do
        [[ -e "$_su_module_file" ]] || continue
        # shellcheck source=/dev/null
        source "$_su_module_file"
    done
else
    warn "Modules folder not found at $MODULES_DIR — optional-module prompts will be skipped."
fi

# --- Shared state / helpers -----------------------------------------------------
declare -a SUMMARY_LINES=()
BACKUP_DONE=0
MC_DIR="/srv/minecraft"
CONFIG_DIR_RESOLVED="${CONFIG_DIR:-/etc/thedisciple-server}"

_su_summary() {
    SUMMARY_LINES+=("$1")
}

# Prompt, or in dry-run print the would-be prompt and answer yes so the
# full plan is shown. (Check-only callers report instead of prompting.)
_su_prompt() {
    local question="$1" default="$2"
    if [[ "$DRY_RUN" == "1" ]]; then
        log "[DRY-RUN] would ask: $question (default $default) — assuming yes to show the plan"
        return 0
    fi
    prompt_yes_no "$question" "$default"
}

# Take the pre-change backup exactly once. Returns nonzero (real runs
# only) when the backup failed, so callers abort before changing files.
_su_ensure_backup() {
    if [[ "$BACKUP_DONE" -eq 1 ]]; then
        return 0
    fi
    log "Taking a backup before changing anything..."
    if declare -F backup_now &>/dev/null; then
        if ! backup_now; then
            if [[ "$DRY_RUN" == "1" ]]; then
                warn "[DRY-RUN] backup_now reported a problem; a real run would stop here."
            else
                warn "Backup FAILED — aborting this update before any files change."
                warn "Fix the backup, then run serverupdate again."
                return 1
            fi
        fi
    else
        warn "backup_now is not available — no automatic backup could be taken."
        if [[ "$DRY_RUN" != "1" ]] && ! prompt_yes_no "Continue WITHOUT a backup?" N; then
            warn "Aborting this update; nothing was changed."
            return 1
        fi
    fi
    BACKUP_DONE=1
    _su_summary "Backup taken before Minecraft changes."
    return 0
}

_su_service_state() {
    local unit="$1" state=""
    if command -v systemctl &>/dev/null; then
        state="$(systemctl is-active "$unit" 2>/dev/null || true)"
    fi
    printf '%s' "${state:-unknown}"
}

# --- Manifest handling ------------------------------------------------------------
# Parse the manifest with python3. Prints key=value lines plus one
# pipe-separated MOD line per mod (pipe, not tab: tab is IFS whitespace
# and would collapse empty fields such as a client mod's empty file):
#   MOD|name|version|file|side|source|url|sha1
_su_parse_manifest() {
    local manifest="$1"
    python3 - "$manifest" <<'PYEOF'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
for key in ("classification", "mc_version", "loader", "loader_version", "installed"):
    print("%s=%s" % (key, data.get(key, "")))
for mod in data.get("mods", []):
    fields = [str(mod.get(k, "")).replace("|", "/") for k in
              ("name", "version", "file", "side", "source", "url", "sha1")]
    print("MOD|" + "|".join(fields))
PYEOF
}

# Rewrite the manifest (both copies) with updated fields, via write_file.
# Args: manifest-path, then python update arguments (see below).
_su_rewrite_manifest() {
    local manifest="$1"
    shift
    local new_json=""
    if ! new_json="$(python3 - "$manifest" "$@" <<'PYEOF'
import datetime, json, sys

path = sys.argv[1]
args = sys.argv[2:]
with open(path, encoding="utf-8") as fh:
    data = json.load(fh)

i = 0
while i < len(args):
    flag = args[i]
    if flag == "--mc-version":
        data["mc_version"] = args[i + 1]
        i += 2
    elif flag == "--mod":
        # --mod <old-file> <new-version> <new-file> <new-url> <new-sha1>
        old_file, version, new_file, url, sha1 = args[i + 1:i + 6]
        for mod in data.get("mods", []):
            if mod.get("file") == old_file:
                mod["version"] = version
                mod["file"] = new_file
                mod["url"] = url
                mod["sha1"] = sha1
                mod["update_available"] = False
                mod.pop("latest_version", None)
        i += 6
    elif flag == "--mod-flag":
        # --mod-flag <file> <latest-version>: dashboard update panel data
        old_file, latest = args[i + 1:i + 3]
        for mod in data.get("mods", []):
            if mod.get("file") == old_file:
                mod["update_available"] = True
                mod["latest_version"] = latest
        i += 3
    elif flag == "--mod-clear":
        old_file = args[i + 1]
        for mod in data.get("mods", []):
            if mod.get("file") == old_file:
                mod["update_available"] = False
                mod.pop("latest_version", None)
        i += 2
    else:
        sys.exit("unknown manifest update argument: %s" % flag)

data["installed"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
print(json.dumps(data, indent=2))
PYEOF
    )"; then
        warn "Could not rewrite the Minecraft manifest at $manifest — update it by hand."
        return 1
    fi
    printf '%s\n' "$new_json" | write_file "$CONFIG_DIR_RESOLVED/minecraft-manifest.json"
    printf '%s\n' "$new_json" | write_file "$MC_DIR/manifest.json"
    return 0
}

# --- Mojang / Modrinth lookups (read-only; safe in dry-run/check-only) -------------
# Prints: latest-version|index-of-current|server-url|sha1
# index 0 = current is latest, 1 = exactly one release behind, -1 = the
# current version is not in Mojang's release list (snapshot/custom).
_su_mojang_latest() {
    local current="$1"
    python3 - "$current" <<'PYEOF'
import json, sys, urllib.request

current = sys.argv[1]
headers = {"User-Agent": "TheDisciple9149-ServerBuilder/1.1.0"}

def fetch(url):
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)

manifest = fetch("https://piston-meta.mojang.com/mc/game/version_manifest_v2.json")
releases = [v for v in manifest.get("versions", []) if v.get("type") == "release"]
if not releases:
    sys.exit("Mojang manifest contained no releases")
latest = releases[0]
ids = [v["id"] for v in releases]
index = ids.index(current) if current in ids else -1
detail = fetch(latest["url"])
server = detail.get("downloads", {}).get("server", {})
print("%s|%d|%s|%s" % (latest["id"], index, server.get("url", ""), server.get("sha1", "")))
PYEOF
}

# Check one Modrinth project for a newer file for this loader/MC version.
# Args: project-id current-version-id loader mc-version
# Prints "uptodate", or: update|version-number|filename|url|sha1|version-id
_su_modrinth_check() {
    local project_id="$1" current_version_id="$2" loader="$3" mc_version="$4"
    python3 - "$project_id" "$current_version_id" "$loader" "$mc_version" <<'PYEOF'
import json, sys, urllib.parse, urllib.request

project_id, current_id, loader, mc_version = sys.argv[1:5]
params = urllib.parse.urlencode({
    "loaders": json.dumps([loader]),
    "game_versions": json.dumps([mc_version]),
})
url = "https://api.modrinth.com/v2/project/%s/version?%s" % (project_id, params)
req = urllib.request.Request(url, headers={
    "User-Agent": "TheDisciple9149/ServerBuilder/1.1.0 (serverupdate mod check)",
})
with urllib.request.urlopen(req, timeout=30) as resp:
    versions = json.load(resp)
if not versions:
    print("none")
    sys.exit(0)
# Modrinth returns newest first; prefer the newest full release.
releases = [v for v in versions if v.get("version_type") == "release"]
newest = (releases or versions)[0]
if newest.get("id") == current_id:
    print("uptodate")
    sys.exit(0)
files = newest.get("files", [])
primary = next((f for f in files if f.get("primary")), None)
if primary is None:
    primary = next((f for f in files if f.get("filename", "").endswith(".jar")),
                   files[0] if files else None)
if primary is None:
    print("none")
    sys.exit(0)
print("update|%s|%s|%s|%s|%s" % (
    newest.get("version_number", ""),
    primary.get("filename", ""),
    primary.get("url", ""),
    primary.get("hashes", {}).get("sha1", ""),
    newest.get("id", ""),
))
PYEOF
}

# --- Minecraft: vanilla release update ------------------------------------------------
_su_minecraft_vanilla() {
    local manifest="$1" current="$2"
    local result="" latest="" index="" server_url="" server_sha1=""
    log "Vanilla Minecraft $current — checking Mojang for a newer release..."
    if ! result="$(_su_mojang_latest "$current")"; then
        warn "Could not reach Mojang's version manifest — skipping the Minecraft version check."
        _su_summary "Minecraft: version check failed (network) — skipped."
        return 0
    fi
    IFS='|' read -r latest index server_url server_sha1 <<< "$result"

    # Cache for the serverstatus dashboard updates panel (it never fetches
    # the network itself). index = releases behind latest (1 = second-newest).
    if [[ "$CHECK_ONLY" -ne 1 && "$index" =~ ^[0-9]+$ ]]; then
        printf '{\n  "latest": "%s",\n  "versions_behind": %s,\n  "checked": "%s"\n}\n' \
            "$latest" "$index" "$(date -Is)" | write_file "$CONFIG_DIR/mc-latest.json" 0644
    fi

    if [[ "$index" == "0" ]]; then
        log "Minecraft $current is already the latest release. Nothing to do."
        _su_summary "Minecraft: vanilla $current is up to date."
        return 0
    fi
    if [[ "$index" == "-1" ]]; then
        warn "Minecraft $current is not in Mojang's release list (snapshot or custom version)."
        warn "Latest release is $latest. Update manually if you want it — no automatic prompt for non-release versions."
        _su_summary "Minecraft: $current not in release list; latest is $latest (manual check)."
        return 0
    fi

    local question="" default="N"
    if [[ "$index" == "1" ]]; then
        log ""
        log "HIGHLY RECOMMENDED: update Minecraft $current -> $latest."
        log "Why: you are exactly one release behind. The newest release carries"
        log "the latest bug and security fixes and matches what players' clients"
        log "auto-update to, and a single-step jump is the smallest, lowest-risk"
        log "world upgrade there is. Waiting only turns this into a multi-version"
        log "jump later, which is where world-conversion problems actually happen."
        question="Update the Minecraft server from $current to $latest now?"
        default="Y"
    else
        log ""
        log "Minecraft update available: $current -> $latest ($index releases behind)."
        warn "This is a multi-version jump. World conversion is one-way: once the"
        warn "world loads in $latest it can never go back to $current. A backup is"
        warn "MANDATORY and will be taken before anything changes — do not skip it,"
        warn "and consider testing on a copy of the world if it matters to you."
        question="Update the Minecraft server from $current to $latest now?"
        default="N"
    fi

    if [[ "$CHECK_ONLY" -eq 1 ]]; then
        log "[check-only] Update available ($current -> $latest); not prompting or changing anything."
        _su_summary "Minecraft: vanilla update $current -> $latest available (check-only)."
        return 0
    fi
    if ! _su_prompt "$question" "$default"; then
        log "Skipping the Minecraft update; staying on $current."
        _su_summary "Minecraft: vanilla update to $latest declined."
        return 0
    fi
    if [[ -z "$server_url" ]]; then
        warn "Mojang listed $latest but gave no server jar URL — cannot update automatically."
        _su_summary "Minecraft: no server jar URL for $latest — skipped."
        return 0
    fi

    # Backup first, then download + verify BEFORE stopping the server, so
    # a failed download leaves the running server untouched.
    if ! _su_ensure_backup; then
        _su_summary "Minecraft: update to $latest aborted (backup)."
        return 0
    fi
    log "Downloading the Minecraft $latest server jar..."
    if ! run curl -fsSL -o "$MC_DIR/server.jar.new" "$server_url"; then
        warn "Download failed: $server_url — server left running on $current."
        run rm -f "$MC_DIR/server.jar.new"
        _su_summary "Minecraft: download of $latest failed — still on $current."
        return 0
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
        log "[DRY-RUN] would verify the new server jar SHA-1 against Mojang's manifest"
    elif [[ -n "$server_sha1" ]]; then
        if ! echo "$server_sha1  $MC_DIR/server.jar.new" | sha1sum -c - &>/dev/null; then
            warn "Downloaded server jar failed its SHA-1 check — discarding it. Server left running on $current."
            run rm -f "$MC_DIR/server.jar.new"
            _su_summary "Minecraft: $latest jar failed SHA-1 — still on $current."
            return 0
        fi
        log "New server jar SHA-1 verified."
    fi

    log "Stopping Minecraft, swapping the server jar, and restarting..."
    run systemctl stop minecraft.service
    if [[ -f "$MC_DIR/server.jar" || "$DRY_RUN" == "1" ]]; then
        run cp -a "$MC_DIR/server.jar" "$MC_DIR/server.jar.old"
    fi
    run mv "$MC_DIR/server.jar.new" "$MC_DIR/server.jar"
    run chown minecraft:minecraft "$MC_DIR/server.jar"
    _su_rewrite_manifest "$manifest" --mc-version "$latest" || true
    if ! run systemctl start minecraft.service; then
        warn "Minecraft did not start on $latest. Check: systemctl status minecraft"
        warn "Rollback: systemctl stop minecraft; mv $MC_DIR/server.jar.old $MC_DIR/server.jar; systemctl start minecraft"
        _su_summary "Minecraft: updated to $latest but service failed to start — see rollback note."
        return 0
    fi
    log "Minecraft updated $current -> $latest. Previous jar kept at $MC_DIR/server.jar.old."
    log "Watch the first start: journalctl -u minecraft -f"
    _su_summary "Minecraft: vanilla updated $current -> $latest (backup taken, old jar kept)."
    return 0
}

# --- Minecraft: modded per-mod updates (never a server-version prompt) ------------------
_su_minecraft_modded() {
    local manifest="$1" mc_version="$2" loader="$3" loader_version="$4"
    shift 4
    local -a mod_lines=("$@")
    log "Modded Minecraft $mc_version ($loader $loader_version) — checking mods one by one."
    log "Modded servers are never offered a Minecraft version update here:"
    log "a new release would break the pack. Only per-mod updates are checked."

    local changed=0
    local line name version file side source url _sha1
    for line in "${mod_lines[@]}"; do
        IFS='|' read -r _ name version file side source url _sha1 <<< "$line"

        if [[ "$side" == "client" || -z "$file" ]]; then
            log "  - $name $version (client-only): not on the server — check for updates manually: $url"
            continue
        fi

        if [[ "$source" != "modrinth" || "$url" != *"cdn.modrinth.com/data/"* ]]; then
            log "  - $name $version ($source): no automatic check for this source — check manually for a $mc_version/$loader update."
            continue
        fi

        # Modrinth CDN URLs embed project and version IDs:
        #   https://cdn.modrinth.com/data/<project>/versions/<version>/<file>
        local project_id="" current_version_id=""
        if [[ "$url" =~ cdn\.modrinth\.com/data/([^/]+)/versions/([^/]+)/ ]]; then
            project_id="${BASH_REMATCH[1]}"
            current_version_id="${BASH_REMATCH[2]}"
        fi
        if [[ -z "$project_id" ]]; then
            log "  - $name $version: could not read Modrinth IDs from its URL — check manually."
            continue
        fi

        local result=""
        if ! result="$(_su_modrinth_check "$project_id" "$current_version_id" "$loader" "$mc_version")"; then
            warn "  - $name: Modrinth check failed (network/API) — skipping this mod."
            continue
        fi
        case "$result" in
            uptodate)
                log "  - $name $version: up to date."
                if [[ "$CHECK_ONLY" -ne 1 ]]; then
                    _su_rewrite_manifest "$manifest" --mod-clear "$file" || true
                fi
                continue
                ;;
            none|"")
                log "  - $name $version: Modrinth lists no $mc_version/$loader file — check manually."
                continue
                ;;
        esac

        local _tag new_version new_file new_url new_sha1 _new_id
        IFS='|' read -r _tag new_version new_file new_url new_sha1 _new_id <<< "$result"
        log "  - $name: update available $version -> $new_version ($new_file)"
        if [[ "$CHECK_ONLY" -ne 1 ]]; then
            # Record for the serverstatus dashboard updates panel.
            _su_rewrite_manifest "$manifest" --mod-flag "$file" "$new_version" || true
        fi
        if [[ "$CHECK_ONLY" -eq 1 ]]; then
            log "    [check-only] not prompting or changing anything."
            _su_summary "Mod update available: $name $version -> $new_version (check-only)."
            continue
        fi
        if ! _su_prompt "Update $name from $version to $new_version?" Y; then
            log "    Skipping $name."
            _su_summary "Mod update declined: $name (staying on $version)."
            continue
        fi

        # Backup before the first change of the run.
        if ! _su_ensure_backup; then
            _su_summary "Mod updates aborted at $name (backup)."
            return 0
        fi
        log "    Downloading $new_file..."
        if ! run curl -fsSL -o "$MC_DIR/mods/.update-$new_file" "$new_url"; then
            warn "    Download failed for $name — keeping $version."
            run rm -f "$MC_DIR/mods/.update-$new_file"
            continue
        fi
        if [[ "$DRY_RUN" == "1" ]]; then
            log "    [DRY-RUN] would verify SHA-1, replace $file with $new_file, and update the manifest"
        elif [[ -n "$new_sha1" ]] && ! echo "$new_sha1  $MC_DIR/mods/.update-$new_file" | sha1sum -c - &>/dev/null; then
            warn "    $name update failed its SHA-1 check — discarding it, keeping $version."
            run rm -f "$MC_DIR/mods/.update-$new_file"
            continue
        fi
        run mv "$MC_DIR/mods/.update-$new_file" "$MC_DIR/mods/$new_file"
        if [[ "$file" != "$new_file" ]]; then
            run rm -f "$MC_DIR/mods/$file"
        fi
        run chown minecraft:minecraft "$MC_DIR/mods/$new_file"
        _su_rewrite_manifest "$manifest" --mod "$file" "$new_version" "$new_file" "$new_url" "$new_sha1" || true
        changed=$((changed + 1))
        log "    $name updated to $new_version."
        _su_summary "Mod updated: $name $version -> $new_version."
        warn "    Players must install $name $new_version too, or they cannot join."
    done

    if [[ "$changed" -gt 0 ]]; then
        log "Restarting Minecraft so the updated mods load (players will be disconnected)..."
        if ! run systemctl restart minecraft.service; then
            warn "Minecraft did not restart cleanly. Check: systemctl status minecraft"
            _su_summary "Minecraft: $changed mod(s) updated but restart failed."
        else
            _su_summary "Minecraft: restarted after $changed mod update(s)."
        fi
    elif [[ "$CHECK_ONLY" -ne 1 ]]; then
        _su_summary "Minecraft: modded $mc_version — no mod changes made."
    fi
    return 0
}

_su_minecraft_section() {
    local manifest=""
    if [[ -f "$CONFIG_DIR_RESOLVED/minecraft-manifest.json" ]]; then
        manifest="$CONFIG_DIR_RESOLVED/minecraft-manifest.json"
    elif [[ -f "$MC_DIR/manifest.json" ]]; then
        manifest="$MC_DIR/manifest.json"
    fi

    if [[ -z "$manifest" ]]; then
        if is_installed mcserver; then
            warn "Minecraft is marked installed but no manifest was found"
            warn "($CONFIG_DIR_RESOLVED/minecraft-manifest.json or $MC_DIR/manifest.json)."
            warn "Without it, serverupdate cannot tell vanilla from modded — skipping Minecraft updates."
            warn "Re-run the Minecraft module to regenerate the manifest."
            _su_summary "Minecraft: manifest missing — update check skipped."
        else
            log "Minecraft is not installed — skipping the Minecraft update check."
        fi
        return 0
    fi

    local parsed=""
    if command -v python3 &>/dev/null; then
        parsed="$(_su_parse_manifest "$manifest" 2>/dev/null || true)"
    fi
    local classification="" mc_version="" loader="" loader_version=""
    local -a mod_lines=()
    if [[ -n "$parsed" ]]; then
        local line key value
        while IFS= read -r line; do
            case "$line" in
                MOD'|'*) mod_lines+=("$line") ;;
                *=*)
                    key="${line%%=*}"
                    value="${line#*=}"
                    case "$key" in
                        classification) classification="$value" ;;
                        mc_version) mc_version="$value" ;;
                        loader) loader="$value" ;;
                        loader_version) loader_version="$value" ;;
                    esac
                    ;;
            esac
        done <<< "$parsed"
    else
        # Fallback without python3: enough to classify, not to list mods.
        classification="$(sed -n 's/.*"classification"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)"
        mc_version="$(sed -n 's/.*"mc_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)"
        loader="$(sed -n 's/.*"loader"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)"
        loader_version="$(sed -n 's/.*"loader_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)"
        warn "python3 not available — manifest parsed in fallback mode (mod list unavailable)."
    fi

    log "Minecraft manifest: classification=$classification version=$mc_version loader=$loader $loader_version"
    case "$classification" in
        vanilla)
            _su_minecraft_vanilla "$manifest" "$mc_version"
            ;;
        modded)
            _su_minecraft_modded "$manifest" "$mc_version" "$loader" "$loader_version" "${mod_lines[@]}"
            ;;
        *)
            warn "Manifest classification '$classification' is not vanilla/modded — skipping Minecraft updates."
            _su_summary "Minecraft: unknown classification '$classification' — skipped."
            ;;
    esac
    return 0
}

# --- Refresh installed tools / verify timer & services ----------------------------------
_su_refresh_tool() {
    local tool="$1"
    shift
    local dest="/usr/local/bin/$tool"
    local src="" candidate
    for candidate in "$@"; do
        if [[ -f "$candidate" ]]; then
            src="$candidate"
            break
        fi
    done
    if [[ -z "$src" ]]; then
        warn "No source copy of $tool found in $BASE_DIR — cannot refresh $dest."
        _su_summary "$tool: source not found in $BASE_DIR — not refreshed."
        return 0
    fi
    local src_real dest_real
    src_real="$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")"
    dest_real="$(readlink -f "$dest" 2>/dev/null || printf '%s' "$dest")"
    if [[ "$src_real" == "$dest_real" ]]; then
        log "$tool: already running from $dest — nothing to refresh."
        return 0
    fi
    if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
        log "$tool: $dest already matches $src."
        _su_summary "$tool: already current."
        return 0
    fi
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
        log "[check-only] $tool: $dest differs from $src — a full run would refresh it."
        _su_summary "$tool: refresh available (check-only)."
        return 0
    fi
    # Copy beside the destination and rename over it, so a running
    # serverupdate never has its own script truncated underneath it.
    run cp -a "$src" "$dest.new.$$"
    run chmod 0755 "$dest.new.$$"
    run mv "$dest.new.$$" "$dest"
    log "$tool: refreshed $dest from $src."
    _su_summary "$tool: refreshed from $BASE_DIR."
    return 0
}

_su_verify_backup_timer() {
    local -a candidates=(
        backup-server.timer
        thedisciple-backup.timer
        backup.timer
        server-backup.timer
        thedisciple-server-backup.timer
    )
    local timer enabled active
    for timer in "${candidates[@]}"; do
        enabled="$(systemctl is-enabled "$timer" 2>/dev/null || true)"
        case "$enabled" in
            enabled|disabled|static|indirect)
                active="$(_su_service_state "$timer")"
                log "Backup timer: $timer is $enabled, currently $active."
                if [[ "$enabled" == "disabled" ]]; then
                    warn "Backup timer $timer is DISABLED — scheduled backups are not running."
                    warn "Enable it with: systemctl enable --now $timer"
                fi
                _su_summary "Backup timer $timer: $enabled/$active."
                return 0
                ;;
        esac
    done
    if is_installed backup; then
        warn "Backup module is marked installed but no known backup timer was found"
        warn "(looked for: ${candidates[*]}). Check: systemctl list-timers"
        _su_summary "Backup timer: not found (backup module installed) — check manually."
    else
        log "Backup module not installed — no backup timer to verify."
    fi
    return 0
}

# --- Main ----------------------------------------------------------------------------------
main() {
    log "serverupdate — TheDisciple9149 Server Builder 1.1.0"
    if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: printing the plan only; nothing will change."
    elif [[ "$CHECK_ONLY" -eq 1 ]]; then
        log "CHECK-ONLY: reporting only; nothing will change."
    fi
    log "Library: $BASE_DIR"

    # 1. Network first.
    if declare -F check_network &>/dev/null; then
        if ! check_network; then
            if [[ "$DRY_RUN" == "1" || "$CHECK_ONLY" -eq 1 ]]; then
                warn "Network check failed — continuing in report mode; online checks may fail."
            else
                die "Network check failed. Fix the connection, then run serverupdate again."
            fi
        fi
    else
        warn "check_network is not available from lib/common.sh — continuing without it."
    fi

    # 2. Installed modules from markers.
    log ""
    log "Installed modules:"
    local -a known_modules=(basicupdate config api storage display mcserver mediaserver backup ai core)
    local module
    for module in "${known_modules[@]}"; do
        if is_installed "$module"; then
            log "  [installed]     $module"
        else
            log "  [not installed] $module"
        fi
    done

    # 3. System packages.
    log ""
    if [[ "$CHECK_ONLY" -eq 1 ]]; then
        log "Checking for package updates (check-only)..."
        local updates=""
        if command -v checkupdates &>/dev/null; then
            updates="$(checkupdates 2>/dev/null || true)"
        elif command -v pacman &>/dev/null; then
            updates="$(pacman -Qu 2>/dev/null || true)"
        fi
        if [[ -n "$updates" ]]; then
            log "Package updates available:"
            printf '%s\n' "$updates" | sed 's/^/  /'
            _su_summary "Packages: updates available (check-only; run serverupdate to apply)."
        else
            log "No package updates reported (or the check could not run)."
            _su_summary "Packages: no updates reported (check-only)."
        fi
    else
        log "Updating system packages (pacman -Syu)..."
        if ! run pacman -Syu; then
            warn "pacman -Syu did not complete cleanly — continuing with the remaining checks."
            _su_summary "Packages: pacman -Syu reported a problem."
        else
            _su_summary "Packages: pacman -Syu completed."
        fi
    fi

    # 4. Update installed pieces; re-apply nothing destructive.
    log ""
    log "Verifying installed server tools and services (nothing destructive is re-applied)..."
    _su_refresh_tool serverstatus "$BASE_DIR/serverstatus.py" "$BASE_DIR/serverstatus.sh"
    _su_refresh_tool serverupdate "$BASE_DIR/serverupdate.sh" "$BASE_DIR/serverupdate"
    _su_verify_backup_timer
    local jellyfin_state minecraft_state serverapi_state
    jellyfin_state="$(_su_service_state jellyfin.service)"
    minecraft_state="$(_su_service_state minecraft.service)"
    serverapi_state="$(_su_service_state serverapi.service)"
    log "Service states: jellyfin=$jellyfin_state, minecraft=$minecraft_state, serverapi=$serverapi_state"
    _su_summary "Services: jellyfin=$jellyfin_state, minecraft=$minecraft_state, serverapi=$serverapi_state."
    if is_installed ai; then
        local ai_state
        ai_state="$(_su_service_state ai-image.service)"
        log "Service state: ai-image=$ai_state"
        _su_summary "Services: ai-image=$ai_state."
    fi

    # 5. Minecraft updates from the manifest.
    log ""
    _su_minecraft_section

# 6a. API auto-install (decided Dec 17, 2026): the API is NOT an
# optional module and is never re-prompted. If a 1.0.x server (or a
# failed install) has no api marker, install it now — the phone app
# (1.2) and the dashboard (reads the API from 1.2) depend on it.
# Check-only and dry-run only report; they change nothing.
log ""
log "API module (auto-install, no prompt):"
if is_installed api; then
    log "  api: already installed."
elif [[ "$CHECK_ONLY" -eq 1 ]]; then
    log "  api: not installed — a full run would auto-install it (no prompt)."
    _su_summary "API module missing; a full serverupdate run will auto-install it."
elif [[ "$DRY_RUN" == "1" ]]; then
    log "  [DRY-RUN] api not installed — would auto-install it now (no prompt)."
elif declare -F api_module &>/dev/null; then
        log "  api: not installed — auto-installing now (the app and dashboard depend on it)..."
        if api_module; then
            if is_installed api; then
                _su_summary "API module auto-installed."
            else
                _su_summary "API module ran but was not marked installed (incomplete) — check the log above."
            fi
        else
            warn "The api module reported a failure — continuing with the summary."
            _su_summary "API module auto-install FAILED — re-run serverupdate after fixing the cause."
        fi
    else
        warn "Module function api_module is not available (missing $MODULES_DIR/api-module.sh?) — API NOT installed."
        _su_summary "API module unavailable (missing api-module.sh) — skipped."
    fi
# 6b. Re-prompt uninstalled optional modules (installer wording).
# The api module is deliberately absent from this list: see 6a.
log ""
log "Optional modules:"
# Wording and defaults match the installer exactly. Display is the
# exception: the installer runs display_module directly because that
# module asks its own desktop-choice question, so here it is run
# directly too (empty question = no wrapper prompt).
local -a optional_modules=(
    "storage|storage_module|Would you like to set up storage (data drives / RAID for media and backups)? (Y/n)|Y"
    "display|display_module||Y"
    "mcserver|mcserver_module|Would you like to install a Minecraft Server on your Arch Linux Server? (Y/n)|Y"
    "mediaserver|mediaserver_module|Would you like to install a Media Server (Jellyfin) on your Arch Linux Server? (Y/n)|Y"
    "backup|backup_module|Would you like to install automatic backups? (recommended) (Y/n)|Y"
    "ai|ai_module|Would you like to install the experimental AI module? It is experimental, may be slow, and may not work reliably on this hardware. (y/N)|N"
    )
    local entry opt_name opt_func opt_question opt_default
    for entry in "${optional_modules[@]}"; do
        IFS='|' read -r opt_name opt_func opt_question opt_default <<< "$entry"
        if is_installed "$opt_name"; then
            log "  $opt_name: already installed."
            continue
        fi
        if [[ "$CHECK_ONLY" -eq 1 ]]; then
            if [[ -n "$opt_question" ]]; then
                log "  $opt_name: not installed — a full run would ask: $opt_question"
            else
                log "  $opt_name: not installed — a full run would run $opt_func (it asks its own question)"
            fi
            continue
        fi
        if [[ "$DRY_RUN" == "1" ]]; then
            if [[ -n "$opt_question" ]]; then
                log "  [DRY-RUN] would ask: $opt_question (default $opt_default), then run $opt_func on yes"
            else
                log "  [DRY-RUN] would run $opt_func (it asks its own question)"
            fi
            continue
        fi
        if [[ -z "$opt_question" ]] || prompt_yes_no "$opt_question" "$opt_default"; then
            if declare -F "$opt_func" &>/dev/null; then
                log "Running the $opt_name module..."
                if "$opt_func"; then
                    if is_installed "$opt_name"; then
                        _su_summary "Optional module installed: $opt_name."
                    else
                        _su_summary "Optional module $opt_name ran but was not marked installed (skipped or incomplete)."
                    fi
                else
                    warn "The $opt_name module reported a failure — continuing with the summary."
                    _su_summary "Optional module $opt_name failed."
                fi
            else
                warn "Module function $opt_func is not available (missing $MODULES_DIR file?) — skipping $opt_name."
                _su_summary "Optional module $opt_name unavailable — skipped."
            fi
        else
            log "  $opt_name: skipped."
            _su_summary "Optional module declined: $opt_name."
        fi
    done

    # 7. Summary.
    log ""
    if [[ "$DRY_RUN" == "1" ]]; then
        log "=== serverupdate summary (dry-run plan — none of this was actually done) ==="
    else
        log "=== serverupdate summary ==="
    fi
    if [[ "${#SUMMARY_LINES[@]}" -eq 0 ]]; then
        log "  Nothing to report."
    else
        local summary_line
        for summary_line in "${SUMMARY_LINES[@]}"; do
            log "  - $summary_line"
        done
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
        log "Dry-run complete — nothing was changed."
    elif [[ "$CHECK_ONLY" -eq 1 ]]; then
        log "Check-only complete — nothing was changed."
    else
        log "serverupdate complete."
    fi
    return 0
}

main "$@"

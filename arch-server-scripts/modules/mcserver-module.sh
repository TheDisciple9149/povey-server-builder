#!/usr/bin/env bash
# =============================================================================
# mcserver-module.sh — Minecraft server module.
# TheDisciple9149 Server Builder 1.0.0.
#
# SOURCED by the installer (and by serverupdate). Sourcing this file only
# DEFINES mcserver_module and its helpers — it runs nothing. The entry
# script owns `set -euo pipefail` and sources lib/common.sh first, which
# provides: DRY_RUN, STATE_DIR, CONFIG_DIR, log/warn/die, run(),
# write_file(), prompt_yes_no(), mark_installed/is_installed,
# state_set/state_get, detect_lan_subnet/ip, check_network, backup_now.
# Globals used: ADMIN_USER, LAN_SUBNET, LAN_IP, SCRIPT_DIR, REPO_DIR.
#
# TWO PATHS
#   Recommended (default Yes): NeoForge 21.1.265 + Minecraft 1.21.1 at
#     /srv/minecraft as the dedicated `minecraft` system user, pinned mod
#     list below downloaded with SHA-1 verification, RAM 4G/8G, UFW
#     25565/tcp, systemd minecraft.service, CLIENT_MODS.md for players.
#   Custom: you pick the Minecraft version and loader (vanilla / Forge /
#     Fabric / NeoForge). The matching server is downloaded (vanilla via
#     Mojang's piston-meta JSON, Fabric via the Fabric meta API +
#     installer, Forge/NeoForge via their installer jars). A modpack drop
#     folder is created at /srv/minecraft/modpack-drop — drop jars in, or
#     point the prompt at a pack folder/.zip to copy in now.
#
# MANIFEST
#   Either path records $CONFIG_DIR/minecraft-manifest.json (copied to
#   /srv/minecraft/manifest.json): classification (vanilla|modded),
#   mc_version, loader, loader_version, mods[] (name, version, file,
#   side, source, url, sha1), installed date. serverupdate reads this to
#   decide how updates work: vanilla servers may move to a newer
#   Minecraft release; modded servers NEVER get a server-version update
#   prompt, only per-mod updates.
#
# THE HONEST BIT (mod sides)
#   A "server-only pack, nobody installs anything" only works for mods
#   that add no new content. The moment a mod adds a block, item, or GUI,
#   the loader makes players install that same mod or they can't join.
#   So the recommended list is split by side:
#     - server (players install these too): Create, Sophisticated
#       Backpacks/Core, Waystones, Balm.
#     - client (player list only, NOT on the server): Xaero's Minimap
#       and World Map. They do nothing server-side.
#
# MOD SOURCES
#   CurseForge CDN where the file ID is verified (Create, Balm); Modrinth
#   CDN for Waystones / Sophisticated Backpacks / Sophisticated Core —
#   their CurseForge file IDs could not be pulled from the file pages, and
#   the files are byte-identical (same SHA-1) on both sites. Modrinth
#   URLs embed the project/version IDs, which is what lets serverupdate
#   check those mods for updates through the Modrinth API later.
#
# WHAT IT CHANGES: /srv/minecraft (server, world, mods, configs), the
# minecraft system user, /etc/systemd/system/minecraft.service, one UFW
# rule (25565/tcp), and the manifest files above. It does NOT set
# eula=true for you — you accept the Minecraft EULA at the prompt, or the
# module stops unmarked and nothing starts.
#
# Idempotent and dry-run safe: re-running skips the loader install and
# any mod already present with a matching hash; in dry-run every
# download/write is printed through run()/write_file() and no network
# fetch is made.
# =============================================================================

# --- Small helpers (defined only; nothing runs on source) --------------------

# Escape a string for use inside a JSON double-quoted value.
_mcserver_json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# Append one mod object to the manifest being built. Relies on bash dynamic
# scoping: MC_MANIFEST_MODS_JSON and MC_MANIFEST_MOD_COUNT are locals of
# mcserver_module, visible (and assignable) from here.
# Args: name version file side source url sha1
_mcserver_manifest_add_mod() {
    local name="$1" version="$2" file="$3" side="$4" source="$5" url="$6" sha1="$7"
    local obj
    obj="$(printf '{"name": "%s", "version": "%s", "file": "%s", "side": "%s", "source": "%s", "url": "%s", "sha1": "%s"}' \
        "$(_mcserver_json_escape "$name")" \
        "$(_mcserver_json_escape "$version")" \
        "$(_mcserver_json_escape "$file")" \
        "$(_mcserver_json_escape "$side")" \
        "$(_mcserver_json_escape "$source")" \
        "$(_mcserver_json_escape "$url")" \
        "$(_mcserver_json_escape "$sha1")")"
    if [[ "${MC_MANIFEST_MOD_COUNT:-0}" -gt 0 ]]; then
        MC_MANIFEST_MODS_JSON+=", "
    fi
    MC_MANIFEST_MODS_JSON+="$obj"
    MC_MANIFEST_MOD_COUNT=$(( ${MC_MANIFEST_MOD_COUNT:-0} + 1 ))
}

# Pick an Arch JDK package for a Minecraft version.
#   1.21+ (and 1.20.5+) -> Java 21; 1.17-1.20.4 -> Java 17;
#   1.16 and older -> Java 8; anything newer than the 1.x line (e.g. a
#   future 26.x) -> the current JDK, with a warning to check requirements.
_mcserver_java_package() {
    local version="$1" major minor patch
    major="${version%%.*}"
    minor="$(printf '%s' "$version" | cut -d. -f2)"
    patch="$(printf '%s' "$version" | cut -d. -f3)"
    [[ "$minor" =~ ^[0-9]+$ ]] || minor=0
    [[ "$patch" =~ ^[0-9]+$ ]] || patch=0
    if [[ "$major" != "1" ]]; then
        printf 'jdk-openjdk'
    elif [[ "$minor" -ge 21 ]] || { [[ "$minor" -eq 20 ]] && [[ "$patch" -ge 5 ]]; }; then
        printf 'jdk21-openjdk'
    elif [[ "$minor" -ge 17 ]]; then
        printf 'jdk17-openjdk'
    else
        printf 'jre8-openjdk'
    fi
}

# Resolve a vanilla server jar through Mojang's piston-meta manifest.
# Prints "<download-url> <sha1>" on success. Python3 is used for the JSON
# parsing (allowed); it only reads the network and prints — the actual
# download still goes through run() in the caller. Never called in dry-run.
_mcserver_resolve_vanilla() {
    local mc_version="$1"
    python3 - "$mc_version" <<'PYEOF'
import json, sys, urllib.request

want = sys.argv[1]
headers = {"User-Agent": "TheDisciple9149-ServerBuilder/1.0.0"}

def fetch(url):
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)

manifest = fetch("https://piston-meta.mojang.com/mc/game/version_manifest_v2.json")
entry = next((v for v in manifest.get("versions", []) if v.get("id") == want), None)
if entry is None:
    sys.exit("Minecraft version %s not found in Mojang's version manifest" % want)
detail = fetch(entry["url"])
server = detail.get("downloads", {}).get("server")
if not server or not server.get("url"):
    sys.exit("Minecraft %s has no downloadable server jar" % want)
print("%s %s" % (server["url"], server.get("sha1", "")))
PYEOF
}

# Resolve Fabric loader/installer versions through the Fabric meta API.
# Args: requested loader version (may be empty = latest stable).
# Prints "<loader-version> <installer-version>". Never called in dry-run.
_mcserver_resolve_fabric() {
    local want_loader="$1"
    python3 - "$want_loader" <<'PYEOF'
import json, sys, urllib.request

want_loader = sys.argv[1]
headers = {"User-Agent": "TheDisciple9149-ServerBuilder/1.0.0"}

def fetch(url):
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)

loader = want_loader
if not loader:
    loaders = fetch("https://meta.fabricmc.net/v2/versions/loader")
    stable = [entry for entry in loaders if entry.get("stable")]
    if not stable:
        sys.exit("Fabric meta API returned no stable loader version")
    loader = stable[0]["version"]
installers = fetch("https://meta.fabricmc.net/v2/versions/installer")
stable_installers = [entry for entry in installers if entry.get("stable")]
if not stable_installers:
    sys.exit("Fabric meta API returned no stable installer version")
print("%s %s" % (loader, stable_installers[0]["version"]))
PYEOF
}

# Copy mod jars (and a config/ folder, if present) from a pack source into
# the server. Source may be a folder (with mods/ inside, or jars at its
# top level) or a .zip. Uses MC_DIR from the caller's scope. Destructive
# steps go through run(); in dry-run the copies are only printed.
_mcserver_copy_pack() {
    local src="$1"
    local -a jars=()
    local jar

    if [[ -f "$src" && "$src" == *.zip ]]; then
        log "Extracting modpack zip into $MC_DIR/modpack-drop/extracted ..."
        run mkdir -p "$MC_DIR/modpack-drop/extracted"
        run unzip -o "$src" -d "$MC_DIR/modpack-drop/extracted"
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
            log "[DRY-RUN] would then copy the extracted pack's jars into $MC_DIR/mods"
            return 0
        fi
        src="$MC_DIR/modpack-drop/extracted"
    fi

    if [[ ! -d "$src" ]]; then
        warn "Modpack source '$src' is not a folder or .zip — skipping the copy."
        return 0
    fi

    if [[ -d "$src/mods" ]]; then
        jars=( "$src"/mods/*.jar )
        if [[ -d "$src/config" ]]; then
            run mkdir -p "$MC_DIR/config"
            run cp -a "$src/config/." "$MC_DIR/config/"
        fi
    else
        jars=( "$src"/*.jar )
    fi

    if [[ ! -e "${jars[0]:-}" ]]; then
        warn "No .jar files found in '$src' — nothing copied."
        return 0
    fi
    run mkdir -p "$MC_DIR/mods"
    for jar in "${jars[@]}"; do
        [[ -e "$jar" ]] || continue
        run cp -a "$jar" "$MC_DIR/mods/"
    done
    log "Copied ${#jars[@]} mod jar(s) from $src into $MC_DIR/mods."
}

# --- The module ---------------------------------------------------------------
mcserver_module() {
    # --- Settings — change these to change the recommended server --------
    local MC_VERSION="1.21.1"
    local NEOFORGE_VERSION="21.1.265"
    local MC_DIR="/srv/minecraft"
    local MC_USER="minecraft"
    local MC_RAM_MIN="4G"
    local MC_RAM_MAX="8G"

    # Server mods: name|version|filename|download URL|sha1|CurseForge page
    # Pinned versions, checked Dec 3, 2026 for Minecraft 1.21.1 +
    # NeoForge 21.1.265. To add or remove a mod, add or delete one line.
    local -a SERVER_MODS=(
        "Create|6.0.10|create-1.21.1-6.0.10.jar|https://edge.forgecdn.net/files/7963/363/create-1.21.1-6.0.10.jar|0e97e49837bed766e6f28a4c95b04885d6acc353|https://www.curseforge.com/minecraft/mc-mods/create"
        "Sophisticated Backpacks|1.21.1-3.26.23.2263|sophisticatedbackpacks-1.21.1-3.26.23.2263.jar|https://cdn.modrinth.com/data/TyCTlI4b/versions/8YikAvYD/sophisticatedbackpacks-1.21.1-3.26.23.2263.jar|63a84fe0e3bb78fdaa55a0b2e6d97b00c3765d79|https://www.curseforge.com/minecraft/mc-mods/sophisticated-backpacks"
        "Sophisticated Core|1.21.1-1.5.44.2506|sophisticatedcore-1.21.1-1.5.44.2506.jar|https://cdn.modrinth.com/data/nmoqTijg/versions/rgBL8ySN/sophisticatedcore-1.21.1-1.5.44.2506.jar|b5a2a4dfa3f95502b1f83b627820b14e7a9a2108|https://www.curseforge.com/minecraft/mc-mods/sophisticated-core"
        "Waystones|21.1.47|waystones-neoforge-1.21.1-21.1.47.jar|https://cdn.modrinth.com/data/LOpKHB2A/versions/sE6fMBGR/waystones-neoforge-1.21.1-21.1.47.jar|51c3390c2555416979905f9d1b05ebc1a4de29c8|https://www.curseforge.com/minecraft/mc-mods/waystones"
        "Balm|21.0.67|balm-neoforge-1.21.1-21.0.67.jar|https://edge.forgecdn.net/files/9406/246/balm-neoforge-1.21.1-21.0.67.jar|68c95ca8a6a87d26199d43ff6978bc94949329e3|https://www.curseforge.com/minecraft/mc-mods/balm"
    )

    # Client-only mods: name|version|CurseForge page
    # These do NOT go on the server — Xaero's maps only run on the
    # player's game. They are listed in CLIENT_MODS.md for players.
    local -a CLIENT_MODS=(
        "Xaero's Minimap|26.6.0|https://www.curseforge.com/minecraft/mc-mods/xaeros-minimap"
        "Xaero's World Map|1.47.0|https://www.curseforge.com/minecraft/mc-mods/xaeros-world-map"
    )

    local recommended=1
    local loader="neoforge"
    local loader_version="$NEOFORGE_VERSION"
    local classification="modded"
    local exec_start=""
    local entry name version file url sha1 cfpage dest source
    local MC_MANIFEST_MODS_JSON=""
    local MC_MANIFEST_MOD_COUNT=0
    local config_dir="${CONFIG_DIR:-/etc/thedisciple-server}"

    log "Minecraft server setup (TheDisciple9149 Server Builder)."
    if is_installed mcserver; then
        log "Minecraft is already marked installed — re-running to verify/repair; existing files are kept."
    fi

    # --- Recommended or custom? -------------------------------------------
    log "TheDisciple's recommended setup is:"
    log "  Loader:        NeoForge $NEOFORGE_VERSION"
    log "  Minecraft:     $MC_VERSION"
    log "  Location:      $MC_DIR (system user '$MC_USER', port 25565)"
    log "  RAM:           ${MC_RAM_MIN} min / ${MC_RAM_MAX} max"
    log "  Server mods (players install these too):"
    for entry in "${SERVER_MODS[@]}"; do
        IFS='|' read -r name version _ _ _ _ <<< "$entry"
        log "    - $name $version"
    done
    log "  Client-only mods (NOT on the server, players only):"
    for entry in "${CLIENT_MODS[@]}"; do
        IFS='|' read -r name version _ <<< "$entry"
        log "    - $name $version"
    done

    if prompt_yes_no "Would you like to use TheDisciple's recommended setup?" Y; then
        recommended=1
    else
        recommended=0
    fi

    # --- Custom choices -----------------------------------------------------
    local custom_pack_path=""
    if [[ "$recommended" -eq 0 ]]; then
        log "Custom Minecraft setup."
        MC_VERSION=""
        while [[ -z "$MC_VERSION" ]]; do
            read -rp "Minecraft version (e.g. 1.21.1): " MC_VERSION || MC_VERSION=""
            if [[ ! "$MC_VERSION" =~ ^[A-Za-z0-9._-]+$ ]]; then
                warn "That does not look like a Minecraft version — try again (e.g. 1.21.1)."
                MC_VERSION=""
            fi
        done

        loader=""
        while [[ -z "$loader" ]]; do
            local loader_answer=""
            read -rp "Loader — vanilla, forge, fabric, or neoforge [vanilla]: " loader_answer || loader_answer=""
            loader_answer="${loader_answer,,}"
            loader_answer="${loader_answer// /}"
            case "$loader_answer" in
                ""|vanilla) loader="vanilla" ;;
                forge|fabric|neoforge) loader="$loader_answer" ;;
                *) warn "Please answer vanilla, forge, fabric, or neoforge." ;;
            esac
        done

        loader_version=""
        case "$loader" in
            vanilla)
                loader_version=""
                ;;
            fabric)
                read -rp "Fabric loader version (blank = latest stable): " loader_version || loader_version=""
                ;;
            forge)
                while [[ -z "$loader_version" ]]; do
                    read -rp "Forge version for Minecraft $MC_VERSION (e.g. 52.0.28 for 1.21.1): " loader_version || loader_version=""
                    [[ -n "$loader_version" ]] || warn "A Forge version is required so the right installer can be downloaded."
                done
                ;;
            neoforge)
                while [[ -z "$loader_version" ]]; do
                    read -rp "NeoForge version for Minecraft $MC_VERSION (e.g. 21.1.265 for 1.21.1): " loader_version || loader_version=""
                    [[ -n "$loader_version" ]] || warn "A NeoForge version is required so the right installer can be downloaded."
                done
                ;;
        esac
        log "Custom server: Minecraft $MC_VERSION, loader $loader${loader_version:+ $loader_version}."
    fi

    # --- Packages ------------------------------------------------------------
    local java_package
    java_package="$(_mcserver_java_package "$MC_VERSION")"
    if [[ "$java_package" == "jdk-openjdk" ]]; then
        warn "Minecraft $MC_VERSION is past the 1.x line — installing the current JDK ($java_package). Check Mojang's Java requirement if the server will not start."
    fi
    run pacman -S --needed --noconfirm "$java_package" curl unzip ufw python

    # --- Server user and folder ----------------------------------------------
    run mkdir -p "$MC_DIR"
    if ! id "$MC_USER" &>/dev/null; then
        run useradd --system --home-dir "$MC_DIR" --shell /usr/sbin/nologin "$MC_USER"
    fi

    # --- Download / install the server for the chosen loader ------------------
    local installer_url="" installer_jar=""
    case "$loader" in
        neoforge|forge)
            if [[ "$loader" == "neoforge" ]]; then
                installer_url="https://maven.neoforged.net/releases/net/neoforged/neoforge/${loader_version}/neoforge-${loader_version}-installer.jar"
                installer_jar="neoforge-installer.jar"
            else
                installer_url="https://maven.minecraftforge.net/net/minecraftforge/forge/${MC_VERSION}-${loader_version}/forge-${MC_VERSION}-${loader_version}-installer.jar"
                installer_jar="forge-installer.jar"
            fi
            if [[ ! -f "$MC_DIR/run.sh" ]]; then
                log "Installing $loader $loader_version for Minecraft $MC_VERSION..."
                if ! run curl -fsSL -o "$MC_DIR/$installer_jar" "$installer_url"; then
                    warn "Download failed: $installer_url"
                    warn "Check the $loader version number and your network, then re-run."
                    return 1
                fi
                run bash -c 'cd "$1" && java -jar "$2" --installServer' _ "$MC_DIR" "$installer_jar"
                run rm -f "$MC_DIR/$installer_jar"
                # The installer must leave a run.sh behind — if it didn't,
                # the install failed, and writing a service for a missing
                # run.sh would leave a broken unit. Stop here instead.
                if [[ "${DRY_RUN:-0}" == "1" ]]; then
                    log "[DRY-RUN] would verify $MC_DIR/run.sh exists ($loader installed OK)"
                elif [[ ! -f "$MC_DIR/run.sh" ]]; then
                    warn "ERROR: $loader install finished but $MC_DIR/run.sh is missing — the install failed."
                    warn "Very old Forge versions do not create run.sh; this module supports the modern installer layout."
                    return 1
                fi
            else
                log "$loader is already installed ($MC_DIR/run.sh exists), skipping the installer."
                log "Note: the existing loader version is kept; the manifest records $loader_version as requested."
            fi
            exec_start="/bin/bash $MC_DIR/run.sh nogui"
            ;;
        fabric)
            if [[ ! -f "$MC_DIR/fabric-server-launch.jar" ]]; then
                local fabric_installer_version="" resolved=""
                if [[ "${DRY_RUN:-0}" == "1" ]]; then
                    log "[DRY-RUN] would query https://meta.fabricmc.net/v2/versions/installer (and /loader if no version was given) for the latest stable Fabric versions"
                    [[ -n "$loader_version" ]] || loader_version="latest-stable"
                    fabric_installer_version="latest-stable"
                else
                    if ! resolved="$(_mcserver_resolve_fabric "$loader_version")"; then
                        warn "Could not resolve Fabric versions from the Fabric meta API — check the network and re-run."
                        return 1
                    fi
                    read -r loader_version fabric_installer_version <<< "$resolved"
                fi
                installer_url="https://maven.fabricmc.net/net/fabricmc/fabric-installer/${fabric_installer_version}/fabric-installer-${fabric_installer_version}.jar"
                log "Installing Fabric loader $loader_version (installer $fabric_installer_version) for Minecraft $MC_VERSION..."
                if ! run curl -fsSL -o "$MC_DIR/fabric-installer.jar" "$installer_url"; then
                    warn "Download failed: $installer_url"
                    return 1
                fi
                run bash -c 'cd "$1" && java -jar fabric-installer.jar server -mcversion "$2" -loader "$3" -downloadMinecraft' \
                    _ "$MC_DIR" "$MC_VERSION" "$loader_version"
                run rm -f "$MC_DIR/fabric-installer.jar"
                if [[ "${DRY_RUN:-0}" == "1" ]]; then
                    log "[DRY-RUN] would verify $MC_DIR/fabric-server-launch.jar exists (Fabric installed OK)"
                elif [[ ! -f "$MC_DIR/fabric-server-launch.jar" ]]; then
                    warn "ERROR: Fabric install finished but $MC_DIR/fabric-server-launch.jar is missing — the install failed."
                    return 1
                fi
            else
                log "Fabric is already installed ($MC_DIR/fabric-server-launch.jar exists), skipping the installer."
            fi
            exec_start="/usr/bin/java -Xms${MC_RAM_MIN} -Xmx${MC_RAM_MAX} -jar $MC_DIR/fabric-server-launch.jar nogui"
            ;;
        vanilla)
            # Skip the download only when a server jar is already there AND
            # the recorded manifest agrees on the version (or there is no
            # manifest yet). A different requested version re-downloads.
            local existing_version=""
            if [[ -f "$config_dir/minecraft-manifest.json" ]]; then
                existing_version="$(sed -n 's/.*"mc_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$config_dir/minecraft-manifest.json" | head -n 1)"
            fi
            if [[ -f "$MC_DIR/server.jar" && ( -z "$existing_version" || "$existing_version" == "$MC_VERSION" ) ]]; then
                log "Vanilla server jar already present at $MC_DIR/server.jar, skipping the download."
            else
                local vanilla_url="" vanilla_sha1="" resolved=""
                if [[ "${DRY_RUN:-0}" == "1" ]]; then
                    log "[DRY-RUN] would fetch https://piston-meta.mojang.com/mc/game/version_manifest_v2.json, find Minecraft $MC_VERSION, and read its server jar URL + SHA-1"
                    vanilla_url="<server jar URL for Minecraft $MC_VERSION from Mojang piston-meta>"
                else
                    if ! resolved="$(_mcserver_resolve_vanilla "$MC_VERSION")"; then
                        warn "Could not resolve the vanilla server jar for Minecraft $MC_VERSION from Mojang — check the version and network, then re-run."
                        return 1
                    fi
                    read -r vanilla_url vanilla_sha1 <<< "$resolved"
                fi
                log "Downloading the vanilla Minecraft $MC_VERSION server jar..."
                if ! run curl -fsSL -o "$MC_DIR/server.jar" "$vanilla_url"; then
                    warn "Download failed: $vanilla_url"
                    return 1
                fi
                if [[ "${DRY_RUN:-0}" == "1" ]]; then
                    log "[DRY-RUN] would verify the server jar SHA-1 against Mojang's manifest"
                elif [[ -n "$vanilla_sha1" ]]; then
                    if ! echo "$vanilla_sha1  $MC_DIR/server.jar" | sha1sum -c - &>/dev/null; then
                        warn "ERROR: downloaded server jar failed its SHA-1 check — removing it. Re-run to try again."
                        run rm -f "$MC_DIR/server.jar"
                        return 1
                    fi
                    log "Server jar SHA-1 verified."
                fi
            fi
            exec_start="/usr/bin/java -Xms${MC_RAM_MIN} -Xmx${MC_RAM_MAX} -jar $MC_DIR/server.jar nogui"
            ;;
    esac

    # The Forge/NeoForge installer writes its own user_jvm_args.txt, so
    # this MUST come after it runs, or the RAM values below never apply.
    # (Vanilla/Fabric take RAM from the service command line instead; the
    # file is still written so the setting lives in one obvious place.)
    write_file "$MC_DIR/user_jvm_args.txt" <<EOF
-Xms${MC_RAM_MIN}
-Xmx${MC_RAM_MAX}
EOF

    # --- EULA — never auto-accepted -------------------------------------------
    if [[ -f "$MC_DIR/eula.txt" ]] && grep -q '^eula=true' "$MC_DIR/eula.txt"; then
        log "Minecraft EULA already accepted ($MC_DIR/eula.txt)."
    else
        log "Minecraft cannot start until its EULA is accepted: https://aka.ms/MinecraftEULA"
        if prompt_yes_no "Do you accept the Minecraft EULA?" N; then
            write_file "$MC_DIR/eula.txt" <<'EOF'
eula=true
EOF
        else
            warn "EULA not accepted. The server files are in place but nothing was started and Minecraft is NOT marked installed."
            warn "Re-run the installer (or serverupdate) and accept the EULA to finish."
            return 0
        fi
    fi

    # --- Mods ------------------------------------------------------------------
    if [[ "$recommended" -eq 1 ]]; then
        # Check the list before anything downloads.
        log ""
        log "Server mods to install (Minecraft $MC_VERSION, NeoForge $NEOFORGE_VERSION):"
        for entry in "${SERVER_MODS[@]}"; do
            IFS='|' read -r name version _ _ _ _ <<< "$entry"
            log "  - $name $version"
        done
        log "Client-only (NOT installed on the server — players install these):"
        for entry in "${CLIENT_MODS[@]}"; do
            IFS='|' read -r name version _ <<< "$entry"
            log "  - $name $version"
        done
        log ""

        if prompt_yes_no "Download and install these server mods?" Y; then
            run mkdir -p "$MC_DIR/mods"
            for entry in "${SERVER_MODS[@]}"; do
                IFS='|' read -r name version file url sha1 cfpage <<< "$entry"
                dest="$MC_DIR/mods/$file"
                if [[ -f "$dest" ]] && echo "$sha1  $dest" | sha1sum -c - &>/dev/null; then
                    log "$name $version is already downloaded, skipping."
                else
                    log "Downloading $name $version..."
                    if ! run curl -fsSL -o "$dest" "$url"; then
                        warn "Download failed for $name: $url"
                        return 1
                    fi
                    if [[ "${DRY_RUN:-0}" == "1" ]]; then
                        log "[DRY-RUN] would verify SHA-1 and test the archive ($file)"
                    else
                        if ! echo "$sha1  $dest" | sha1sum -c - &>/dev/null; then
                            warn "ERROR: $name failed its SHA-1 check — removing the bad file. Re-run to try again."
                            run rm -f "$dest"
                            return 1
                        fi
                        if ! unzip -t -qq "$dest"; then
                            warn "ERROR: $name downloaded but is not a valid jar/zip — removing it. Re-run to try again."
                            run rm -f "$dest"
                            return 1
                        fi
                    fi
                    log "$name $version OK."
                fi
                source="curseforge"
                [[ "$url" == *"modrinth.com"* ]] && source="modrinth"
                _mcserver_manifest_add_mod "$name" "$version" "$file" "server" "$source" "$url" "$sha1"
            done
        else
            warn "Skipping mods. The NeoForge server will run without them; players then only need NeoForge itself."
        fi
        # Client-only mods are recorded too (side=client, no server file),
        # so the manifest is the complete picture for players and updates.
        for entry in "${CLIENT_MODS[@]}"; do
            IFS='|' read -r name version cfpage <<< "$entry"
            _mcserver_manifest_add_mod "$name" "$version" "" "client" "curseforge" "$cfpage" ""
        done
        classification="modded"
    else
        # Custom: modpack drop folder + optional copy-in.
        run mkdir -p "$MC_DIR/modpack-drop"
        run mkdir -p "$MC_DIR/mods"
        write_file "$MC_DIR/modpack-drop/README.txt" <<EOF
Modpack drop folder — TheDisciple9149 Server Builder
=====================================================

Drop mod .jar files in this folder ($MC_DIR/modpack-drop), then re-run
the installer or serverupdate: jars found here are copied into
$MC_DIR/mods and recorded in the manifest.

You can also drop a whole pack folder's contents here. If the pack has
mods/ and config/ folders, copy those folders' contents into
$MC_DIR/mods and $MC_DIR/config respectively (or re-run and give the
pack's path at the prompt — the copy is done for you).

Notes:
- Mods must match this server: Minecraft $MC_VERSION, loader $loader.
  A jar built for another version/loader will stop the server starting.
- Content mods (blocks/items/GUIs) must ALSO be installed by every
  player, same versions, or they cannot join.
- Restart the server after changing mods: systemctl restart minecraft
EOF
        log "Modpack drop folder: $MC_DIR/modpack-drop"
        log "Drop mod jars there any time, then re-run the installer or serverupdate to copy them in."
        log "Mods must match Minecraft $MC_VERSION / $loader, and content mods must also be installed by every player."
        if [[ "$loader" == "vanilla" ]]; then
            warn "Vanilla cannot load mods — jars copied in will simply be ignored until a loader is installed."
        fi

        read -rp "Path to a modpack folder or .zip to copy in now (blank to skip): " custom_pack_path || custom_pack_path=""
        if [[ -n "$custom_pack_path" ]]; then
            if [[ -e "$custom_pack_path" ]]; then
                _mcserver_copy_pack "$custom_pack_path"
            elif [[ "${DRY_RUN:-0}" == "1" ]]; then
                log "[DRY-RUN] would copy the modpack from $custom_pack_path into $MC_DIR/mods (path not checked in dry-run)"
            else
                warn "Path '$custom_pack_path' does not exist — skipping the copy. Use the drop folder instead."
            fi
        fi

        # Anything already sitting in the drop folder gets copied in too.
        local -a drop_jars=( "$MC_DIR"/modpack-drop/*.jar )
        if [[ -e "${drop_jars[0]:-}" ]]; then
            local drop_jar
            for drop_jar in "${drop_jars[@]}"; do
                run cp -a "$drop_jar" "$MC_DIR/mods/"
            done
            log "Copied ${#drop_jars[@]} jar(s) from the drop folder into $MC_DIR/mods."
        fi

        # Record whatever jars are actually in mods/ now. In dry-run the
        # copies above were only printed, so fall back to listing the
        # drop folder / given pack path for the printed manifest.
        local -a installed_jars=( "$MC_DIR"/mods/*.jar )
        if [[ ! -e "${installed_jars[0]:-}" && "${DRY_RUN:-0}" == "1" ]]; then
            installed_jars=( "$MC_DIR"/modpack-drop/*.jar )
            if [[ ! -e "${installed_jars[0]:-}" && -n "$custom_pack_path" && -d "$custom_pack_path" ]]; then
                if [[ -d "$custom_pack_path/mods" ]]; then
                    installed_jars=( "$custom_pack_path"/mods/*.jar )
                else
                    installed_jars=( "$custom_pack_path"/*.jar )
                fi
            fi
        fi
        local jar_path jar_file jar_sha1
        if [[ -e "${installed_jars[0]:-}" ]]; then
            for jar_path in "${installed_jars[@]}"; do
                [[ -e "$jar_path" ]] || continue
                jar_file="$(basename "$jar_path")"
                jar_sha1=""
                if [[ "${DRY_RUN:-0}" != "1" && -f "$MC_DIR/mods/$jar_file" ]]; then
                    jar_sha1="$(sha1sum "$MC_DIR/mods/$jar_file" | cut -d' ' -f1)"
                fi
                _mcserver_manifest_add_mod "${jar_file%.jar}" "unknown" "$jar_file" "server" "local" "" "$jar_sha1"
            done
        fi

        if [[ "$loader" != "vanilla" || "$MC_MANIFEST_MOD_COUNT" -gt 0 ]]; then
            classification="modded"
        else
            classification="vanilla"
        fi
    fi

    # --- Basic server settings (never overwrite an edited file) ---------------
    if [[ -f "$MC_DIR/server.properties" ]]; then
        log "Keeping existing $MC_DIR/server.properties."
    else
        write_file "$MC_DIR/server.properties" <<EOF
server-port=25565
motd=TheDisciple9149 Server
EOF
    fi

    # --- Player mod list (written to the server folder) -------------------------
    if [[ "$recommended" -eq 1 ]]; then
        {
            echo "# Mods players need — Minecraft $MC_VERSION, NeoForge $NEOFORGE_VERSION"
            echo ""
            echo "Install NeoForge $NEOFORGE_VERSION for Minecraft $MC_VERSION, then put"
            echo "these in your mods folder (1.21.1 NeoForge versions from CurseForge):"
            echo ""
            for entry in "${SERVER_MODS[@]}"; do
                IFS='|' read -r name version _ _ _ cfpage <<< "$entry"
                echo "- $name $version — $cfpage"
            done
            echo ""
            echo "Optional (client-only, not needed to join):"
            for entry in "${CLIENT_MODS[@]}"; do
                IFS='|' read -r name version cfpage <<< "$entry"
                echo "- $name $version — $cfpage"
            done
            echo ""
            echo "Full mod list, CurseForge links, and compatibility notes: see the"
            echo "Minecraft section of the Server Builder README on GitHub (TheDisciple9149)."
        } | write_file "$MC_DIR/CLIENT_MODS.md"
    elif [[ "$classification" == "modded" ]]; then
        {
            echo "# Mods players need — Minecraft $MC_VERSION, $loader $loader_version"
            echo ""
            echo "Install $loader $loader_version for Minecraft $MC_VERSION, then install"
            echo "the same content mods (blocks/items/GUIs) the server runs, same versions."
            echo "Server mod jars live in $MC_DIR/mods on the server; the manifest"
            echo "($MC_DIR/manifest.json) lists exactly what is installed."
            echo ""
            echo "Full mod list, CurseForge links, and compatibility notes: see the"
            echo "Minecraft section of the Server Builder README on GitHub (TheDisciple9149)."
        } | write_file "$MC_DIR/CLIENT_MODS.md"
    else
        {
            echo "# Vanilla server — Minecraft $MC_VERSION"
            echo ""
            echo "No mods and no loader: players join with a plain Minecraft $MC_VERSION client."
        } | write_file "$MC_DIR/CLIENT_MODS.md"
    fi

    # --- Manifest ----------------------------------------------------------------
    local installed_date manifest_json
    installed_date="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    manifest_json="$(printf '{\n  "classification": "%s",\n  "mc_version": "%s",\n  "loader": "%s",\n  "loader_version": "%s",\n  "mods": [%s],\n  "installed": "%s"\n}' \
        "$(_mcserver_json_escape "$classification")" \
        "$(_mcserver_json_escape "$MC_VERSION")" \
        "$(_mcserver_json_escape "$loader")" \
        "$(_mcserver_json_escape "$loader_version")" \
        "$MC_MANIFEST_MODS_JSON" \
        "$installed_date")"
    run mkdir -p "$config_dir"
    printf '%s\n' "$manifest_json" | write_file "$config_dir/minecraft-manifest.json"
    printf '%s\n' "$manifest_json" | write_file "$MC_DIR/manifest.json"
    log "Manifest written: $config_dir/minecraft-manifest.json (copy: $MC_DIR/manifest.json)"

    # --- Service ------------------------------------------------------------------
    write_file /etc/systemd/system/minecraft.service <<EOF
[Unit]
Description=Minecraft Server (TheDisciple9149 Server Builder)
After=network.target

[Service]
User=$MC_USER
WorkingDirectory=$MC_DIR
ExecStart=$exec_start
Restart=on-failure
RestartSec=10
ProtectSystem=strict
ReadWritePaths=$MC_DIR

[Install]
WantedBy=multi-user.target
EOF

    run systemctl daemon-reload
    run systemctl enable minecraft.service

    # --- Firewall -------------------------------------------------------------------
    # The Minecraft port. (SSH stays LAN-only — that rule lives elsewhere.)
    run ufw allow 25565/tcp

    # --- Permissions and start ---------------------------------------------------------
    run chown -R "$MC_USER:$MC_USER" "$MC_DIR"
    if ! run systemctl restart minecraft.service; then
        warn "The server did not start. Check with: systemctl status minecraft"
        warn "Logs: journalctl -u minecraft -f"
    fi

    mark_installed mcserver

    # --- Client instructions -------------------------------------------------------------
    log ""
    log "Minecraft server is starting. The first start takes a few minutes"
    log "while it generates the world."
    log "Check it with: systemctl status minecraft"
    log "Logs: journalctl -u minecraft -f"
    log ""
    log "CLIENT instructions — what players need to join:"
    if [[ "$recommended" -eq 1 ]]; then
        log "  1. Minecraft $MC_VERSION with NeoForge $NEOFORGE_VERSION installed."
        log "  2. These mods in their mods folder (same versions as the server):"
        for entry in "${SERVER_MODS[@]}"; do
            IFS='|' read -r name version _ _ _ cfpage <<< "$entry"
            log "       - $name $version — $cfpage"
        done
        log "  3. Optional client-only extras (not needed to join):"
        for entry in "${CLIENT_MODS[@]}"; do
            IFS='|' read -r name version cfpage <<< "$entry"
            log "       - $name $version — $cfpage"
        done
    elif [[ "$classification" == "modded" ]]; then
        log "  1. Minecraft $MC_VERSION with $loader $loader_version installed."
        log "  2. The same content mods the server runs (see $MC_DIR/manifest.json), same versions."
    else
        log "  Plain Minecraft $MC_VERSION — no loader, no mods."
    fi
    log "  Player mod list file: $MC_DIR/CLIENT_MODS.md"
    log "  Also check the Minecraft section of the Server Builder README on"
    log "  GitHub (TheDisciple9149) for the full mod list, CurseForge links,"
    log "  and compatibility notes before handing this out to players."
    return 0
}

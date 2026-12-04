#!/usr/bin/env bash
# =============================================================================
# mcserver-module.sh — NeoForge 1.21.1 Minecraft server + modpack.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
# Safe to re-run: it skips the NeoForge install and any mod that is already
# downloaded with a matching hash.
#
# WHAT IT DOES
#   1. Installs the NeoForge 1.21.1 server (pinned 21.1.265) at /srv/minecraft
#      as the dedicated `minecraft` system user, with a systemd service.
#   2. Prints the full mod list (name, version, side) and asks you to
#      confirm it BEFORE downloading anything. That is the double-check
#      step — nothing downloads until you say yes.
#   3. Downloads the server mods with a SHA-1 check, so a bad or truncated
#      file can't break the server, and writes CLIENT_MODS.md in
#      /srv/minecraft: the exact list your friends need to install to join.
#   4. Writes user_jvm_args.txt AFTER the installer runs (the installer
#      creates its own copy first — writing before it would be ignored),
#      opens port 25565, and starts the server.
#
# THE HONEST BIT (read this before you run it)
#   A "server-only pack, nobody installs anything" only works for mods that
#   add no new content. The moment a mod adds a block, item, or GUI,
#   NeoForge makes players install that same mod or they can't join.
#   So the list below is split by side:
#     - server (players install these too): Create, Sophisticated
#       Backpacks/Core, Waystones, Balm. They add blocks and items, so
#       there is no way around the client install.
#     - client-only (player list only, NOT on the server): Xaero's Minimap
#       and World Map. They do nothing server-side.
#
# MOD SOURCES
#   CurseForge CDN where the file ID is verified (Create, Balm); Modrinth
#   CDN for Waystones / Sophisticated Backpacks / Sophisticated Core —
#   their CurseForge file IDs could not be pulled from the file pages, and
#   the files are byte-identical (same SHA-1) on both sites.
#
# RULES FOR THIS PROJECT
#   Bash first. Python is used for ONE thing only: nothing here — this
#   module is pure Bash. (The original plan used Python for JSON; the mod
#   list is pinned in the table below instead, so no parser is needed.)
#
# WHAT IT CHANGES: /srv/minecraft (server, world, mods, configs), the
# minecraft system user, /etc/systemd/system/minecraft.service, one UFW
# rule (25565/tcp). It does NOT set eula=true for you — you accept the
# Minecraft EULA at the prompt.
# =============================================================================

set -euo pipefail

# --- Settings — change these to change the server --------------------
MC_VERSION="1.21.1"
NEOFORGE_VERSION="21.1.265"
MC_DIR="/srv/minecraft"
MC_USER="minecraft"
MC_RAM_MIN="4G"
MC_RAM_MAX="8G"
NEOFORGE_INSTALLER_URL="https://maven.neoforged.net/releases/net/neoforged/neoforge/${NEOFORGE_VERSION}/neoforge-${NEOFORGE_VERSION}-installer.jar"

# --- Mods -------------------------------------------------------------
# Server mods: name|version|filename|download URL|sha1|CurseForge page
# These are pinned versions, checked Dec 3, 2026 for Minecraft 1.21.1 +
# NeoForge 21.1.265. To add or remove a mod, add or delete one line.
SERVER_MODS=(
    "Create|6.0.10|create-1.21.1-6.0.10.jar|https://edge.forgecdn.net/files/7963/363/create-1.21.1-6.0.10.jar|0e97e49837bed766e6f28a4c95b04885d6acc353|https://www.curseforge.com/minecraft/mc-mods/create"
    "Sophisticated Backpacks|1.21.1-3.26.23.2263|sophisticatedbackpacks-1.21.1-3.26.23.2263.jar|https://cdn.modrinth.com/data/TyCTlI4b/versions/8YikAvYD/sophisticatedbackpacks-1.21.1-3.26.23.2263.jar|63a84fe0e3bb78fdaa55a0b2e6d97b00c3765d79|https://www.curseforge.com/minecraft/mc-mods/sophisticated-backpacks"
    "Sophisticated Core|1.21.1-1.5.44.2506|sophisticatedcore-1.21.1-1.5.44.2506.jar|https://cdn.modrinth.com/data/nmoqTijg/versions/rgBL8ySN/sophisticatedcore-1.21.1-1.5.44.2506.jar|b5a2a4dfa3f95502b1f83b627820b14e7a9a2108|https://www.curseforge.com/minecraft/mc-mods/sophisticated-core"
    "Waystones|21.1.47|waystones-neoforge-1.21.1-21.1.47.jar|https://cdn.modrinth.com/data/LOpKHB2A/versions/sE6fMBGR/waystones-neoforge-1.21.1-21.1.47.jar|51c3390c2555416979905f9d1b05ebc1a4de29c8|https://www.curseforge.com/minecraft/mc-mods/waystones"
    "Balm|21.0.67|balm-neoforge-1.21.1-21.0.67.jar|https://edge.forgecdn.net/files/9406/246/balm-neoforge-1.21.1-21.0.67.jar|68c95ca8a6a87d26199d43ff6978bc94949329e3|https://www.curseforge.com/minecraft/mc-mods/balm"
)

# Client-only mods: name|version|CurseForge page
# These do NOT go on the server — Xaero's maps only run on the player's
# game. They are listed in CLIENT_MODS.md so players know to install them.
CLIENT_MODS=(
    "Xaero's Minimap|26.6.0|https://www.curseforge.com/minecraft/mc-mods/xaeros-minimap"
    "Xaero's World Map|1.47.0|https://www.curseforge.com/minecraft/mc-mods/xaeros-world-map"
)

echo "Setting up the Minecraft server..."

# --- Packages ----------------------------------------------------------
run pacman -S --needed --noconfirm jdk21-openjdk curl unzip ufw

# --- Server user and folder --------------------------------------------
run mkdir -p "$MC_DIR"
if ! id "$MC_USER" &>/dev/null; then
    run useradd --system --home-dir "$MC_DIR" --shell /usr/sbin/nologin "$MC_USER"
fi

# --- NeoForge ------------------------------------------------------------
if [[ ! -f "$MC_DIR/run.sh" ]]; then
    echo "Installing NeoForge $NEOFORGE_VERSION for Minecraft $MC_VERSION..."
    run curl -fsSL -o "$MC_DIR/neoforge-installer.jar" "$NEOFORGE_INSTALLER_URL"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "[DRY-RUN] (in $MC_DIR) java -jar neoforge-installer.jar --installServer"
    else
        (cd "$MC_DIR" && java -jar neoforge-installer.jar --installServer)
    fi
    run rm -f "$MC_DIR/neoforge-installer.jar"
    # The installer must leave a run.sh behind — if it didn't, the install
    # failed, and writing a service for a missing run.sh would leave a
    # broken unit. Stop here with a clear error instead.
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "[DRY-RUN] would verify $MC_DIR/run.sh exists (NeoForge installed OK)"
    elif [[ ! -f "$MC_DIR/run.sh" ]]; then
        echo "ERROR: NeoForge install finished but $MC_DIR/run.sh is missing — the install failed."
        exit 1
    fi
else
    echo "NeoForge is already installed, skipping."
fi

# The installer writes its own user_jvm_args.txt, so this MUST come after
# it runs, or the RAM values below never apply.
write_file "$MC_DIR/user_jvm_args.txt" <<EOF
-Xms${MC_RAM_MIN}
-Xmx${MC_RAM_MAX}
EOF

# --- EULA ------------------------------------------------------------------
if [[ ! -f "$MC_DIR/eula.txt" ]]; then
    read -rp "Accept the Minecraft EULA (https://aka.ms/MinecraftEULA)? (y/n): " accept_eula
    if [[ "${accept_eula,,}" != "y" && "${accept_eula,,}" != "yes" ]]; then
        echo "EULA not accepted. The server cannot start without it."
        exit 1
    fi
    write_file "$MC_DIR/eula.txt" <<'EOF'
eula=true
EOF
fi

# --- Mod list — check it before anything downloads -------------------------
echo ""
echo "Server mods to install (Minecraft $MC_VERSION, NeoForge $NEOFORGE_VERSION):"
for entry in "${SERVER_MODS[@]}"; do
    IFS='|' read -r name version _ _ _ _ <<< "$entry"
    echo "  - $name $version"
done
echo "Client-only (NOT installed on the server — players install these):"
for entry in "${CLIENT_MODS[@]}"; do
    IFS='|' read -r name version _ <<< "$entry"
    echo "  - $name $version"
done
echo ""
read -rp "Download and install these server mods? (y/n): " install_mods

if [[ "${install_mods,,}" == "y" || "${install_mods,,}" == "yes" ]]; then
    run mkdir -p "$MC_DIR/mods"
    for entry in "${SERVER_MODS[@]}"; do
        IFS='|' read -r name version file url sha1 _ <<< "$entry"
        dest="$MC_DIR/mods/$file"
        if [[ -f "$dest" ]] && echo "$sha1  $dest" | sha1sum -c - &>/dev/null; then
            echo "$name $version is already downloaded, skipping."
            continue
        fi
        echo "Downloading $name $version..."
        run curl -fsSL -o "$dest" "$url"
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
            echo "[DRY-RUN] would verify SHA-1 and test the archive ($file)"
        else
            echo "$sha1  $dest" | sha1sum -c -
            unzip -t -qq "$dest"
        fi
        echo "$name $version OK."
    done
else
    echo "Skipping mods. The server will run without them."
fi

# --- Basic server settings ---------------------------------------------------
write_file "$MC_DIR/server.properties" <<EOF
server-port=25565
motd=Povey Server
EOF

# --- Player mod list (written to the server folder) ---------------------------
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
} | write_file "$MC_DIR/CLIENT_MODS.md"

# --- Service ------------------------------------------------------------------
write_file /etc/systemd/system/minecraft.service <<EOF
[Unit]
Description=Minecraft NeoForge Server
After=network.target

[Service]
User=$MC_USER
WorkingDirectory=$MC_DIR
ExecStart=$MC_DIR/run.sh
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
# The Minecraft port. (SSH stays LAN-only — that rule lives in the main script.)
run ufw allow 25565/tcp

# --- Permissions and start ---------------------------------------------------------
run chown -R "$MC_USER:$MC_USER" "$MC_DIR"
if ! run systemctl restart minecraft.service; then
    echo "Warning: the server did not start. Check with: systemctl status minecraft"
fi

echo ""
echo "Minecraft server is starting. The first start takes a few minutes"
echo "while it generates the world."
echo "Check it with: systemctl status minecraft"
echo "Logs: journalctl -u minecraft -f"
echo "Player mod list: $MC_DIR/CLIENT_MODS.md"

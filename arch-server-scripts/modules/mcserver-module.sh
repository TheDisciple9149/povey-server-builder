#!/usr/bin/env bash
# mcserver-module.sh — NeoForge 1.21.1 Minecraft server + modpack
#
# Sourced by the main builder script (runs as root — the main script
# already checks for root, and set -euo pipefail carries over when sourced).
# Safe to re-run: it skips the NeoForge install and any mod that is
# already downloaded with a matching hash.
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
# Download source: CurseForge CDN where the file ID is verified, Modrinth
# CDN for Waystones / Sophisticated Backpacks / Sophisticated Core —
# their CurseForge file IDs could not be pulled from the file pages, and
# the files are byte-identical (same SHA-1) on both sites.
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
pacman -S --needed --noconfirm jdk21-openjdk curl unzip ufw

# --- Server user and folder --------------------------------------------
mkdir -p "$MC_DIR"
if ! id "$MC_USER" &>/dev/null; then
    useradd --system --home-dir "$MC_DIR" --shell /usr/sbin/nologin "$MC_USER"
fi

# --- NeoForge ------------------------------------------------------------
if [[ ! -f "$MC_DIR/run.sh" ]]; then
    echo "Installing NeoForge $NEOFORGE_VERSION for Minecraft $MC_VERSION..."
    curl -fsSL -o "$MC_DIR/neoforge-installer.jar" "$NEOFORGE_INSTALLER_URL"
    (cd "$MC_DIR" && java -jar neoforge-installer.jar --installServer)
    rm -f "$MC_DIR/neoforge-installer.jar"
else
    echo "NeoForge is already installed, skipping."
fi

# The installer writes its own user_jvm_args.txt, so this MUST come after
# it runs, or the RAM values below never apply.
cat > "$MC_DIR/user_jvm_args.txt" <<EOF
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
    echo "eula=true" > "$MC_DIR/eula.txt"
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
    mkdir -p "$MC_DIR/mods"
    for entry in "${SERVER_MODS[@]}"; do
        IFS='|' read -r name version file url sha1 _ <<< "$entry"
        dest="$MC_DIR/mods/$file"
        if [[ -f "$dest" ]] && echo "$sha1  $dest" | sha1sum -c - &>/dev/null; then
            echo "$name $version is already downloaded, skipping."
            continue
        fi
        echo "Downloading $name $version..."
        curl -fsSL -o "$dest" "$url"
        echo "$sha1  $dest" | sha1sum -c -
        unzip -t -qq "$dest"
        echo "$name $version OK."
    done
else
    echo "Skipping mods. The server will run without them."
fi

# --- Basic server settings ---------------------------------------------------
cat > "$MC_DIR/server.properties" <<EOF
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
} > "$MC_DIR/CLIENT_MODS.md"

# --- Service ------------------------------------------------------------------
cat > /etc/systemd/system/minecraft.service <<EOF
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

systemctl daemon-reload
systemctl enable minecraft.service

# --- Firewall -------------------------------------------------------------------
# The Minecraft port. (SSH stays LAN-only — that rule lives in the main script.)
ufw allow 25565/tcp

# --- Permissions and start ---------------------------------------------------------
chown -R "$MC_USER:$MC_USER" "$MC_DIR"
if ! systemctl restart minecraft.service; then
    echo "Warning: the server did not start. Check with: systemctl status minecraft"
fi

echo ""
echo "Minecraft server is starting. The first start takes a few minutes"
echo "while it generates the world."
echo "Check it with: systemctl status minecraft"
echo "Logs: journalctl -u minecraft -f"
echo "Player mod list: $MC_DIR/CLIENT_MODS.md"
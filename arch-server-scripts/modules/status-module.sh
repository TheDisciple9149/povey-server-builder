#!/usr/bin/env bash
# status-module.sh — install the poveyserverstatus live monitor.
# After this, run `poveyserverstatus` in any terminal for a live dashboard:
# network, Minecraft players, storage, CPU/memory/GPU, and services.
# Runs as root (the main script escalates with sudo first).

set -euo pipefail

echo "Status monitor module running."
sleep 1

MONITOR_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/poveyserverstatus"
MONITOR_DEST="/usr/local/bin/poveyserverstatus"

if [[ ! -f "$MONITOR_SRC" ]]; then
    echo "WARNING: poveyserverstatus not found next to the script ($MONITOR_SRC) — skipping."
else
    cp "$MONITOR_SRC" "$MONITOR_DEST"
    chmod +x "$MONITOR_DEST"
    echo "Installed poveyserverstatus to $MONITOR_DEST"
    echo "Testing one snapshot..."
    "$MONITOR_DEST" --once || echo "WARNING: poveyserverstatus --once had an issue — try running it by hand."
fi

echo "Status monitor module done."

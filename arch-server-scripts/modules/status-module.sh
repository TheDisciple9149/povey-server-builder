#!/usr/bin/env bash
# =============================================================================
# status-module.sh — install the poveyserverstatus live monitor.
# Part of povey-server-builder. Sourced by server-build.sh (runs as root).
#
# WHAT IT DOES
#   Copies poveyserverstatus (which ships next to server-build.sh) to
#   /usr/local/bin and runs one snapshot (--once) to prove it works.
#   After this, run `poveyserverstatus` in any terminal for a live
#   dashboard: network, Minecraft players, storage, CPU/memory/GPU,
#   and services.
#
# WHAT IT CHANGES: one file, /usr/local/bin/poveyserverstatus. Nothing else.
# =============================================================================

set -euo pipefail

echo "Status monitor module running."
sleep 1

MONITOR_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/poveyserverstatus"
MONITOR_DEST="/usr/local/bin/poveyserverstatus"

if [[ ! -f "$MONITOR_SRC" ]]; then
    echo "WARNING: poveyserverstatus not found next to the script ($MONITOR_SRC) — skipping."
else
    run cp "$MONITOR_SRC" "$MONITOR_DEST"
    run chmod +x "$MONITOR_DEST"
    echo "Installed poveyserverstatus to $MONITOR_DEST"
    # In dry-run the file was never installed, so the test run would fail
    # for a rehearsal-only reason — say so instead of running it.
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "[DRY-RUN] would test: $MONITOR_DEST --once"
    else
        echo "Testing one snapshot..."
        "$MONITOR_DEST" --once || echo "WARNING: poveyserverstatus --once had an issue — try running it by hand."
    fi
fi

echo "Status monitor module done."

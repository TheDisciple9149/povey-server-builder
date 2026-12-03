#!/usr/bin/env bash

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Re-running with sudo..."
    exec sudo "$0" "$@"
fi

sleep 1
echo "Povey Server Builder is running as root."
sleep 1
echo "Welcome!"
sleep 2
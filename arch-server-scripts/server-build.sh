#!/usr/bin/env bash

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Re-running with sudo..."
    exec sudo "$0" "$@"
fi

sleep 1
echo "Povey's Server Builder is running."
sleep 1
echo "Welcome!"
sleep 2
echo "This script will set up your server environment."
sleep 2

echo "Starting basic system update..."
source "$(dirname "$0")/modules/basicupdate-module.sh"
sleep 1

echo "Starting system setup..."
source "$(dirname "$0")/modules/setup-module.sh"
sleep 1

echo "Starting hardware/software configuration..."
source "$(dirname "$0")/modules/config-module.sh"
sleep 1

echo "Starting Minecraft server setup..."
source "$(dirname "$0")/modules/mcserver-module.sh"
sleep 1
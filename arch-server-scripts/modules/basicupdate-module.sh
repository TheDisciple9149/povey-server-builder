#!/usr/bin/env bash

echo "Basic Update Module running."
sleep 1

echo "Update..."
pacman -Sy
sleep 2

echo "Upgrade..."
pacman -Su --noconfirm
sleep 2

# From here, add a system that lists the current root user, network status in a simple "Connected, Secured" manner, and if all systems are running smoothly. If any issues are detected, the script should log them to a file called "system_status.log" in the current directory.

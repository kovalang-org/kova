#!/usr/bin/env bash
# needs: python3 loopback
# serial
set -euo pipefail
here=$(dirname "$(realpath "$0")")
mkdir pkg
cp "$here/server/main.kova" pkg/kova-server.kova
timeout -k 2s 75s "$1" build --out-dir=. --release pkg/kova-server.kova
# The driver's deadline ends 10 s before the runner's 150 s watchdog, so its message is the one reported.
exec python3 -B "$here/idle.py" --idle 10000 --budget $((140 - SECONDS)) -- ./kova-server

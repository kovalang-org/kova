#!/usr/bin/env bash
# needs: python3 loopback
set -euo pipefail
here=$(dirname "$0")
"$1" build --release --out-dir="$3/out" "$here"
python3 "$here/peer.py" "$3/out/idle"

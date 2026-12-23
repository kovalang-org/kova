#!/usr/bin/env bash
# needs: cc
# Many processes at one reuse file (src/reuse/): fillers killed and stopped at each step, damage, two that
# replace it at once, a file that can't grow, a directory that can't be written.
set -euo pipefail
exec python3 "$(dirname "$0")/probe.py" "$1" "$3"

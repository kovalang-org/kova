#!/usr/bin/env bash
# needs: clang readelf python3
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1"

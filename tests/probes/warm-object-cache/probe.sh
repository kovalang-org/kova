#!/usr/bin/env bash
# needs: cc clang nm
# variants: system sanitized-run sanitized-build library-and-pure
# tier: full
set -euo pipefail
exec python3 "$(dirname "$0")/probe.py" "$1" "$3" "$4"

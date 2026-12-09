#!/usr/bin/env bash
# needs: clang python3 loopback
# variants: release threaded dev asan tsan
# fast: release tsan
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1" "$4"

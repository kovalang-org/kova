#!/usr/bin/env bash
# needs: clang
# variants: release asan tsan
# fast: release tsan
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1" "$4"

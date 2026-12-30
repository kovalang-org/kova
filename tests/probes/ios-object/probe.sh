#!/usr/bin/env bash
# needs: python3 xcrun
# opt-in: ios
# Compares both slices with Apple's Clang. Needs Xcode with both iOS SDKs, but no running simulator.
set -eu
exec python3 -E "$(dirname -- "$(realpath -- "$0")")/ios_object.py" "$1" "$3"

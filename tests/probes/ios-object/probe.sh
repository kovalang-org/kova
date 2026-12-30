#!/usr/bin/env bash
# needs: python3.11 xcrun
# opt-in: ios
# Compare both SDKs with Apple's Clang. With iOS archives installed, also link a Swift app and
# run it on a simulator we create and delete.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
python3.11 -E "$here/ios_object.py" "$1" "$3"
exec python3.11 -E "$here/ios_library.py" "$1" "$3/app-host"

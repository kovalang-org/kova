#!/usr/bin/env bash
# needs: python3
# android-ndk: it compares kova with the NDK's Clang and reads objects with its tools
# Code and C headers for Android against the user's NDK: the macros its Clang predefines, and the objects, which hold
# position-independent code for the oldest processors. Nothing runs.
set -eu
exec python3 -E "$(dirname -- "$(realpath -- "$0")")/android_ndk.py" "$1" "$3"

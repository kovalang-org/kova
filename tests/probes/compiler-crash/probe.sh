#!/usr/bin/env bash
# What the compiler says as it crashes, by faults forced inside its own process, and what it says
# of a program and a test that crash.
# needs: python3 cc
# requires: kova-threads
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/compiler-crash.py" "$1" "$3"

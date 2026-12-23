#!/usr/bin/env bash
# What a later build compares a row by says all of the row: each field goes through the digest, or is
# listed in the probe with the reason it doesn't.
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/whole-answers.py"

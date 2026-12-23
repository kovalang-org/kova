#!/usr/bin/env bash
# needs: git python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
for script in cli-add upgrade prerelease moves; do
    mkdir "$3/$script"
    python3 -EB "$here/$script.py" "$1" "$3/$script"
done

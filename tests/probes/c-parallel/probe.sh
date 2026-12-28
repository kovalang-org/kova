#!/usr/bin/env bash
# needs: python3 cc
# linux-only: CPU affinity and the Linux object cache
set -eu
here=$(dirname -- "$(realpath -- "$0")")
python3 -B "$here/parallel.py" "$1" "$3"
exec python3 -B "$here/headers.py" "$1" "$3"

#!/usr/bin/env bash
# requires: kova-threads
# needs: python3 cc:cc
set -eu
here=$(dirname -- "$(realpath -- "$0")")
# This probe deliberately stages a different sibling runtime.
if [[ -n ${KOVA_SELFHOST_STD_SNAPSHOT:-} ]]; then
    export KOVA_SELFHOST_STD_SOURCE=${KOVA_SELFHOST_STD_SOURCE:-$(dirname "$1")/kova-runtime/snapshot/lib/std}
fi
exec python3 -EB "$here/main-parameters.py" "$1"

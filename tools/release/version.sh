#!/bin/sh
# Whether to release the checked-out commit, as the release workflow's outputs: `version=` (the
# `version` of kova.toml) and `release=true` or `false`.
#
#   sh tools/release/version.sh
#
# A release is cut when tag v<version> doesn't exist yet. Any error (the remote unreadable) exits non-zero:
# it never reads as a release.
set -eu
version=$(python3 tools/release/version.py)
echo "version=$version"

status=0
git ls-remote --exit-code --tags origin "refs/tags/v$version" >/dev/null || status=$?
if [ "$status" = 0 ]; then
    echo "version: tag v$version exists" >&2
    echo release=false
    exit 0
fi
# 2: no such tag; anything else, the remote wasn't read.
[ "$status" = 2 ] || exit "$status"
echo release=true

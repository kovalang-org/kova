#!/bin/sh
# Whether to release the checked-out commit, as the release workflow's outputs: `version=` (the
# `version` of compiler/kova.toml) and `release=true` or `false`.
#
#   sh tools/release/version.sh [BEFORE]
#
# A release is cut when tag v<version> doesn't exist yet and, given BEFORE (the commit a push to main
# moved it from), the version differs from BEFORE's: a push that changes only the rest of compiler/kova.toml
# releases nothing, nor does a push that made the branch (BEFORE all zeros), which has nothing to
# compare with. Without BEFORE (a run by hand), the missing tag alone decides. Any error (the remote
# or BEFORE unreadable) exits non-zero: it never reads as a release.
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
before=${1-}
if [ "$before" = 0000000000000000000000000000000000000000 ]; then
    echo "version: the push made the branch, so no earlier version to compare with; release by hand" >&2
    echo release=false
    exit 0
fi
if [ -n "$before" ]; then
    case "$before" in
        *[!0-9a-f]*) echo 'version: expected a commit ID' >&2; exit 1 ;;
    esac
    [ "${#before}" -eq 40 ] || { echo 'version: expected a full commit ID' >&2; exit 1; }
    # Fetch BEFORE only if it is missing, as from the release workflow's shallow checkout, and only there
    # with --depth: a --depth fetch in a full clone makes the whole clone shallow.
    if ! git cat-file -e "$before^{commit}" 2>/dev/null; then
        if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
            git fetch --quiet --depth=1 origin "$before"
        else
            git fetch --quiet origin "$before"
        fi
    fi
    previous=$(python3 tools/release/version.py "$before")
    if [ "$previous" = "$version" ]; then
        echo "version: $version unchanged since $before" >&2
        echo release=false
        exit 0
    fi
fi
echo release=true

#!/usr/bin/env bash
# From the repository root with the development install's env.sh loaded.
# Keep the file names, file count and source length unchanged.
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
test -s "$KOVA_SELFHOST_STD_PREFIX"
cp -R "${KOVA_SELFHOST_STD_SOURCE:-${KOVA_SELFHOST_STD_PREFIX%/*}/snapshot/lib/std}" "$work/std"
chmod -R u+w "$work/std"
export KOVA_SELFHOST_STD_SOURCE="$work/std"
cp tests/cases/tooling/dev_std_panic_lines/main.kova "$work/main.kova"
if ! "$KOVA" check "$work/main.kova" 2>"$work/clean" || test -s "$work/clean"; then
    cat "$work/clean" >&2
    exit 1
fi
sed -i.bak 's/pub fn Response.text(/pub fn Response.gone(/' "$work/std/http/http.kova"
rm "$work/std/http/http.kova.bak"
status=0
"$KOVA" check "$work/main.kova" >"$work/log" 2>&1 || status=$?
cat "$work/log"
test "$status" = 1
# A missing binding would also catch the bad call, but skip validation entirely.
grep -q 'installed std does not match .*rebuild the install' "$work/log"
grep -q 'error\[unknown-function\].*Response.*text' "$work/log"

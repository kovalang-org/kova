#!/usr/bin/env bash
# needs: sed
# variants: posix windows
# `std::path` and `fs::remove_tree` by each set of path rules, on any host: a copy of `std` answers for the system
# itself. Random paths go against a second reading of the rules, and Windows' rules against a table too.
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
kova=$1 rules=$4
cd "$3"
cp -R "$here/../../../lib/std" std
asked='if os::windows_paths() {'
[ "$(grep -cF "$asked" std/path/rules.kova)" = 1 ]
[ "$rules" = windows ] && answer='true || ' || answer='false \&\& '
sed "s/if os::windows_paths() {/if ${answer}os::windows_paths() {/" std/path/rules.kova > rules.kova
mv rules.kova std/path/rules.kova
cp "$here"/*.kova .
# In place of the installed one.
unset KOVA_SELFHOST_STD_SNAPSHOT KOVA_SELFHOST_STD_PREFIX KOVA_SELFHOST_RUNTIME_ID
export KOVA_SELFHOST_STD_SOURCE=$PWD/std
"$kova" test corpus.test.kova
[ "$rules" = posix ] || "$kova" test windows.test.kova

# What Windows itself made of some paths, written down once.
if [ "$rules" = windows ]; then
    cp "$here/../../../tools/windows_paths/paths.kova" .
    "$kova" run paths.kova | tee said
    grep -q ', unlike 0$' said
fi

# What `fs::remove_tree` won't remove: a root, by its panic, and what ends in `..`, by an error.
if [ "$rules" = windows ]; then
    roots=('C:\' 'c:/a\..' 'C:' '\' '//server/share' '\\server\share\a\..\..' '//?/C:/' '\\?\C:\' '\\?\C:\a\..\..' '//./C:' '//?/UNC/server/share' 'a\..' '.\' '..\' 'a\..\..')
    dotted=('a\b\..' '..\..' 'C:\a\.')
else
    roots=(/ /a/.. // a/.. ./ .. a/../..)
    dotted=(a/b/.. ../.. /a/.)
fi
"$kova" build --out-dir=. remove.kova
for p in "${roots[@]}"; do
    if ./remove "$p" > said 2>&1 || ! grep -q 'names the root' said; then
        echo "remove_tree $p:"
        cat said
        exit 1
    fi
done
for p in "${dotted[@]}"; do
    ./remove "$p" > said 2>&1 || true
    grep -q '^refused: ' said || { echo "remove_tree $p:"; cat said; exit 1; }
done
echo "path rules, $rules: passed"

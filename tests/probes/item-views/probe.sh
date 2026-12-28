#!/usr/bin/env bash
# `ptr::item` views an item in place, and only `std` may call it: a copy of `std` with functions that
# hand such a view to a call that also writes the item. The call must have been given a copy.
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
kova=$1
cd "$3"
cp -R "$here/../../../lib/std" std
mkdir std/item_views
cp "$here/items.kova" std/item_views/item_views.kova
cp "$here/items.test.kova" .
# In place of the installed one.
unset KOVA_SELFHOST_STD_SNAPSHOT KOVA_SELFHOST_STD_PREFIX KOVA_SELFHOST_RUNTIME_ID
export KOVA_SELFHOST_STD_SOURCE=$PWD/std
"$kova" test items.test.kova
"$kova" test --release items.test.kova

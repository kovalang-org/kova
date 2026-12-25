#!/usr/bin/env bash
# needs: nm python3 loopback
# linux-only: reads the function symbols that `--internal-symbols` keeps, which only the built-in ELF linker writes
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
mkdir packed plain
cp -R "$here/kova.toml" "$here/src" packed
cp -R "$here/kova.toml" "$here/src" plain
sed -i 's/)\.compressed(req)$/)/; s/Stream\.open_compressed(/Stream.open(/' plain/src/main.kova

encoders='std::(codec|gzip|zstd|raw_deflate)::'
for program in packed plain; do
    "$kova" build --release --internal-symbols --out-dir="$program-out" "$program"
    nm "$program-out/answers" > "$program.symbols"
done
# The names are those the compiler gives an encoder's functions: the program that has one shows it.
grep -Eq "$encoders" packed.symbols
if grep -E "$encoders" plain.symbols; then
    echo 'a server that compresses nothing links an encoder' >&2
    exit 1
fi
echo 'only the server that compresses links an encoder'

python3 "$here/read.py" packed-out/answers

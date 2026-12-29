#!/usr/bin/env bash
# needs: git node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: std dev release
# `std` and the tracked packages in `bench/` for a page in the browser: every graph, whose words have 32 bits, is verified
# after every pass, and node takes every module. A program without tasks has nothing of theirs. Nothing runs.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
export KOVA_INTERNAL_VERIFY_LOWERED=1
if [ "$4" = std ]; then
    # From the checkout's sources, not the snapshot the gate pins beside the compiler. A pack is
    # written from the checkout's root: what it holds is listed in a file named from there.
    unset KOVA_SELFHOST_STD_SNAPSHOT KOVA_SELFHOST_STD_PREFIX KOVA_SELFHOST_RUNTIME_ID
    cd "$here/../../.."
    export KOVA_SELFHOST_STD_SOURCE="$PWD/lib/std"
    for form in hosted written release; do
        "$1" --internal-std-pack "$form" "$3/$form" browser-wasm
    done
    modules=("$3/hosted" "$3/written" "$3/release")
else
    mode=()
    [ "$4" = dev ] || mode=(--release)
    bench="$here/../../../bench"
    git -C "$bench" ls-files -z -- '*/kova.toml' > "$3/packages"
    [ -s "$3/packages" ]
    while IFS= read -r -d '' manifest; do
        package="$bench/${manifest%/*}"
        # A page lacks what some of them use, as arguments.
        "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/out/$(basename -- "$(dirname -- "$package")")" "$package" 2> "$3/said" ||
            grep -qE "error\[target-lacks\]|isn't built for .browser-wasm" "$3/said" ||
            { cat "$3/said"; exit 1; }
    done < "$3/packages"
    modules=("$3"/out/*/app.wasm)
    [ ${#modules[@]} -gt 5 ]
fi
node -e 'const { readFileSync } = require("node:fs")
for (const path of process.argv.slice(1)) {
    try {
        const asks = WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(path))).map((asked) => asked.name);
        if (/\/json\/app\.wasm$/.test(path) && asks.includes("suspend")) throw new Error("has the code of tasks, and none itself");
    } catch (error) { console.log(path, error.message); process.exitCode = 1 }
}' "${modules[@]}"

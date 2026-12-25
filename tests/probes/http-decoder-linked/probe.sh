#!/usr/bin/env bash
# A program that uses std::http and neither `decompress_body` nor `accept_compressed` has no code of
# a compressed format's in it; one that calls either has both formats' decoders.
# needs: nm
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"

# Builds app.kova, runs it, and leaves the functions of a compressed format's in `found`.
build() {
    "$kova" build --out-dir=. --release --internal-symbols app.kova
    [[ $(./app) == $'200 ann\n200 {"name": "ann"}' ]]
    nm app > app.symbols
    found=$(grep -E '(gzip|zstd|codec)::|http::decoder_' app.symbols || true)
}

cp "$here/main.kova" app.kova
build
if [[ -n $found ]]; then
    echo "linked into a program that decodes nothing: $found" >&2
    exit 1
fi
for call in 'try req->decompress_body(1024)' 'request->accept_compressed(1024)'; do
    name=${call#*->}
    sed "s/\/\/ ${name%%(*}/$call/" "$here/main.kova" > app.kova
    build
    for format in gzip zstd; do
        if [[ $found != *"$format::"* ]]; then
            echo "$call: no function of $format's, so the names looked for are wrong" >&2
            exit 1
        fi
    done
done

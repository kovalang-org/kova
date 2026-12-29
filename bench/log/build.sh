#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
out="$PWD/../out/log"
mkdir -p "$out"
fetch() {
    local name=${1#*/} archive="$out/${1#*/}-$2.tgz"
    if [[ ! -f $archive ]]; then
        curl -fLsS "https://codeload.github.com/$1/tar.gz/refs/tags/v$2" -o "$archive.tmp"
        mv "$archive.tmp" "$archive"
    fi
    echo "$3  $archive" | sha256sum -c -
    tar -xf "$archive" -C "$out" "$name-$2/include"
}
fetch gabime/spdlog 1.17.0 d8862955c6d74e5846b3f580b1605d2428b11d97a410d86e2fb13e857cd3a744
fetch odygrd/quill 14.1.0 a3a429515db4735aa1b01e61ca7be8c22050e79e338f7470522c1806ef62eff6
clang++ --no-default-config -march=x86-64 -std=c++20 -O2 -ffp-contract=off -pthread \
    -I"$out/spdlog-1.17.0/include" -I"$out/quill-14.1.0/include" cpp/main.cpp -o "$out/cpp"
clang --no-default-config -march=x86-64 -std=gnu11 -O2 measure.c -o "$out/measure"
(cd go && GOTOOLCHAIN=go1.27.5 GOEXPERIMENT= GOAMD64=v1 go build -mod=readonly -o "$out/go" .)
cargo build --locked --release --manifest-path rust/Cargo.toml --target-dir "$out/rust"
"${KOVA:-kova}" build --release --out-dir="$out" kova

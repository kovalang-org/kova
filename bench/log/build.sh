#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")"
out="$PWD/../out/log"
require() { echo "bench/log needs $1" >&2; exit 1; }
java --list-modules 2>/dev/null | grep -q '^jdk.compiler@' || require 'a JDK on PATH (tested with OpenJDK 25)'
node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 20 ? 1 : 0)' 2>/dev/null &&
    command -v npm >/dev/null || require 'Node 20+ with npm on PATH (tested with Node 24.14.0)'
command -v podman >/dev/null || require 'rootless Podman for the pinned .NET SDK'

mkdir -p "$out"
download() {
    if [[ ! -f $1 ]]; then
        curl -fLsS --retry 3 "$2" -o "$1.tmp"
        mv "$1.tmp" "$1"
    fi
    echo "$3  $1" | sha256sum -c -
}
fetch() {
    local name=${1#*/} archive="$out/${1#*/}-$2.tgz"
    download "$archive" "https://codeload.github.com/$1/tar.gz/refs/tags/v$2" "$3"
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
cp node/{package*.json,bench.js} "$out"
npm ci --prefix "$out" --ignore-scripts --no-audit --no-fund
jar() {
    local name=log4j-$1 version=2.26.1
    download "$out/$1.jar" "https://repo.maven.apache.org/maven2/org/apache/logging/log4j/$name/$version/$name-$version.jar" "$2"
}
jar api f1810a4704ccce019d02bba029dc02a4f2ac0c997f647b465e7d409c1927f822
jar core 2ec8c3bf5a6d7c89be8620116a2fc973f7dda1ad0261ad393c4d4726edfd3dcb
jar layout-template-json 91783f86db7f17700e4c4b4c2a1ea14132485d4faee91a11ff62fb6320eb26f7
java -m jdk.compiler/com.sun.tools.javac.Main -cp "$out/api.jar" -d "$out" Bench.java
cp log4j2.xml "$out"
# Use the same SDK as Sep. Copy the runtime out for direct tracing and timing.
podman run --rm --security-opt label=disable -v "$PWD/nlog:/src:ro" -v "$out:/out" \
    mcr.microsoft.com/dotnet/sdk@sha256:18f02aea0d72255a99c7477c33cd4455edc1aa2bc610ac60278fe56d0880d9ca \
    sh -ec 'dotnet build /src -c Release -p:RestoreLockedMode=true --artifacts-path /out/nlog
            cd /usr/share/dotnet; cp -r dotnet host shared /out/'

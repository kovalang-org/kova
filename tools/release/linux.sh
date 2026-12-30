#!/bin/bash
# Build and check this machine's Linux release archive with the pinned Kova seed.
#
#   bash tools/release/linux.sh OUT DARWIN DARWIN_SHA256 KITS KITS_SHA256
#
# From the repository root of a clean checkout, with rootless Podman and the public seed
# already provisioned (`python3 tools/gate/workflow.py seed`). OUT is an empty directory outside the checkout, DARWIN
# build_darwin.py's macOS archives and DARWIN_SHA256 the digest of their manifest from the machine that made them.
# KITS is linux_kits.py --release's tarball, KITS_SHA256 the digest from its builder.
# OUT/kova-<platform>.tar.gz and OUT/SHA256SUMS are written only once every check here has passed.
#
# Only the build container sees the checkout, seed, C tools and SDK inputs.
set -euo pipefail
case $(uname -m) in
    aarch64)
        target=linux-arm64
        alma=bdf7eb2a14ecc124e9266dce40c2dcbb6aab8da0e4ef5eaa0f99b580d63b2f38
        ubuntu=477286735e8d748f06cd3ed2891148bf5cdd1cd1651f1ec6931b79b5d308c056 ;;
    x86_64)
        target=linux-x86_64
        alma=1a53e1f464e0c45e33fa151792506425d07daed052ede38b106a3926f1a73019
        ubuntu=98510ac07bb4545e389be502a8918b385c018bfe4ceeb5ac7e0375c782268b04 ;;
    *) exit 1 ;;
esac
out=$(realpath "$1")
darwin=$(realpath "$2") darwin_sha256=$3
kits=$(realpath "$4") kits_sha256=${5:?missing Linux kits digest}
source=$(git rev-parse HEAD)
pin=$(python3 -B -c '
import sys
sys.path[:0] = ["tools", "tools/gate"]
import seed_build
print(seed_build.PUBLIC[sys.argv[1]].manifest)' "$target")
podman build -t "localhost/kova-$target" -f "tools/release/Containerfile.$target" tools/release
run=(podman run --rm --network none --security-opt label=disable --cap-drop all)
"${run[@]}" -v "$PWD:/src:ro" -w /src -v "$out:/work" -v "$darwin:/darwin:ro" -v "$kits:/kits.tar.gz:ro" \
    -v "$(git rev-parse --path-format=absolute --git-common-dir):/git:ro" -e GIT_DIR=/git \
    -v "$(realpath "$HOME/.local/share/kova/seeds/$pin"):/root/.local/share/kova/seeds/$pin:ro" \
    "localhost/kova-$target" bash -euc '
    set -o pipefail
    seed=(/usr/bin/python3.12 -BI -S tools/bootstrap/seed.py)
    bootstrap=()
    if [[ $3 == linux-arm64 ]]; then
        bootstrap=(/opt/seed/ld-linux-aarch64.so.1 --library-path /opt/seed)
    fi
    "${bootstrap[@]}" "${seed[@]}" shadow-release "$1" /work/proof | tee /work/build.log
    "${seed[@]}" install-release /work/proof "$(tail -1 /work/build.log)" /darwin "$2" /kits.tar.gz "$4" /work/install
    python3.12 -BI -S tools/release/linux_floor.py /work/install \
        /work/proof/source/vendor/cread/$3/libkova_cread.a | tee /work/elf.log
' bash "$source" "$darwin_sha256" "$target" "$kits_sha256"

smoke() {
    "${run[@]}" -v "$out/install:/opt/kova:ro" -w /tmp -v "$out/proof/source/tests/cases/programs/hello:/hello:ro" \
        -v "$out/proof/source/tests/cases/security/crypto_no_cache:/crypto:ro" "$1" bash -euc '
        expect() {
            expected=$1
            shift
            actual=$("$@")
            echo "$actual"
            test "$actual" = "$expected"
        }
        expect "glibc $1" getconf GNU_LIBC_VERSION
        cp -R /hello /crypto .
        export HOME=/tmp PATH=/opt/kova:/usr/bin
        kova version
        kova --internal-verify-std-packs /opt/kova/kova-runtime
        expect "hello, world" kova run hello
        kova test hello
        kova build --release hello
        expect "hello, world" hello/kova-out/release/hello
        expect e3 kova run crypto/main.kova
        kova build crypto/main.kova
        expect e3 crypto/kova-out/dev/main
    ' bash "$2"
}
smoke "docker.io/library/almalinux@sha256:$alma" 2.34
smoke "docker.io/library/ubuntu@sha256:$ubuntu" 2.35
python3 -B tools/release/archive.py --out "$out" "$out/install"

#!/bin/bash
# From the repository root, with the public seed and Git dependency already
# provisioned. Only the build sees the checkout, seed, C tools and SDK inputs.
set -euo pipefail
out=$(realpath "$1")
pin=$2 entry=$(realpath "$3") darwin=$(realpath "$4") darwin_sha256=$5
source=$(git rev-parse HEAD)
run=(podman run --rm --network none --security-opt label=disable --cap-drop all)
"${run[@]}" -v "$PWD:/src:ro" -w /src -v "$out:/work" -v "$darwin:/darwin:ro" \
    -v "$(git rev-parse --path-format=absolute --git-common-dir):/git:ro" -e GIT_DIR=/git \
    -v "$(realpath "$HOME/.local/share/kova/seeds/$pin"):/root/.local/share/kova/seeds/$pin:ro" \
    -v "$entry:/root/.cache/kova/deps/${entry##*/}:ro" localhost/kova-linux-x86_64 bash -euc '
    set -o pipefail
    seed=(python3.12 -BI -S tools/bootstrap/seed.py)
    "${seed[@]}" shadow-release "$1" /work/proof | tee /work/build.log
    "${seed[@]}" install-release /work/proof "$(tail -1 /work/build.log)" /darwin "$2" /work/install
    python3.12 -BI -S tools/release/linux_x86.py /work/install \
        /work/proof/source/vendor/cread/linux-x86_64/libkova_cread.a | tee /work/elf.log
' bash "$source" "$darwin_sha256"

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
smoke docker.io/library/almalinux@sha256:1a53e1f464e0c45e33fa151792506425d07daed052ede38b106a3926f1a73019 2.34
smoke docker.io/library/ubuntu@sha256:98510ac07bb4545e389be502a8918b385c018bfe4ceeb5ac7e0375c782268b04 2.35

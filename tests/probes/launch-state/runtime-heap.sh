set -euo pipefail
kova=$1
cd "$2"
for tier in dev release; do
    for backend in '' -threads; do
        so=$(dirname "$kova")/kova-runtime/libkova-runtime-$tier$backend.so
        nm -D -j "$so" > symbols
        if grep -Eq '^(kova__|_?mi_|(malloc|calloc|realloc|free|posix_memalign|aligned_alloc|malloc_usable_size)(@|$))' symbols; then
            echo "unexpected allocator import or export in $so" >&2
            exit 1
        fi
        readelf -Wr "$so" > relocations
        grep -Eq 'R_(X86_64_DTPMOD64|AARCH64_TLSDESC)\b' relocations
        # Its thread-locals, the heap's among them, need no static TLS space at load.
        readelf -Wd "$so" > dynamic
        if grep -Eq 'R_(X86_64_TPOFF|AARCH64_TLS_TPREL)' relocations || grep -q '\bSTATIC_TLS\b' dynamic; then
            echo "$so requires static TLS" >&2
            exit 1
        fi
    done
done

cat > heap.kova <<'EOF'
import std
import std::stdout

fn main(io: std::Io) !std::IoError {
    let text = "hello".clone()
    try stdout::print(text, io)
}
EOF
for release in '' --release; do
    MIMALLOC_VERBOSE=1 "$kova" run ${release:+"$release"} heap.kova > out 2> err
    [[ $(cat out) == hello ]]
    [[ $(grep -c 'mimalloc: process init:' err) == 1 ]]
    MIMALLOC_VERBOSE=1 "$kova" run ${release:+"$release"} --internal-checked-heap heap.kova > out 2> err
    [[ $(cat out) == hello ]]
    if grep -q 'mimalloc: process init:' err; then
        echo 'the Linux checking heap should use libc' >&2
        exit 1
    fi
done

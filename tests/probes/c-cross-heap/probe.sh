#!/usr/bin/env bash
# needs: clang ld.lld readelf
# linux-only: checks the static musl system link's ELF allocator symbols
set -euo pipefail
kova=$1
case $(uname -m) in
    x86_64) target=linux-arm64 ;;
    aarch64) target=linux-x86_64 ;;
esac
cp -R "$(dirname "$(realpath "$0")")/../../cases/c-abi/c_heap_buffers" "$3/program"
cd "$3"

# Keep every C entry point live through --gc-sections, even if the program only calls malloc.
family='malloc calloc realloc reallocarray free aligned_alloc posix_memalign memalign valloc pvalloc
cfree malloc_usable_size strdup strndup reallocf reallocarr malloc_size vfree malloc_good_size _aligned_malloc
__libc_malloc __libc_calloc __libc_realloc __libc_free __libc_cfree
__libc_valloc __libc_pvalloc __libc_memalign __posix_memalign'
link=-Wl,-Map=plain.map
for symbol in $family; do link+=",-u,$symbol"; done
CC="clang $link" "$kova" build --release --target="$target" --out-dir=. program
readelf -Wh heap_buffers > header
# The shipped archive has non-PIC code and local-exec TLS. This is not a PIE link.
grep -Eq 'Type:[[:space:]]+EXEC\b' header

# LLD lists each retained symbol under its input section. This checks both aliases and
# forwarding functions, and rejects a family only partly supplied by mimalloc.
awk -v family="$family" '
    BEGIN { n = split(family, names, /[[:space:]]+/); for (i = 1; i <= n; i++) want[names[i]] = 1 }
    /:\(\.[^)]*\)$/ { bundled = /\/libkova-heap[.]a\(/; next }
    $NF in want { if (bundled) delete want[$NF] }
    END {
        for (name in want) { print name " did not resolve to the bundled heap" > "/dev/stderr"; bad = 1 }
        exit bad
    }
' plain.map

CC='clang -Wl,-Map=checked.map' "$kova" build --release --internal-checked-heap --target="$target" --out-dir=. program
if grep -Fq 'libkova-heap.a(' checked.map; then
    echo 'the checking heap linked the bundled heap' >&2
    exit 1
fi

# The runtime's own `memset` and its like come before the bundle's, and give way to the program's C.
functions='memcmp bcmp memmove memcpy memset'
awk -v names="$functions" '
    BEGIN { n = split(names, list, " "); for (i = 1; i <= n; i++) want[list[i]] = 1 }
    /:\([^)]*\)$/ { bundled = /libcompiler_rt[.]a\(/; next }
    $NF in want && bundled { print $NF " is the bundle'"'"'s" > "/dev/stderr"; bad = 1 }
    END { exit bad }
' plain.map
mkdir -p own_memory/src
cat > own_memory/kova.toml <<'TOML'
name = "own_memory"
version = "0.1.0"

[c]
sources = ["own.c"]
TOML
echo 'int filled(void);' > own_memory/c.h
{
    echo '#include <stddef.h>'
    echo 'int filled(void) { return 0; }'
    for name in $functions; do
        case $name in
            memcmp | bcmp) echo "int $name(const void *a, const void *b, size_t n) { return a == b || n == 0 ? 0 : 1; }" ;;
            memset) echo 'void *memset(void *to, int byte, size_t n) { volatile char *d = to; while (n--) *d++ = (char)byte; return to; }' ;;
            *) echo "void *$name(void *to, const void *from, size_t n) { volatile char *d = to; const char *s = from; while (n--) *d++ = *s++; return to; }" ;;
        esac
    done
} > own_memory/own.c
cat > own_memory/src/main.kova <<'KOVA'
import c

#c(never_blocks)
fn main() u8 {
    return u8(c::filled())
}
KOVA
for mode in '' --release; do
    "$kova" build ${mode:+"$mode"} --target="$target" --out-dir=built own_memory
done

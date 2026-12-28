#!/usr/bin/env bash
# needs: node python3
# emscripten: the program's C is compiled and linked by it
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# A page's program with C: random structs and variable arguments both ways, against what Emscripten compiles; C that
# waits, with the page calling into it meanwhile, which may end the program; and what the build says of C that a page's program can't have.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
kova=$1 scratch=$3
mode=()
[ "$4" = dev ] || mode=(--release)
tools=$here/../../../tools
# Itself: a version manager's stand-in for it would end otherwise than by the program's signal.
node=$(node -p process.execPath)
KOVA_INTERNAL_RUNNER="$node $(realpath "$tools/wasm_run.mjs")" \
    python3 -B "$tools/c_record_fuzz.py" "$kova" --target=browser-wasm --keep="$scratch/records" --seeds=1..3 "${mode[@]}"

# A wakeup import alone must not bring in the scheduler. Check the script as well as running it:
# even a linked scheduler needs JSPI only at the first wait.
without_jspi() {
    "$node" -e 'delete WebAssembly.Suspending; delete WebAssembly.promising; require(process.argv[1])' "$1"
}
mkdir -p "$scratch/plain/src"
printf 'name = "plain"\nversion = "0.1.0"\n' > "$scratch/plain/kova.toml"
echo '#include <stdio.h>' > "$scratch/plain/c.h"
cat > "$scratch/plain/src/main.kova" <<'KOVA'
import c

#c(thread_bound)
fn main() {
    c::puts("ran")
}
KOVA
"$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/plain-out" "$scratch/plain"
if grep -aqE 'Suspending|promising' "$scratch/plain-out/app.c.js"; then exit 1; fi
[ "$(without_jspi "$scratch/plain-out/app.c.js")" = ran ]

# A wasm-opt without the single-caller limit must still build a working page.
mkdir "$scratch/bin"
cat > "$scratch/bin/emcc" <<'SH'
#!/bin/sh
case " $* " in
    *' -lnowhere '*)
        echo "$*" >&2
        echo link >> "${0%/*}/attempts"
        exec "$REAL_EMCC" "$@" ;;
esac
for arg do
    case $arg in
        -sBINARYEN_EXTRA_PASSES=--one-caller-inline-max-function-size=*)
            echo "Unknown option '--one-caller-inline-max-function-size'" >&2
            touch "${0%/*}/rejected"
            exit 1 ;;
    esac
done
exec "$REAL_EMCC" "$@"
SH
chmod +x "$scratch/bin/emcc"
wrapped_build() {
    REAL_EMCC=$(command -v emcc) PATH="$scratch/bin:$PATH" \
        "$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$1"
}
wrapped_build "$here"
if without_jspi "$scratch/out/app.c.js" > "$scratch/printed" 2> "$scratch/said"; then exit 1; fi
grep -q '^Error: this program waits, which needs WebAssembly' "$scratch/said"
if [ "$4" = dev ]; then [ ! -e "$scratch/bin/rejected" ]; else [ -e "$scratch/bin/rejected" ]; fi
status=0
# Newer versions of node suspend WebAssembly without the option.
"$node" --experimental-wasm-jspi "$tools/wasm_run.mjs" "$scratch/out/app.c.js" > "$scratch/printed" 2> "$scratch/said" || status=$?
[ "$status" = 134 ]
[ "$(cat "$scratch/printed")" = "[2, 4, 6]" ]
grep -q "^panic: a C callback from the page can't wait" "$scratch/said"
# A page goes on after an error that nothing catches: the program mustn't, though its wait ends.
status=0
"$node" --experimental-wasm-jspi -e 'process.on("uncaughtException", () => {}); require(process.argv[1])' \
    "$scratch/out/app.c.js" > "$scratch/printed" 2> "$scratch/said" || status=$?
[ "$status" = 1 ]
[ "$(cat "$scratch/printed")" = "[2, 4, 6]" ]

# Even the first wait, after main has returned, belongs to a callback that can't suspend.
cp "$here/kova.toml" "$scratch/plain/"
echo 'void later(void);' > "$scratch/plain/c.h"
sed -i 's/c::puts("ran")/c::later()/' "$scratch/plain/src/main.kova"
cat > "$scratch/plain/waits.c" <<'C'
#include <emscripten.h>
static void called(void *unused) { emscripten_sleep(1); }
void later(void) { emscripten_async_call(called, 0, 1); }
C
"$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/plain-out" "$scratch/plain"
if without_jspi "$scratch/plain-out/app.c.js" > "$scratch/printed" 2> "$scratch/said"; then exit 1; fi
grep -q "^panic: a C callback from the page can't wait" "$scratch/said"

# `exit` in the page's call ends the whole program, as on a desktop.
mkdir "$scratch/exits"
cp -R "$here/c.h" "$here/kova.toml" "$here/src" "$scratch/exits"
cat > "$scratch/exits/waits.c" <<'C'
#include "c.h"
#include <emscripten.h>
#include <stdlib.h>
static void called(void *unused) { exit(5); }
int32_t across_wait(int32_t x, bool nested) {
    emscripten_async_call(called, 0, 10);
    emscripten_sleep(30);
    return x;
}
C
"$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$scratch/exits"
status=0
"$node" --experimental-wasm-jspi "$tools/wasm_run.mjs" "$scratch/out/app.c.js" > "$scratch/printed" || status=$?
[ "$status" = 5 ]
[ ! -s "$scratch/printed" ]

# Tasks beside C: two wait in C at once, while a third sleeps; then one that takes more stack than a task has, in C
# and in Kova.
mkdir -p "$scratch/beside/src"
cp "$here/kova.toml" "$scratch/beside"
cat > "$scratch/beside/c.h" <<'C'
#include <stdint.h>
int32_t slow_twice(int32_t x);
int32_t large(int32_t kib);
C
cat > "$scratch/beside/waits.c" <<'C'
#include "c.h"
#include <emscripten.h>
#include <time.h>
int32_t slow_twice(int32_t x) {
    volatile int32_t kept[100];
    for (int i = 0; i < 100; i++) kept[i] = x;
    emscripten_sleep(10);
    nanosleep(&(struct timespec){.tv_nsec = 20000000}, 0);
    for (int i = 0; i < 100; i++) if (kept[i] != x) return -1;
    return 2 * x;
}
int32_t large(int32_t kib) {
    volatile char all[kib << 10];
    for (int i = 0; i < sizeof all; i++) all[i] = 1;
    return all[0];
}
C
cat > "$scratch/beside/src/main.kova" <<'KOVA'
import c
import std
import std::stdout
import std::time

#c(never_blocks)
fn twice(x: i32) i32 {
    return c::slow_twice(x)
}

#c(never_blocks)
fn large(kib: i32) i32 {
    return c::large(kib)
}

fn naps(io: std::Io) u32!std::IoError {
    var n: u32 = 0
    for _ in 0..<10 {
        try time::sleep(1ms, io)
        n += 1
    }
    return n
}

fn deep(n: u64) u64 {
    var room = [128]u64.filled(n)
    room[usize(n % 128)] = 1
    if n == 0 {
        return room[5]
    }
    return deep(n - 1) + room[usize(n % 7)]
}

fn deeper(n: i32) i32 {
    return i32(deep(u64(n)) % 100)
}

fn main(io: std::Io) !std::IoError {
    var a: i32 = 0
    var b: i32 = 0
    var n: u32 = 0
    taskgroup (io) {
        a = spawn twice(1)
        b = spawn twice(20)
        n = try spawn naps(io)
    }
    try stdout::print("${a + b} ${n}\n", io)
    taskgroup (io) {
        // The first runs on the stack of `main`, which waits for them all, and the others on their
        // own.
        n = try spawn naps(io)
        a = spawn large(5)
        b = spawn deeper(5)
    }
}
KOVA
# overflows TASK N SAYS: the program with N in place of 5 for TASK ends by a panic that says so.
overflows() {
    rm -rf "$scratch/over"
    cp -R "$scratch/beside" "$scratch/over"
    sed -i.bak "s/$1(5)/$1($2)/" "$scratch/over/src/main.kova"
    rm "$scratch/over/src/main.kova.bak"
    "$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$scratch/over"
    status=0
    "$node" --experimental-wasm-jspi "$tools/wasm_run.mjs" "$scratch/out/app.c.js" > "$scratch/printed" 2> "$scratch/said" || status=$?
    [ "$status" = 134 ]
    [ "$(cat "$scratch/printed")" = "42 10" ]
    grep -qF "$3" "$scratch/said" || { cat "$scratch/said"; exit 1; }
}
overflows large 256 'panic: stack overflow: C that a task calls has 256 KiB with it'
overflows deeper 1000 'panic: stack overflow'

if [ "$4" = dev ]; then
    for flag in '-sMODULARIZE' '--closure 1'; do
        if EMCC_CFLAGS="$flag" "$kova" build --target=browser-wasm --out-dir="$scratch/out" "$here" 2> "$scratch/said"; then exit 1; fi
        grep -qF -- "${flag% 1}" "$scratch/said" && grep -qF 'out of EMCC_CFLAGS' "$scratch/said" || { cat "$scratch/said"; exit 1; }
    done
fi

# refused SAYS C: the program with this line in its C isn't built, and the error says why.
refused() {
    mkdir "$scratch/refused"
    cp -R "$here/c.h" "$here/kova.toml" "$here/src" "$scratch/refused"
    printf '#include "c.h"\n#include <emscripten.h>\n%s\n' "$2" > "$scratch/refused/waits.c"
    if "$kova" build "${mode[@]}" --target=browser-wasm "$scratch/refused" 2> "$scratch/said"; then exit 1; fi
    grep -qF "$1" "$scratch/said" || { cat "$scratch/said"; exit 1; }
    rm -r "$scratch/refused"
}
cat >> "$scratch/exits/kova.toml" <<'TOML'
libs = ["nowhere"]
TOML
# Echoing the command on a link error must not cause a second link.
if wrapped_build "$scratch/exits" 2> "$scratch/said"; then exit 1; fi
[ "$(cat "$scratch/bin/attempts")" = link ]
grep -qF 'as in `EMCC_CFLAGS=-L' "$scratch/said"
refused 'the `EM_ASYNC_JS` function `later`' \
    'EM_ASYNC_JS(int, later, (int x), { return x; }); int32_t across_wait(int32_t x, bool n) { return later(x); }'
refused '`emscripten_wget_data` suspends C' \
    'int32_t across_wait(int32_t x, bool n) { return emscripten_wget("a", "b"), 0; }'

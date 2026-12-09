#!/usr/bin/env bash
# Usage: nice -n 10 bash paired-c-abi.sh /path/to/installed/kova
set -Eeuo pipefail
kova=$(realpath "$1")
probe=$(realpath "$(dirname "$0")")
repo=$(realpath "$probe/../../..")
output=$repo/tools/kova_output.py
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/native-c-abi.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
# Keep the command, captured streams and link log visible before scratch is removed.
report_failure() {
    local status=$1 line=$2 cmd=$3 file
    printf 'paired-c-abi: line %s, exit %s: %s\n' "$line" "$status" "$cmd" >&2
    for file in "$scratch"/*.out "$scratch"/*.err "$scratch/cc.log"; do
        if [[ -f $file ]]; then
            printf '\n--- %s ---\n' "$file" >&2
            cat "$file" >&2
        fi
    done
}
trap 'report_failure "$?" "$LINENO" "$BASH_COMMAND"' ERR
export TMPDIR="$scratch" XDG_CACHE_HOME="$scratch/cache"
export PROBE_CC=${CC:-clang} PROBE_CC_LOG="$scratch/cc.log"
cat > "$scratch/cc" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
compile=false
native_object=false
for arg; do
    case $arg in
        -E|-c|-S|-M|-MM|--version|-dumpmachine|-dumpversion|-print-*) compile=true ;;
        */kova-code.o) native_object=true ;;
    esac
done
if ! $compile; then
    if ! $native_object; then
        printf 'unexpected link without native Kova code: %s\n' "$*" >&2
        exit 1
    fi
    printf '%s\n' "$*" >> "$PROBE_CC_LOG"
fi
read -r -a driver <<< "$PROBE_CC"
exec "${driver[@]}" "$@"
WRAPPER
chmod +x "$scratch/cc"
export LIBRARY_PATH="$scratch${LIBRARY_PATH:+:$LIBRARY_PATH}" LD_LIBRARY_PATH="$scratch${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cp -r "$probe/c-abi" "$scratch/package"
# x86-64 alone counts a variadic call's vector registers and has legacy callers that leave the
# stack misaligned.
x86=false
if [[ $(uname -m) == x86_64 ]]; then x86=true; fi
tests=23
if ! $x86; then
    rm "$scratch/package/src/sysv.test.kova"
    tests=22
fi
# On macOS kova refuses a program whose C has a name the runtime archive defines (`error[c-name]`):
# that test runs apart, below, and must be refused.
apple=false
if [[ $(uname -s) == Darwin ]]; then
    apple=true
    cp -R "$scratch/package" "$scratch/refused"
    mv "$scratch/package/src/runtime_names.test.kova" "$scratch"
    sed 's/, "runtime_names.c"//' "$probe/c-abi/kova.toml" > "$scratch/package/kova.toml"
    grep -v kova_native_rem_f32 "$probe/c-abi/c.h" > "$scratch/package/c.h"
    tests=$((tests - 1))
fi
# Exercise ordinary executable binding to a PIC archive and a shared library (macOS: a .dylib,
# which LD_PRELOAD doesn't load; a definition there can't collide with the executable's).
so=so
if [[ $(uname -s) == Darwin ]]; then so=dylib; fi
read -r -a driver <<< "$PROBE_CC"
printf 'int archive_symbol(void) { return 19; }\n' | "${driver[@]}" -fPIC -x c -c -o "$scratch/arch.o" -
ar rcs "$scratch/libnative_abi_archive.a" "$scratch/arch.o"
# The executable's archive definition must win over the preloaded definition.
printf 'int archive_symbol(void) { return 99; }\n' | "${driver[@]}" -fPIC -shared -x c -o "$scratch/collision.$so" -
printf 'int shared_symbol(void) { return 23; }\n' | "${driver[@]}" -fPIC -shared -x c -o "$scratch/libnative_abi_shared.$so" -
printf 'libs = ["native_abi_archive", "native_abi_shared"]\n' >> "$scratch/package/kova.toml"
printf '\nint archive_symbol(void);\nint shared_symbol(void);\n' >> "$scratch/package/c.h"
cat >> "$scratch/package/src/crossings.test.kova" <<'KOVA'

#c(never_blocks)
test "manifest libraries provide archive and shared definitions" {
    testing::expect(c::archive_symbol() == 19)
    testing::expect(c::shared_symbol() == 23)
}
KOVA
for mode in dev release; do
    flags=()
    if [[ $mode == release ]]; then flags=(--release); fi
    LD_PRELOAD="$scratch/collision.$so" CC="$scratch/cc" "$kova" test ${flags[@]+"${flags[@]}"} "$scratch/package" 87</dev/null > "$scratch/native.out" 2> "$scratch/native.err"
    python3 -B "$output" "$scratch/native.out" counts "$tests"
done
[[ $(wc -l < "$PROBE_CC_LOG") == 2 ]]
# Exercise the same callbacks without inheriting fd 87.
LD_PRELOAD="$scratch/collision.$so" CC="$scratch/cc" "$kova" test --release "$scratch/package" > "$scratch/native.out" 2> "$scratch/native.err"
[[ $(wc -l < "$PROBE_CC_LOG") == 3 ]]
python3 -B "$output" "$scratch/native.out" counts "$tests"
status=0
CC="$scratch/cc" "$kova" test --release "$repo/tests/cases/c-abi/err_c_link" > "$scratch/missing.out" 2> "$scratch/missing.err" || status=$?
[[ $status == 1 ]]
[[ $(python3 -B "$output" "$scratch/missing.out" errors) == $'c-link\nc-link' ]]
printf 'C ABI: native dev and release; one native executable link per test build; missing symbols keep c-link\n'

# On x86-64, GCC counts the unnamed upper-lane bits as INTEGER; Clang keeps that lane SSE.
# Refuse this case there rather than guessing a carrier. On arm64 GCC and Clang both count the
# bit-field as a member, and the record, no HFA, travels in x0 and x1: it passes.
mkdir -p "$scratch/unnamed/src/internal"
cat > "$scratch/unnamed/kova.toml" <<'TOML'
name = "unnamed_bitfield_abi"
version = "0.1.0"
[c]
sources = ["abi.c"]
TOML
cat > "$scratch/unnamed/c.h" <<'C'
#include <stdbool.h>
#include <stdint.h>
struct abi_unnamed { uint64_t word; unsigned : 5; float value; };
struct abi_unnamed abi_echo_unnamed(struct abi_unnamed);
bool abi_in_unnamed(struct abi_unnamed (*)(struct abi_unnamed));
C
cat > "$scratch/unnamed/abi.c" <<'C'
#include "c.h"
struct abi_unnamed abi_echo_unnamed(struct abi_unnamed v) { v.value += 0.5f; return v; }
bool abi_in_unnamed(struct abi_unnamed (*back)(struct abi_unnamed)) {
    struct abi_unnamed v = back((struct abi_unnamed){17, 1.25f});
    return v.word == 17 && v.value == 2.5f;
}
C
cat > "$scratch/unnamed/src/internal/carrier.test.kova" <<'KOVA'
import c
import std::testing

export fn abi_unnamed_back(input: c::struct_abi_unnamed) c::struct_abi_unnamed {
    var v: c::struct_abi_unnamed = input
    v.value = v.value * 2.0
    return v
}

#c(never_blocks)
test "unnamed bit-field in the upper eightbyte" {
    var v: c::struct_abi_unnamed = c::struct_abi_unnamed.zero()
    v.word = 17
    v.value = 1.25
    let got: c::struct_abi_unnamed = c::abi_echo_unnamed(v)
    testing::expect(got.word == 17 && got.value == 1.75)
    testing::expect(c::abi_in_unnamed(abi_unnamed_back))
}
KOVA
status=0
CC="$scratch/cc" "$kova" test --release "$scratch/unnamed" > "$scratch/unnamed-native.out" 2> "$scratch/unnamed-native.err" || status=$?
if $x86; then
    [[ $status == 1 ]]
    grep -E '^.+:[0-9]+:[0-9]+: error\[c-by-value\]: test "unnamed bit-field in the upper eightbyte" passes `c::struct_abi_unnamed` by value ' "$scratch/unnamed-native.err"
else
    [[ $status == 0 ]]
    python3 -B "$output" "$scratch/unnamed-native.out" counts 1
fi

if $apple; then
    status=0
    CC="$scratch/cc" "$kova" test --release "$scratch/refused" > "$scratch/refused.out" 2> "$scratch/refused.err" || status=$?
    [[ $status == 1 ]]
    grep -E 'error\[(not-supported|c-name)\]: .*kova_native_rem_f32' "$scratch/refused.out" "$scratch/refused.err"
fi

# A variadic declaration with an empty tail still uses the variadic ABI.
mkdir -p "$scratch/varargs/src"
cat > "$scratch/varargs/kova.toml" <<'TOML'
name = "abi_varargs"
version = "0.1.0"
[c]
sources = ["varargs.c"]
TOML
printf 'int takes_varargs(int, ...);\n' > "$scratch/varargs/c.h"
printf 'int takes_varargs(int arg, ...) { return arg; }\n' > "$scratch/varargs/varargs.c"
cat > "$scratch/varargs/src/varargs.test.kova" <<'KOVA'
import c
import std::testing

#c(never_blocks)
test "variadic declaration, empty tail" {
    testing::expect(c::takes_varargs(41) == 41)
}
KOVA
"$kova" test --release "$scratch/varargs" > "$scratch/varargs.out" 2> "$scratch/varargs.err"
python3 -B "$output" "$scratch/varargs.out" counts 1

# A reached call into shipped std C may load its precompiled module, but may
# not ask the system compiler for a link.
mkdir "$scratch/std-only"
cat > "$scratch/std-only/shipped.test.kova" <<'KOVA'
import std::crypto
import std::testing

#c(never_blocks)
test "shipped std C" {
    let first: bool = crypto::aes_gcm_available()
    testing::expect(first == crypto::aes_gcm_available())
}
KOVA
CC=/dev/null "$kova" test --release "$scratch/std-only/shipped.test.kova" > "$scratch/std.out" 2> "$scratch/std.err"
python3 -B "$output" "$scratch/std.out" counts 1

# A program can use its own C-ABI types without importing or compiling C.
mkdir "$scratch/pure"
cat > "$scratch/pure/entry.test.kova" <<'KOVA'
import std::ptr
import std::testing

export fn echo_number(n: i32) i32 {
    return n
}

#c(never_blocks)
test "a written export type takes no C toolchain" {
    let f: export fn(i32) i32 = echo_number
    testing::expect(ptr::call(f, i32(-19)) == -19)
}
KOVA
for mode in dev release; do
    flags=()
    if [[ $mode == release ]]; then flags=(--release); fi
    CC=/dev/null "$kova" test ${flags[@]+"${flags[@]}"} "$scratch/pure/entry.test.kova" > "$scratch/pure.out" 2> "$scratch/pure.err"
    python3 -B "$output" "$scratch/pure.out" counts 1
done

# Observe the actual diagnostic as well as the expected-panic result.
sed 's/ panics "callback panics without unwinding"//' "$scratch/package/src/entries.test.kova" > "$scratch/entries.kova"
mv "$scratch/entries.kova" "$scratch/package/src/entries.test.kova"
selection='--internal-test=panic in a callback is isolated'
for mode in dev release; do
    flags=()
    if [[ $mode == release ]]; then flags=(--release); fi
    status=0
    CC="$scratch/cc" "$kova" test ${flags[@]+"${flags[@]}"} "$selection" "$scratch/package" > "$scratch/native.out" 2> "$scratch/native.err" || status=$?
    [[ $status == 1 ]]
    grep -F 'panic: callback panics without unwinding at ' "$scratch/native.out"
    if [[ $mode == dev ]]; then grep -F 'in test "panic in a callback is isolated"' "$scratch/native.out"; fi
    python3 -B "$output" "$scratch/native.out" counts 0 1
done

# The native-facing adapter also handles a legacy caller with only eight-byte
# stack alignment.
if $x86; then
cat > "$scratch/package/src/unaligned.test.kova" <<'KOVA'
import c
import std::testing

#c(never_blocks)
test "inbound entry realigns its frame and keeps the stack argument" {
    testing::expect(c::inbound_unaligned() == 1)
}
KOVA
for mode in dev release; do
    flags=()
    if [[ $mode == release ]]; then flags=(--release); fi
    CC="$scratch/cc" "$kova" test ${flags[@]+"${flags[@]}"} '--internal-test=inbound entry realigns its frame and keeps the stack argument' "$scratch/package" > "$scratch/native.out" 2> "$scratch/native.err"
    python3 -B "$output" "$scratch/native.out" counts 1
done
fi

# A named callback from a written C-linked executable has its own native
# entry, including a signed plain-char input in the stack argument bank.
mkdir -p "$scratch/callback-main/src"
cat > "$scratch/callback-main/kova.toml" <<'TOML'
name = "callback_main"
version = "0.1.0"
[c]
sources = ["callback.c"]
TOML
cat > "$scratch/callback-main/c.h" <<'C'
#include <stdint.h>
typedef int32_t (*byte_callback)(int32_t, int32_t, int32_t, int32_t, int32_t, int32_t, char, double);
static inline int32_t invoke_byte(byte_callback f) {
    return f(1, 2, 3, 4, 5, 6, (char)200, 1.5);
}
int32_t invoke_foreign_thread(char (*callback)(char));
C
cat > "$scratch/callback-main/callback.c" <<'C'
#include "c.h"
#include <pthread.h>
#include <limits.h>

extern int32_t call_char(char (*)(char));
#ifdef __x86_64__
// Observe the full EAX carrier; a C compiler may reload just AL and hide a
// missing sign extension. Also check that the entry preserved C's R15.
__asm__(".text\n"
        ".globl call_char\n"
        "call_char:\n"
        "  pushq %r15\n"
        "  movl $12345, %r15d\n"
        "  movq %rdi, %rax\n"
        "  movl $-56, %edi\n"
        "  call *%rax\n"
        "  cmpq $12345, %r15\n"
        "  je 1f\n"
        "  xorl %eax, %eax\n"
        "1: popq %r15\n"
        "  ret\n");
#else
// AAPCS64 leaves the bits above a char unspecified both ways: pass garbage above
// the argument and sign-extend the result's low byte. Apple's caller extends an
// argument to 32 bits, so the garbage starts there. Also check that the entry
// preserved C's X19.
#ifdef __APPLE__
#define CALL_CHAR "_call_char"
#define CHAR_ARG "  movz x0, #0xffc8\n  movk x0, #0xffff, lsl #16\n  movk x0, #0x5678, lsl #32\n"
#else
#define CALL_CHAR "call_char"
#define CHAR_ARG "  movz x0, #0x12c8\n  movk x0, #0x5678, lsl #16\n"
#endif
__asm__(".text\n"
        ".globl " CALL_CHAR "\n"
        CALL_CHAR ":\n"
        "  stp x29, x30, [sp, #-32]!\n"
        "  mov x29, sp\n"
        "  str x19, [sp, #16]\n"
        "  mov x19, #12345\n"
        "  mov x9, x0\n"
        CHAR_ARG
        "  blr x9\n"
        "  mov x10, #12345\n"
        "  cmp x19, x10\n"
        "  sxtb w0, w0\n"
        "  b.eq 1f\n"
        "  mov w0, #0\n"
        "1: ldr x19, [sp, #16]\n"
        "  ldp x29, x30, [sp], #32\n"
        "  ret\n");
#endif

struct invocation { char (*callback)(char); int32_t result; };
static void *run_callback(void *context) {
    struct invocation *job = context;
    job->result = call_char(job->callback);
    return 0;
}
int32_t invoke_foreign_thread(char (*callback)(char)) {
    struct invocation job = { .callback = callback };
    pthread_t thread;
    if (pthread_create(&thread, 0, run_callback, &job)) return INT32_MIN;
    if (pthread_join(thread, 0)) return INT32_MIN;
    return job.result;
}
C
cat > "$scratch/callback-main/src/main.kova" <<'KOVA'
import c

export fn score(a: i32, b: i32, c_value: i32, d: i32, e: i32, f: i32, byte: u8, fraction: f64) i32 {
    return a + b + c_value + d + e + f + i32(byte) + i32(fraction * 2.0)
}

export fn echo_byte(byte: u8) u8 {
    return byte
}

#c(thread_bound)
fn main() {
    if c::invoke_byte(score) != 224 {
        panic("bad callback arguments")
    }
    if c::invoke_foreign_thread(echo_byte) != -56 {
        panic("bad callback entry or result on a foreign thread")
    }
}
KOVA
# With only a private Kova export and no program C, the same inbound ABI
# can be reached in memory and in a static build without a system CC (macOS
# links every build through the system's: only the in-memory run goes without).
static_cc=/dev/null
if $apple; then static_cc=$PROBE_CC; fi
mkdir -p "$scratch/pure-main/src/callback"
printf 'name = "pure_main"\nversion = "0.1.0"\n' > "$scratch/pure-main/kova.toml"
cat > "$scratch/pure-main/src/callback/score.kova" <<'KOVA'
pub export fn score(n: i8) i32 {
    return i32(n) + 42
}
KOVA
cat > "$scratch/pure-main/src/main.kova" <<'KOVA'
import std::ptr
import pure_main::callback

#c(never_blocks)
fn main() {
    let f: export fn(i8) i32 = callback::score
    if ptr::call(f, -19) != 23 {
        panic("bad callback result")
    }
}
KOVA
for mode in dev release; do
    flags=()
    if [[ $mode == release ]]; then flags=(--release); fi
    (
        cd "$scratch"
        CC="$scratch/cc" "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} callback-main
        ./callback_main
        CC=/dev/null "$kova" run ${flags[@]+"${flags[@]}"} pure-main 2> "$scratch/pure-run.err"
        CC="$static_cc" "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} pure-main
        ./pure_main
    )
done
printf 'C callbacks: native C-linked build and compiler-free in-memory/static entries in both tiers\n'

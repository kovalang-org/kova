#!/usr/bin/env bash
# needs: cc:cc readelf nm
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
# A C constructor calls Kova exports before main, by name and via dlsym,
# and an export calls back through an inline C wrapper.
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$(realpath "$1")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-system-cc.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch"
mkdir "$scratch"/{src,vendor,output}
cat >"$scratch/kova.toml" <<'KOVA'
name = "system_cc"
version = "0.1.0"

[c]
libs = ["dl"]
sources = ["vendor/ctor.c"]
KOVA
cat >"$scratch/c.h" <<'C'
#include <stdint.h>
uint8_t answer(void);
uint8_t constructed(void);
static inline uint8_t bump(uint8_t x) { return x + 1; }
C
cat >"$scratch/vendor/ctor.c" <<'C'
#include "../c.h"
#include <dlfcn.h>
static _Thread_local uint8_t n;
__attribute__((constructor)) static void init(void) {
    uint8_t (*extra)(void) = (uint8_t (*)(void))dlsym(RTLD_DEFAULT, "extra");
    if (extra && extra() == 7) n = answer();
}
uint8_t constructed(void) { return n; }
C
cat >"$scratch/src/main.kova" <<'KOVA'
import c
import std
import std::process

#c(never_blocks)
export c fn answer() u8 {
    let values: [_]u8 = [c::bump(19), 22]
    return values.sum()
}

export c fn extra() u8 {
    return 7
}

#c(never_blocks)
fn main(io: std::Io) u8 {
    let own_path: String!std::IoError = process::executable(io)
    if own_path.error != null {
        return 2
    }
    if !own_path.ends_with("/system_cc") {
        return 3
    }
    return c::constructed()
}
KOVA
cat >"$scratch/src/self.test.kova" <<'KOVA'
import c
import std
import std::process
import std::testing

#c(never_blocks)
test "written test" (io: std::Io) {
    let self: String = try process::executable(io)
    testing::expect(self.ends_with("/tests"))
    testing::expect(c::constructed() == 42)
    testing::expect(String.from(List<u8>.filled(3, 97)) == "aaa")
}
KOVA
cd "$scratch/output"
for tier in dev release; do
    mode=(); [[ $tier == release ]] && mode=(--release)
    "$kova" build --out-dir=. ${mode[@]+"${mode[@]}"} "$scratch" 2>stderr
    readelf -l system_cc >phdr
    grep -q INTERP phdr
    readelf -d system_cc >dynamic
    if grep TEXTREL dynamic; then exit 1; fi
    rc=0; ./system_cc || rc=$?
    [[ $rc == 42 ]]
    rc=0; "$kova" run ${mode[@]+"${mode[@]}"} "$scratch" 2>stderr || rc=$?
    [[ $rc == 42 ]]
    "$kova" test ${mode[@]+"${mode[@]}"} "$scratch" >test.out 2>stderr
    python3 -B "$output" test.out counts 1 0
    echo "system cc $tier: written build, self-file run and self-file test passed"
done

# Observe whether the constructor's state is fresh in each test child.
sed -i 's/return n;/return n++;/' "$scratch/vendor/ctor.c"
# Mix a native expected panic, a code address erased to a void pointer and a
# later native pass. Observe the real links, not just the driver's credit counter.
cat >"$scratch/src/mixed.test.kova" <<'KOVA'
import c
import std::testing

#c(never_blocks)
test "a native panic" panics "mixed native panic" {
    testing::expect(c::constructed() == 42)
    panic("mixed native panic")
}

c fn fallback_echo(n: i32) i32 {
    return n
}

fn fallback_erase(f: ?c fn(i32) i32) ?AnyPtr {
    return f
}

#c(never_blocks)
test "b erased code address" {
    if fallback_erase(fallback_echo) == null || c::constructed() != 42 {
        panic("erased code address")
    }
}
KOVA
export PROBE_DIR="$scratch/output" PROBE_CC=${CC:-cc}
cat >"$scratch/capture-cc" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
output=
args=("$@")
for ((i=0; i<$#; i++)); do
    case ${args[i]} in
        -o) output=${args[i+1]} ;;
        native-runtime.c|*/native-runtime.c) touch "$PROBE_DIR/runtime-compiled" ;;
    esac
done
read -r -a driver <<< "$PROBE_CC"
"${driver[@]}" "$@"
case $output in
    */tests) echo native >> "$PROBE_DIR/links"; cp "$output" "$PROBE_DIR/native.elf" ;;
esac
SH
chmod +x "$scratch/capture-cc"
rc=0
mkdir "$scratch/census"
CC="$scratch/capture-cc" KOVA_INTERNAL_BACKEND_REPORT="$scratch/census" \
    "$kova" test --release "$scratch" > strict 2> report || { cat strict report >&2; exit 1; }
python3 -B "$output" report no-diagnostics "$scratch"
printf 'native\n' | diff -u - links
python3 -B "$output" strict rows --names | diff -u <(printf 'a native panic\nb erased code address\nwritten test\n') -
python3 -B "$output" strict counts 3 0
# The route receipt distinguishes an actually observed expected panic from a normal pass.
python3 - "$scratch/census" <<'PYTHON'
import json
from pathlib import Path
import sys

path, = Path(sys.argv[1]).glob('*.jsonl')
row = json.loads(path.read_text())
assert row['link'] == 'system', row
results = dict(zip(row['requested_roots'], row['root_results'], strict=True))
assert results == {'a native panic': 'expected_panic', 'b erased code address': 'pass', 'written test': 'pass'}, row
PYTHON
# Each test root and the runtime's test-status and simulated-world handoffs are present.
nm --defined-only native.elf | sed -n 's/.* \(kova_native_test_.*\)$/\1/p' |
    diff -u <(printf '%s\n' kova_native_test_0 kova_native_test_1 kova_native_test_2 kova_native_test_status kova_native_test_world) -

# Even an empty setting asks for the runtime to be compiled through CC.
[[ ! -e runtime-compiled ]]
CC="$scratch/capture-cc" KOVA_INTERNAL_RUNTIME_SOURCE= "$kova" build --out-dir=. "$scratch"
[[ -e runtime-compiled ]]

# A raw copy in a shared library must keep memmove's overlap semantics
# without absolute text relocations.
mkdir -p "$scratch/raw-copy/src"
cat > "$scratch/raw-copy/kova.toml" <<'TOML'
name = "raw_copy"
version = "0.1.0"
TOML
cat > "$scratch/raw-copy/src/copy.kova" <<'KOVA'
export c fn slide(a: u32, b: u32, c: u32) bool {
    var xs: [4]u32 = [a, b, c, 0]
    xs[1..] = xs[..<3]
    return xs[0] == a && xs[1] == a && xs[2] == b && xs[3] == c
}
KOVA
cat > host.c <<'C'
#include "raw_copy.h"
int main(void) { return slide(1000, 2000, 3000) ? 0 : 1; }
C
read -r -a cc <<< "${CC:-cc}"
for tier in dev release; do
    mode=(); [[ $tier == release ]] && mode=(--release)
    "$kova" build --out-dir=. ${mode[@]+"${mode[@]}"} "$scratch/raw-copy" 2>stderr
    readelf -d libraw_copy.so >dynamic
    if grep TEXTREL dynamic; then exit 1; fi
    # Linking by path must not tie the host to the build directory.
    "${cc[@]}" host.c ./libraw_copy.so -o host
    readelf -d host >dynamic
    grep -F '(NEEDED)' dynamic | grep -Fq '[libraw_copy.so]'
    mkdir "$tier"
    mv host libraw_copy.so "$tier/"
    LD_LIBRARY_PATH="$PWD/$tier" "$tier/host"
    echo "system cc $tier: shared-library raw copy passed"
done

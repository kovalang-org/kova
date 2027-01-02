#!/usr/bin/env bash
# needs: cc:cc
# linux-only: huge pages by request, and the /proc files that show them
# A heap asks for huge pages (`hg` in its smaps) as it grows past its first 2 MiB, only where Linux has free
# 2 MiB blocks then. A C compiler that `kova` runs looks at the compiler's heap, and at what it inherited: the
# process's own policy untouched, and no option of the heap's in its environment. A test and
# written programs with a small and a larger heap are looked at too; the user's own option decides for them.
set -euo pipefail
kova=$(realpath "$1")
cd "$3"
mkdir -p src/src
printf 'name = "huge"\nversion = "0.1.0"\n\n[c]\nsources = ["one.c"]\n' > src/kova.toml
printf 'int one(void) { return 1; }\n' > src/one.c
printf 'fn main() {\n}\n' > src/src/main.kova
cat > look <<'E2'
# Not `[heap]`, glibc's: on arm64 it asks for that where it is big enough by chance.
awk '/^[0-9a-f]+-/ {libc = /\[heap\]/} /^VmFlags:/ && !libc && / hg( |$)/ {asks = 1} END {print asks ? "asks" : "never-asks"}' \
    "${SMAPS:-/proc/$PPID/smaps}" >> "$PROBE_OUT/heap"
if [[ ${CHECK_SPARSE_RSS:-} == 1 ]]; then
    awk '/^Anonymous:/ {kb += $2} END {print kb + 0}' "/proc/$PPID/smaps" > "$PROBE_OUT/anon"
fi
grep '^THP_enabled:' /proc/self/status >> "$PROBE_OUT/policy"
env | grep '^MIMALLOC_' >> "$PROBE_OUT/environment" || :
E2
cat > cc <<'E2'
#!/usr/bin/env bash
. "$PROBE_OUT/look"
exec cc "$@"
E2
chmod +x cc
cat > body <<'E2'
    var bytes = List<u8>.new()
    for i in 0..<SIZE {
        bytes->push(u8(i % 251))
    }
    // Only the process itself may read a test's.
    var own_maps = try fs::FileReader.open("/proc/self/smaps", io)
    let maps: String = try own_maps->read_all(4 * 1024 * 1024, io)
    var copy = try fs::FileWriter.open("smaps", fs::IfExists.Truncate, io)
    try copy->write(maps.bytes(), io)
    let looks = process::Command.new("bash", ["-c", "SMAPS=smaps . ./look"])
    let out: process::Output = try looks.run(process::Stdin.Empty, io)
    if "${out.exit}" != "exit code 0" || bytes.len() != SIZE {
        panic("could not look")
    }
}
E2
imports=$'import std\nimport std::fs\nimport std::process\n\n'
{ printf '%stest "its heap" (io: std::Io) {\n' "$imports"; sed 's/SIZE/12_000_000/' body; } > large.test.kova
{ printf '%sfn main(io: std::Io) !std::IoError {\n' "$imports"; sed 's/SIZE/12_000_000/' body; } > large.kova
# Its child reads its smaps: the text alone would take it past 2 MiB.
cat > small.kova <<'E2'
import std
import std::process

fn main(io: std::Io) !std::IoError {
    let looks = process::Command.new("bash", ["-c", ". ./look"])
    let out: process::Output = try looks.run(process::Stdin.Empty, io)
    if "${out.exit}" != "exit code 0" {
        panic("could not look")
    }
}
E2
# Eight size classes reserve 4 MiB; what is in use stays far under 2.
cat > sparse.kova <<'E2'
import std
import std::process

fn main(io: std::Io) !std::IoError {
    var all = List<List<u8>>.new()
    for size in [_]usize([10_000, 12_000, 14_000, 20_000, 24_000, 28_000, 40_000, 48_000]) {
        all->push(List<u8>.filled(size, 1))
    }
    let looks = process::Command.new("bash", ["-c", ". ./look"])
    let out: process::Output = try looks.run(process::Stdin.Empty, io)
    if "${out.exit}" != "exit code 0" || all.len() != 8 {
        panic("could not look")
    }
}
E2
for size in small sparse large; do
    "$kova" build --release --out-dir=. $size.kova
done
export PROBE_OUT=$PWD
free_blocks() { awk '{for (i = 14; i <= NF; i++) n += $i * 2 ^ (i - 14)} END {print n + 0}' /proc/buddyinfo; }
# The free blocks can cross the line and back between the two counts, so a wrong answer is asked again.
check() { # WHAT ENVIRONMENT COMMAND...
    local what=$1 inherits=$2 limit=64 try before after want heap policy environment
    # The compiler asks from 1 GiB free, once at its start; any other heap leaves 64 blocks free.
    [[ $what != 'the compiler' ]] || limit=512
    shift 2
    for try in 1 2 3; do
        rm -f heap policy environment
        before=$(free_blocks)
        "$@" || { echo "FAIL: $what, exit $?"; exit 1; }
        after=$(free_blocks)
        heap=$(sort -u heap) policy=$(sort -u policy) environment=$(sort -u environment)
        echo "$what, try $try: free 2 MiB blocks: $before before, $after after; the heap: $heap; inherited: $policy, $environment"
        [[ $environment == "$inherits" ]] || { echo 'FAIL: the environment a child sees'; exit 1; }
        # A static program's own refusal is its process's, and so its child's.
        [[ $what == *'never to' || $policy =~ ^THP_enabled:[[:space:]]1$ ]] || { echo "FAIL: a child's huge-page policy"; exit 1; }
        # The user's option is heard only where pages are 4 KiB.
        if [[ $(getconf PAGESIZE) != 4096 || $what == *small* || $what == *'never to' ]] || ((before < limit && after < limit)); then
            want=never-asks
        elif ((before >= 1024 && after >= 1024)); then
            want=asks
        else
            want=$heap # too close to tell which side it was on
        fi
        [[ $(getconf PAGESIZE) != 4096 || $what != *'told to' ]] || want=asks
        [[ $heap != "$want" ]] || return 0
    done
    echo "FAIL: $what: the heap should be: $want"
    exit 1
}
check 'the compiler' MIMALLOC_ALLOW_THP=1 \
    env MIMALLOC_ALLOW_THP=1 CC="$PWD/cc" KOVA_CACHE=0 "$kova" build --out-dir=. src
check "a test's large heap" '' "$kova" test --no-cache large.test.kova
check "a program's small heap" '' ./small
check "a program's small heap of many sizes" '' env CHECK_SPARSE_RSS=1 ./sparse
# With THP always on, even memory that never asked can get a huge page.
if [[ $(getconf PAGESIZE) == 4096 ]] && grep -q '\[madvise\]' /sys/kernel/mm/transparent_hugepage/enabled; then
    (( $(cat anon) < 1024 )) || { echo "FAIL: sparse heap: $(cat anon) KiB anonymous"; exit 1; }
fi
check "a program's large heap" '' ./large
check "a program's large heap, told never to" MIMALLOC_ALLOW_THP=0 env MIMALLOC_ALLOW_THP=0 ./large
check "a program's heap, told to" MIMALLOC_ALLOW_THP=1 env MIMALLOC_ALLOW_THP=1 ./small
check "a test's heap, told to" MIMALLOC_ALLOW_THP=1 env MIMALLOC_ALLOW_THP=1 "$kova" test --no-cache large.test.kova

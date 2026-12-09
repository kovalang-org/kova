#!/usr/bin/env bash
# needs: cc:cc
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
# Each heap bug planted in checked-heap/ fails natively under `--internal-checked-heap` (the runtime's
# checking heap, runtime/core/checked_heap.h), naming its block's site, in dev and release; the
# panic's own line (" at …") differs between the two and is cut.
# The pure Kova probes also run as written static executables.
set -euo pipefail
kova=$(realpath "$1")
probe=$(realpath "$(dirname "$0")")
output=$probe/../../../tools/kova_output.py
scratch=$(mktemp -d "$TMPDIR"/kova-checked-heap.XXXXXXXX)
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" XDG_CACHE_HOME="$scratch/cache"
unset KOVA_PROBE_CTOR
cp -r "$probe/checked-heap" "$scratch/pkg"

check_static() {
    local entry status want
    # Turn one pure test at a time into main, leaving allocation lines in place.
    # The clean control leaves out the poisoned write. C-backed tests cannot link as pure musl programs.
    for entry in 1 2 3 clean; do
        awk -v entry="$entry" '
            /^test "/ {
                selected = ++test_no == (entry == "clean" ? 3 : entry)
                print selected ? "fn main(args: []String) u8 {" : "pub fn other_" test_no "() {"
                next
            }
            entry == "clean" && selected && /ptr::write\(p, 7\)/ {
                print "    if args.len() == 3 {\n    " $0 "\n    }"
                next
            }
            selected && /^}/ { print "    return u8(args.len()) + 40" }
            { print }
        ' "$scratch/pkg/hosted/probe.test.kova" >"$scratch/pure/probe.kova"
        (cd "$scratch/static" && CC=/dev/null "$kova" build --out-dir=. "$@" "$scratch/pure/probe.kova") >&2
        status=0
        ("$scratch/static/probe" arg >"$scratch/stdout" 2>"$scratch/out") 2>/dev/null || status=$?
        case $entry in
            1|2) want=134 ;; # SIGABRT from the guarded-access panic
            3) want=1 ;;    # End hook overrides main's return of 42
            clean) want=42 ;;
        esac
        if [[ $status != "$want" || -s "$scratch/stdout" || ($entry == clean && -s "$scratch/out") ]]; then
            printf 'static checked heap %s: exit %s (wanted %s)\n' "$entry" "$status" "$want" >&2
            cat "$scratch/stdout" "$scratch/out" >&2
            return 1
        fi
        if [[ $entry != clean ]]; then
            sed -E 's/\) at .*$/)/' "$scratch/out"
        fi
    done >"$scratch/static-reports"
    diff -u "$scratch/hosted-reports" "$scratch/static-reports"
}

check_hosted() {
    local pkg=$1 target=$2 count=$3 status=0
    (cd "$pkg" && "$kova" test "${flags[@]}" "$target") >"$scratch/out" 2>"$scratch/err" || status=$?
    if [[ $status != 1 ]]; then
        cat "$scratch/out" "$scratch/err" >&2
        return 1
    fi
    python3 -B "$output" "$scratch/out" counts 0 "$count"
    python3 -B "$output" "$scratch/out" rows --detail 'panic: ' --detail 'heap check: ' |
        sed -E 's/(gave out) at .*$/\1/; s/\) at .*$/)/' >"$scratch/got"
    diff -u "$pkg/expected.txt" "$scratch/got"
}

if [[ ${4:-} == --smoke ]]; then
    flags=(--internal-checked-heap)
    check_hosted "$scratch/pkg/hosted" probe.test.kova 3
    exit
fi

# glibc runs an INITFIRST DSO's constructor before executable preinit.
read -r -a cc_words <<< "${CC:-cc}"
"${cc_words[@]}" -shared -fPIC -Wl,-z,initfirst "$scratch/pkg/probe.c" -o "$scratch/libkova_checked_heap_probe.so"
export LIBRARY_PATH="$scratch${LIBRARY_PATH:+:$LIBRARY_PATH}"
export LD_LIBRARY_PATH="$scratch${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
mkdir "$scratch/pure" "$scratch/static"

for mode in dev release; do
    flags=(--internal-checked-heap)
    [[ $mode == release ]] && flags+=(--release)
    # The handle tests exercise the system-cc link; the pure stale pointer
    # tests run in memory first so the written executables can be compared.
    check_hosted "$scratch/pkg" . 4
    check_hosted "$scratch/pkg/hosted" probe.test.kova 3
    # The last test invocation above is the pure, in-memory run.
    sed -nE '/^      (panic|heap check): /{s/^      //; s/probe\.test\.kova:/probe.kova:/g; p;}' \
        "$scratch/got" >"$scratch/hosted-reports"
    check_static "${flags[@]}"
    echo "checked heap static $mode: matches in-memory"
    status=0
    KOVA_PROBE_CTOR=free "$kova" run "${flags[@]}" "$scratch/pkg" >"$scratch/out" 2>&1 || status=$?
    if [[ $status != 42 ]] || grep -Fq 'heap check:' "$scratch/out"; then
        cat "$scratch/out" >&2
        exit 1
    fi
    status=0
    KOVA_PROBE_CTOR=atexit "$kova" run "${flags[@]}" "$scratch/pkg" >"$scratch/out" 2>&1 || status=$?
    if [[ $status != 1 ]] || ! grep -Fxq 'heap check: leak: 1 block (8 bytes) allocated at src/thing.kova:5:11, never freed' "$scratch/out"; then
        cat "$scratch/out" >&2
        exit 1
    fi
    echo "checked heap $mode: ok"
done

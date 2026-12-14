#!/usr/bin/env bash
# needs: clang addr2line
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
# A race between native Kova and instrumented C, in both tiers:
# ThreadSanitizer must see the native access, read or write. Assert
# on the report, not on timing or lost updates.
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
export CC=clang TSAN_OPTIONS=halt_on_error=1:exitcode=66:allow_addr2line=1
for tier in dev release; do
    mkdir -p "$3/$tier"
    cd "$3/$tier"
    cp -R "$here/package" .
    flags=()
    if [[ $tier == release ]]; then flags=(--release); fi
    "$1" build --out-dir=. ${flags[@]+"${flags[@]}"} --sanitize=thread package 2>build.err ||
        { cat build.err >&2; exit 1; }
    for side in kova-writes c-writes; do
        if [[ $side == kova-writes ]]; then
            write=write_in_kova read=c_read_word
        else
            write=c_write_word read=read_in_kova
        fi
        ./mixed_race $side >control.out 2>control.err
        if [[ $(cat control.err) != 'workers released' || -s control.out ]]; then
            cat control.out control.err >&2
            exit 1
        fi
        for _ in 1 2 3; do
            status=0
            # The report's symbolizer, a child holding the program's stderr, outlives it until
            # it reads end of file; the pipe makes this wait for it rather than leave it behind.
            ./mixed_race $side fault 2>&1 >race.out | cat >race.err || status=$?
            if [[ $status != 66 ]] ||
                [[ $(head -n 1 race.err) != 'workers released' ]] ||
                ! grep -q '^WARNING: ThreadSanitizer: data race' race.err ||
                ! grep -Eiq 'write of size 8' race.err || ! grep -Eiq 'read of size 8' race.err ||
                ! grep -q "$write" race.err || ! grep -q "$read" race.err; then
                echo "$tier $side: expected a race between $write and $read, exit $status" >&2
                cat race.out race.err >&2
                exit 1
            fi
        done
    done
done

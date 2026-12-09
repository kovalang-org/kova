#!/usr/bin/env bash
# needs:
set -euo pipefail
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/value-walk-growth-oom

mkdir -p "$work/pkg" "$work/bin"
cp "$here/chain.kova" "$work/pkg/main.kova"
cd "$work/bin"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
unset KOVA_INTERNAL_WALK_GROWTH_OOM
ops=(drop cleanup equal hash clone display format)
for heap in normal checked; do
    flags=(); [[ $heap == normal ]] || flags+=(--internal-checked-heap)
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
    for op in "${ops[@]}"; do
        # The control returns normally, so the checking heap can audit the frees.
        ./main "$op"
        # The exact site distinguishes the requested walk from a later walk or drop.
        case $op in
            drop)    site=21:5 ;;
            cleanup) site=27:1 ;;  # the `}` that drops the list
            equal)   site=31:14 ;;
            hash)    site=38:14 ;;
            clone)   site=45:29 ;;
            display) site=53:17 ;;
            format)  site=74:11 ;;
        esac
        want="panic: out of memory at main.kova:$site"
        for growth in first later; do
            status=0
            # Suppress the shell's abort notice, not the program's stderr.
            { (export KOVA_INTERNAL_WALK_GROWTH_OOM=$growth; exec ./main "$op") >stdout 2>stderr || status=$?; } 2>/dev/null
            if [[ $status != 134 || -s stdout || $(head -n 1 stderr) != "$want" ]] || grep -q '^heap check:' stderr; then
                printf '%s/%s/%s: expected exit 134, empty stdout and "%s"; got exit %s\n' "$heap" "$op" "$growth" "$want" "$status" >&2
                cat stdout stderr >&2
                exit 1
            fi
        done
    done
done

# Even with the probe's exact environment, release ignores the fault request.
"$kova" build --out-dir=. --release "$work/pkg/main.kova"
for growth in first later; do
    for op in "${ops[@]}"; do
        KOVA_INTERNAL_WALK_GROWTH_OOM=$growth ./main "$op"
    done
done

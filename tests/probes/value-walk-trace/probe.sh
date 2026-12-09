#!/usr/bin/env bash
# needs: readelf diff
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/value-walk-trace

mkdir -p "$work/pkg" "$work/bin"
cp "$here/value_walk_trace.kova" "$work/pkg/main.kova"
cd "$work/bin"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
    if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
    (ulimit -s 512; ./main equality ok; ./main clone ok)
    for mode in "equality leaf" "equality slice" "equality sibling" "equality mismatch" "clone leaf" "clone sibling" hash; do
        read -r -a args <<< "$mode"
        rc=0
        { (ulimit -s 512; exec ./main "${args[@]}") >stdout 2>stderr || rc=$?; } 2>/dev/null
        [[ $rc == 134 && ! -s stdout ]]
        # Check the panic site and logical frame order.
        case "$mode" in
            "equality mismatch") want=("panic: after mismatch at main.kova:93:13" "  in main main.kova:93:13") ;;
            equality*)
                want=("panic: equality trace at main.kova:11:9" "  in Hook == Hook main.kova:11:9")
                case "$mode" in
                    *leaf) want+=("  … 80 frames in std") ;;
                    *slice) want+=("  … 81 frames in std" "  in main         main.kova:84:21") ;;
                esac
                [[ $mode == *slice ]] || want+=("  in main         main.kova:92:18") ;;
            clone*)
                want=("panic: clone trace at main.kova:18:9" "  in Hook.clone main.kova:18:9")
                [[ $mode != *leaf ]] || want+=("  … 80 frames in std")
                want+=("  in main       main.kova:96:32") ;;
            hash) want=("panic: hash trace at main.kova:25:9" "  in Hook.hash main.kova:25:9"
                        "  in hash_tree main.kova:69:12" "  in main      main.kova:76:9") ;;
        esac
        [[ $tier == dev ]] || want=("${want[0]}")
        diff -u <(printf "%s\n" "${want[@]}") stderr
    done
done

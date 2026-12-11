#!/usr/bin/env bash
set -euo pipefail
fixture=$(dirname "$(realpath "$0")")
kova=$(realpath "${1:-$fixture/../../../zig-out/bin/kova}")
out=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-epoll.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
cd "$out"
# The probe runner's cache, whose C objects the run's probes share; standalone, a private one.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$out/cache}"
export ASAN_OPTIONS=detect_leaks=1:detect_stack_use_after_return=1:halt_on_error=1
export UBSAN_OPTIONS=halt_on_error=1
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
# $CC's defines, forced header and ThreadSanitizer reach the runtime only if the build compiles
# it from source, not the install's object.
export KOVA_INTERNAL_RUNTIME_SOURCE=1
cc="clang -Wall -Wextra -Werror -DKOVA_INTERNAL_IO_EPOLL=1 -D_GNU_SOURCE -include $fixture/vendor/accept_fault.h -Wl,--wrap=epoll_wait,--wrap=mprotect,--wrap=munmap,--wrap=close"
modes=(release asan tsan)
if [[ -n ${2:-} ]]; then modes=("$2"); fi
for mode in "${modes[@]}"; do
    flags=()
    opt_cc="$cc"
    case $mode in
        asan) flags+=(--sanitize) ;;
        # Preserve the runtime compile define: --sanitize=thread ignores CC.
        tsan) opt_cc+=' -fsanitize=thread -fno-omit-frame-pointer' ;;
    esac
    workers_list=(1 2 4)
    if [[ -n ${3:-} ]]; then workers_list=("$3"); fi
    for workers in "${workers_list[@]}"; do
        CC="$opt_cc -DKOVA_INTERNAL_IO_WORKERS=$workers" timeout -k 2s 75s "$kova" build --out-dir=. --release ${flags[@]+"${flags[@]}"} "$fixture"
        timeout -k 2s 15s python3 -B "$fixture/drive.py" ./epoll_http "$mode" "$workers"
        echo "PASS $mode $workers workers: stock HTTP keep-alive, dual interests, timer/retry, disconnect and SIGTERM grace"
    done
done

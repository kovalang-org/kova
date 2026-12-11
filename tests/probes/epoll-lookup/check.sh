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
# $CC's defines and ThreadSanitizer reach the runtime only if the build compiles it from source,
# not the install's object.
export KOVA_INTERNAL_RUNTIME_SOURCE=1
cc='clang -Wall -Wextra -Werror -D_GNU_SOURCE'
epoll=(-DKOVA_INTERNAL_IO_EPOLL)
run() { timeout -k 2s 15s "$@"; }
build() { timeout -k 2s 90s "$@"; }
modes=(threaded release asan tsan)
if [[ -n ${3:-} ]]; then modes=("$3"); fi
if [[ -z ${2:-} || $2 == wire ]]; then
    for mode in "${modes[@]}"; do
        flags=()
        options=("${epoll[@]}")
        case $mode in
            threaded) options=() ;;
            asan) flags+=(--sanitize) ;;
            # --sanitize=thread ignores CC and would lose our private defines.
            tsan) options+=(-fsanitize=thread -fno-omit-frame-pointer) ;;
        esac
        compiler=$kova
        if [[ $mode == threaded ]]; then compiler=${kova%/*}/kova-threads; fi
        CC="$cc ${options[*]} -Wl,--wrap=getaddrinfo,--wrap=freeaddrinfo" \
            build "$compiler" build --out-dir=. --release ${flags[@]+"${flags[@]}"} "$fixture"
        scenario=detached
        if [[ $mode == threaded ]]; then scenario=named; fi
        run python3 -B "$fixture/drive.py" ./epoll_lookup "$scenario"
        echo "PASS $mode named bind and HTTP dial, exact downstream wire and $scenario drain"
    done
fi

if [[ -z ${2:-} || $2 == races ]]; then
    # The white-box phase stands alone; patch the copied runtime's queue size to
    # reach contention with one helper, not hundreds.
    cp -r "$fixture/../../../lib/runtime" .
    sed -i -e 's/^static const size_t kova_native_threads = 512;$/static const size_t kova_native_threads = 1;/' \
        -e 's/^#define KOVA_NATIVE_QUEUE 8$/#define KOVA_NATIVE_QUEUE 1/' runtime/os/linux/io_native.h
    wrap='-Wl,--wrap=getaddrinfo,--wrap=freeaddrinfo,--wrap=socket,--wrap=bind,--wrap=connect'
    for mode in "${modes[@]}"; do
        options=("${epoll[@]}")
        case $mode in
            threaded) options=() ;;
            asan) options+=(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer) ;;
            tsan) options+=(-fsanitize=thread -fno-omit-frame-pointer) ;;
        esac
        extra_wrap=(-Wl,--wrap=clock_gettime,--wrap=pthread_create)
        if [[ $mode == threaded ]]; then extra_wrap=(); fi
        build $cc -std=gnu11 -O2 -fno-optimize-sibling-calls -fstack-clash-protection -ffp-contract=off \
            ${options[@]+"${options[@]}"} -I. "$fixture/races.c" "$wrap" ${extra_wrap[@]+"${extra_wrap[@]}"} -pthread -lm -o races
        run ./races errors
        run ./races addresses
        if [[ $mode == threaded ]]; then
            echo 'PASS threaded completion between publication and park, resolver errors, address order and stock stop checkpoints'
            continue
        fi
        for scenario in cancel expire cancel-claim expire-claim; do
            run ./races "$scenario"
        done
        echo "PASS $mode completion before suspend, resolver errors, address order, stop checkpoints, cancel/expire races and bounded reuse across roots"
    done
fi

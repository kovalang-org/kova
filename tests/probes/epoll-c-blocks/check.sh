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
# $CC's worker count reaches the runtime only if the build compiles it from source, not the
# install's object.
export KOVA_INTERNAL_RUNTIME_SOURCE=1
cp -R "$fixture" "$out/pkg"
wrap=-Wl,--wrap=kova_crypto_sha256,--wrap=pthread_create

# Exercise the actual executable, including its shared std #c(blocks) wrapper.
# One worker: HTTP must progress there while all 12 C jobs are in read(0).
epoll='-DEXPECT_EPOLL=1 -DKOVA_INTERNAL_IO_WORKERS=1'
modes=(release threaded dev asan tsan)
if [[ -n ${2:-} ]]; then modes=("$2"); fi
for mode in "${modes[@]}"; do
    cc="clang -Wall -Wextra -Werror -Qunused-arguments $wrap"
    build=()
    override=''
    case $mode in
        release) build=(--release); cc+=" $epoll" ;;
        threaded) build=(--release) ;;
        dev) cc+=" $epoll" ;;
        asan) build=(--sanitize); cc+=" $epoll" ;;
        tsan)
            # --sanitize=thread ignores CC; pass the fixture flags to Clang directly.
            build=(--sanitize=thread)
            override="#+${epoll/ / +} +-Qunused-arguments +$wrap"
            ;;
    esac
    compiler=$kova
    if [[ $mode == threaded ]]; then compiler=${kova%/*}/kova-threads; fi
    export CC="$cc" CCC_OVERRIDE_OPTIONS="$override"
    timeout -k 2s 90s "$compiler" test ${build[@]+"${build[@]}"} --internal-test='simulated tasks keep marked C calls inline' "$out/pkg"
    timeout -k 2s 90s "$compiler" build --out-dir=. ${build[@]+"${build[@]}"} "$out/pkg"
    timeout -k 2s 25s python3 -B "$fixture/drive.py" 12 ./epoll_c_blocks
    echo "PASS $mode executable, CPU/sim inline, program/std blocked reads, HTTP, native C ABI and silent stderr"
done

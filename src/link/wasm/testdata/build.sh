#!/bin/sh
# Builds the objects here again: sh build.sh CLANG, a Clang with the WebAssembly target. Those checked in are Clang 24's.
set -e
cd "$(dirname "$0")"
clang="$1 --target=wasm32 -O2 -nostdlib -fno-builtin -ffunction-sections -fdata-sections"
$clang -c runtime.c -o runtime.o
c() { out=$1; shift; $clang -Wno-everything "$@" -c refused.cc -o "refused/$out.o"; }
c constructor -DCONSTRUCTOR
c thread_local -DTHREAD_LOCAL -x c -pthread -matomics -mbulk-memory
c comdat -DCOMDAT
c exception -DEXCEPTION -fwasm-exceptions
c position_independent -DPOSITION_INDEPENDENT -fPIC
c debug_info -g "-ffile-prefix-map=$PWD=." -fdebug-compilation-dir=.
c wide --target=wasm64

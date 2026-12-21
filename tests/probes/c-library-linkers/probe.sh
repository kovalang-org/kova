#!/usr/bin/env bash
# needs: cc
set -euo pipefail
kova=$1
fixture=$(realpath "$(dirname "$0")/../../cases/c-abi/c_library_dlclose")
cd "$3"

# Its exports start threads and allocate, so the archive holds the runtime's thread-locals
# and the heap's.
cp -R "$fixture" unload
"$kova" build --release --out-dir=. unload
if [[ $(uname -s) == Darwin ]]; then shared=libunload.dylib; else shared=libunload.so; fi
grep -Fx "// Link libunload.a with -lm, or $shared." unload.h

cat >host.c <<'C'
#include "unload.h"
int main(void) {
    return unload_add(2, 3) != 5 || unload_tasks(10) != 42;
}
C

cc host.c libunload.a -lm -o host-cc
./host-cc

# Only an explicit interoperability dispatch keeps these exact C-tested libraries.
if [[ -n ${KOVA_ZIG_EXPORT:-} ]]; then
    python3 "$(dirname "$0")/../zig_interop.py" export "$KOVA_ZIG_EXPORT" "$kova"
fi

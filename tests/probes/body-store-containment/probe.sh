#!/usr/bin/env bash
# needs: python3
# A development build whose body store checks containment on every body
# (KOVA_INTERNAL_CONTAIN_SAMPLE=1) takes about the memory of one that checks almost none. A
# Debug compiler also checks each answer against a reference walk of its own; the proofs that
# walk keeps are one table for the whole build, not one per body: a table per body grows with
# bodies times types and instances, about doubling this build's peak memory. A compiler built
# without the reference walk passes as well.
set -euo pipefail
kova=$1
work=$3/body-store-containment
here=$(dirname -- "$(realpath -- "$0")")
mkdir -p "$work"
python3 "$here/write.py" "$work/package"

# peak SAMPLE: the build's peak memory, in the platform's unit, with a cache of its own.
peak() {
    rm -rf "$work/cache-$1" "$work/build-$1"
    cp -R "$work/package" "$work/build-$1"
    (cd "$work/build-$1" && XDG_CACHE_HOME="$work/cache-$1" KOVA_INTERNAL_CONTAIN_SAMPLE=$1 python3 -c '
import resource, subprocess, sys
done = subprocess.run(sys.argv[1:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
if done.returncode != 0:
    sys.exit(f"{sys.argv[1]} build: exit {done.returncode}\n{done.stdout}")
print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
' "$kova" build .)
}

every=$(peak 1)
few=$(peak 1000000)
if (( every * 10 > few * 14 )); then
    printf 'containing every body took %s, against %s for almost none: over 1.4 times\n' "$every" "$few" >&2
    exit 1
fi
printf 'contained every body in %s%% of the memory of almost none\n' $((every * 100 / few))

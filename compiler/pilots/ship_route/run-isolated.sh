#!/usr/bin/env bash
# Run the trusted fixture from its scratch directory without host tools.
# This is an execution check, not a sandbox for untrusted programs.
set -euo pipefail
case $(uname -s) in
Darwin)
    # macOS needs its system libraries and services, not Xcode. A deny-by-default
    # exec policy permits just this executable (including its self-reexec).
    exe=$(pwd -P)/${1#./}
    shift
    case "$exe" in *[\"\\]*) exit 2;; esac
    export PATH=/empty HOME="$PWD"
    exec /usr/bin/sandbox-exec -p "(version 1)(allow default)(deny process-exec)(allow process-exec (literal \"$exe\"))" "$exe" "$@"
    ;;
Linux)
    # A fresh root contains the two executables and their dynamic dependencies.
    # Mount proc for std::process::executable and only /dev/null for child stdin.
    root=$(mktemp -d "$PWD/../ship-run.XXXXXX")
    trap 'rm -rf -- "$root"' EXIT
    mkdir -p "$root"/{bin,dev,proc,work}
    touch "$root/dev/null"
    exe=$1
    cp -L /bin/sh "$root/bin/sh"
    ldd "$exe" /bin/sh | awk 'NF > 1 {for (i=1; i<=NF; i++) if ($i ~ /^\//) {print $i; break}}' | sort -u |
        while IFS= read -r lib; do
            mkdir -p "$root${lib%/*}"
            cp -L "$lib" "$root$lib"
        done
    unshare --user --map-root-user --mount --pid --fork /bin/sh -eu -c '
        root=$1; shift
        mount -t proc proc "$root/proc"
        mount --bind /dev/null "$root/dev/null"
        mount --bind "$PWD" "$root/work"
        exec chroot "$root" /bin/sh -eu -c '\''cd /work; export PATH=/empty HOME=/work; exec "$@"'\'' sh "$@"
    ' sh "$root" "$@"
    ;;
*) exit 2;;
esac

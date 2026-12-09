#!/usr/bin/env bash
# needs: cc:cc cc:clang ar
set -eu
kova=$1
here=$(dirname -- "$(realpath -- "$0")")

# The C constructor checks the exact descriptor set. Start without
# caller descriptors; the probe itself adds the intentional fd 87.
# Linux lists them in /proc, macOS in /dev/fd; `eval`, as bash 3.2 (macOS's) has no `{fd}>&-`.
fds=/proc/$$/fd
[[ -d $fds ]] || fds=/dev/fd
for path in "$fds"/*; do
    fd=${path##*/}
    if (( fd > 2 )); then eval "exec $fd>&-"; fi
done
unset ZIG_PROGRESS
exec bash "$here/paired-c-abi.sh" "$kova"

# Hosted load receipt

On GNU/Linux and macOS the receipt runs `kova run` and `kova test` of the installed compiler twice per row, in separate source trees and caches. The installed compiler builds the image both times. A library (`redirect.c`, built by `generate.py`) intercepts its hosted helper spawns, gives each spawn a recording directory, and substitutes the port (`hosted::helper_main`) for the second leg. The substituted executable runs beside a link to the install's `kova-runtime`. It acknowledges its start before checking the request; the receipt requires every port acknowledgment and none in the installed compiler's leg.

The receipt compares exit status, standard output and error, placement receipts (`KOVA_INTERNAL_IMAGE_PLACEMENT`), and the requests actually sent. The lifeline's parent PID is set to zero for comparison. On macOS successful program helpers must report a nonzero loaded address; the address itself varies between launches. The driver prints one verdict per row and counts expected, matched, unmatched and skipped rows; any unmatched row fails it.

The rows (`generate.py`): programs with and without an exit status, a panic, the hash seed, std's C, a stack overflow, a release runtime and the checking heap; tests with individual helpers in development, release and with the checking heap; and a test run that must use a single server helper without falling back. Two controls substitute requests with an unresolved import or an oversized mapping; both helpers must receive the substituted bytes and report `Unsupported`. The unresolved control also loads the same request without exiting, checks that the whole mapping is gone, and on macOS executes a separate JIT page on the same thread to check that execute mode was restored. The Darwin arm64 retry control injects the write-switch breakpoint and raises an unrelated SIGTRAP during backoff, which must reach the prior handler. The stack overflow's count of repeated frames is masked because the helpers' own stack frames differ.

Run from the repository root using the install and C reader archive built on the same host as the receipt. For a remote host, run the same commands on its checkout with `tools/remote_run.py --host linux-arm64|macos --at REF -- bash -c '…'`; use that checkout's `zig-out`, not a cross-built install.

```sh
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) lane=linux-x86_64 ;;
    Linux-aarch64) lane=linux-arm64 ;;
    Darwin-arm64) lane=macos-arm64 ;;
esac
bin=$PWD/zig-out/bin
stash=$PWD/vendor/kstash/$lane
python3 -B compiler/tests/hosted_load/generate.py "$work/in"
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" "$bin/kova" build --out-dir="$work/out" compiler/tests/hosted_load
"$work/out/hosted_load" receipt --bin "$bin" --in "$work/in"
```

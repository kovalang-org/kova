# Hosted load receipt

On Linux the receipt runs `kova run` and `kova test` of the installed compiler twice per row, in two copies of the row's sources, each in a cache of its own. The installed compiler builds the image both times; its hosted helper is the installed `kova` itself the first time and this driver (`hosted::helper_main`) the second. A preloaded library (`redirect.c`, built by `generate.py`) gives each helper spawn its own recording directory and starts the driver in place of `kova` for the port leg. The driver runs as a helper from a copy beside a link to the install's `kova-runtime`. It acknowledges each start in that spawn's directory before checking the request, even if setup later refuses. The receipt requires every port acknowledgment and none in the installed compiler's leg. On other hosts each row is skipped because the interposer requires Linux.

Compared byte for byte: the exit status, standard output and error, the placement receipts the helpers wrote (`KOVA_INTERNAL_IMAGE_PLACEMENT`) and the requests sent, a test's lifeline parent, the sending process's id, written 0. Each row prints one line, then the counts of expected, matched, unmatched and skipped rows; the driver fails if any is unmatched.

The rows (`generate.py`): programs with a status, without one, a panic, the hash seed, std's C, a stack overflow, a release runtime and the checking heap; a run's tests, each in a helper of its own, in development, release and with the checking heap; and two controls on the first program's request, changed so that a name it imports binds nowhere and so that its mapping is too large to make, which both helpers must receive byte for byte and refuse with the `Unsupported` setup byte. A stack overflow's count of a repeated frame isn't compared: it is how many frames fit below the helper's own, which differ. A run's test server isn't ported, so its row is counted and skipped.

From the repository root, with a host install and its C reader archive (GNU/Linux):

```sh
work=$(mktemp -d)
python3 -B compiler/tests/hosted_load/generate.py "$work/in"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --out-dir="$work/out" compiler/tests/hosted_load
"$work/out/hosted_load" receipt --bin zig-out/bin --in "$work/in"
rm -r -- "$work"
```

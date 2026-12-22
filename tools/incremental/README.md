# Reused builds against fresh ones

The development compiler keeps no result for one body, so what can go stale is a whole build: the executable an unchanged program reuses. `full`'s `build-pairs` lane runs [program_pairs.py](program_pairs.py).

## Cached against uncached commands

`python3 tools/incremental/cached_builds.py --kova /path/to/kova` compares what a user sees: exit code, both streams, the sources left behind and the executable, with a warm cache and with `KOVA_CACHE=0` and an empty one. It reads no key and no internal report, so it holds for any cache. It runs every fixed pair there and back from either side, callers that reach a changed operator through another operator, a generic or `std`, and seeded edits of a package (`--pkg`, `--n`, `--seed`) that share one cache.

A comparison that never fails proves nothing. `--break receipt --src DIR` leaves the sources' text out of the [whole build's receipt](../../design/compiler/build.md#machine-caches) in a scratch copy of the repository; a compiler built from it must fail the comparison, which `--expect-stale` turns into a pass. A control whose source has moved is an error.

## Exact build differential

On x86-64 Linux with the system GCC driver and the source-backed development install, run `python3 tools/incremental/program_pairs.py /path/to/kova` with the install's ordinary runtime and std settings. Run without internal reports or verification: these request real compiler work and therefore bypass executable receipts. The test copies the compiler and installed inputs before changing them and compares status, both streams and product bytes against cache-disabled builds. It also checks that an unchanged build leaves the receipt and executable untouched, that a missing, altered or non-executable output forces a rebuild, and that an obstructed output prevents publication. It retargets a selected subtree and races publishers in one and two checkouts. With an external development snapshot instead (the launcher’s runtime and snapshot settings, no live source override), the same command checks that invalidating the optional std PIE index falls back to source without publishing a receipt, then restores it. Only a private copy of that index is changed.

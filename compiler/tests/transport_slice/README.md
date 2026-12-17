# Release home transport receipt

`transport_slice strict CAPTURE_DIR...` replays lane 0 of each capture. Ordinals come from the tape; logical signatures and transport leaves come from checked facts via Plan. The replay compares graph bytes, verifies the graph with physical call shapes, and compares its rebuilt index to `pre-opt`. It rejects missing frame rows, incomplete pairs, and unresolved declaration or call joins. `receipt` allows reported skips for unsupported checked layouts; `strict` refuses all skips and requires a rewrite.

The recorder emits a `translated`/`transport` pair when it rewrites a graph. Without a pair, the replay uses `pre-opt` as input, requires no rewrite, and round-trips the graph and index even in development mode. The tally labels these inferred-input no-ops separately from independent before/after comparisons.

The small inputs cover argument and result homes, calls from unchanged and transported entries, specialised copies, compatible and incompatible enum arms, error tags, optionals, and zero-sized fields. The real-I/O C fixture exercises `#c(blocks)`: on Linux the wrapper and body transport the declaration's home lanes, and the runner rewrites its call without changing its own ABI.

A capture directory is the `one/` directory produced by `tools/selfhost/seam_fixtures.py`. After recording `calls.kova` in dev and release modes, run `python3 -B compiler/tests/transport_slice/controls.py DRIVER CALLS_DEV_DIR CALLS_RELEASE_DIR NEW_SCRATCH_DIR` to check that strict mode rejects a missing frame row, broken entry and callee joins, and a changed no-op index.

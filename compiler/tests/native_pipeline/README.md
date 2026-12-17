# Cold native pipeline receipt

The driver starts from the checked-image seam (`core-0.ksc`). It runs Plan, builds the written startup adapter, and lowers, verifies, selects, allocates and emits the planned private bodies in order. It appends constants after the bodies. It compares the ordered plan and verified pre-optimisation graph rows as well as the whole ordered `KFR`, never using `KSM` input or recorded graph rows for code generation. Every match is counted as using recorded checked inputs. Reordering or deleting a fragment must fail comparison.

The route admits cold, written x86-64 Linux programs with scalar results. The main adapter takes no program arguments or `Io`. No optimiser runs, so the whole-image receipt refuses release and graph passes. `build` emits without comparing output.

A `transport:CAPTURE_DIR` receipt instead checks only the release transport boundary. The caller and callee start with their logical ABIs; the pipeline rewrites both, verifies the physical graphs against the physical ABIs and passes them to selection. Both graph frames per rewrite must match in body and stage order. The receipt rejects a missing translation, reordered frames, the wrong stage, an unverified transport or changed graph bytes. It does not compare release optimiser stages or fragments.

For a scale check, generate the 26,116-line program with `python3 compiler/tests/native_pipeline/scalar_scale.py > "$scratch/scalar_scale.kova"` and capture it with `tools/selfhost/seam_fixtures.py`. Run `native_pipeline receipt "$capture/one"` outside timing to compare all 258 fragments, as well as the plan and graphs. Fast checks use the small witnesses, so unrelated source edits do not repeat the scale comparison.

For the same-seam peak RSS measurement, use `/usr/bin/time -f %M` on the reference compiler's `--internal-replay-core "$capture/one/core-0.ksc"` and on `native_pipeline build "$capture/one"`, both with recorders off. Neither timed command checks sources or links.

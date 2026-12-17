# Lowering and graph comparisons

The lowering entry's lanes are the signature's scalar lanes and the caller's site pointer; the graph's check, copy and trace settings come from the recorded options; the cleanup runner and drop step are Plan's bindings, read from the recorded `graphs.tsv`.

The receipt compares each lowered body's signature lanes, verified graph and index with the corresponding bytes in its pre-optimisation frame in `graphs.rows`. The frame's ABI prototypes come from the recording (Plan's output). The comparison excludes the entry ABI, verifier-input tables and any entry bindings taken from the recording. A graph row must name a verified frame by lane and ordinal. A root body can account for one row with its exact package, path, span, role, instance and variant. Each such skip prints the row key and the checker, fact sealing or lowering refusal; duplicate keys or ordinals fail. Generated graphs (including task wrappers and outlined iterator pass continuations) and graphs from other packages have separate counts.

A function with a formal passed by reference or a formal or result that is not one scalar lane, or whose body has a form lowering does not take yet (a `core::Form`), is named with that form and its graph frame skipped. A lowered body with no recorded frame is unmatched too.

This driver still admits only scalar signatures to lowering; the [lowering slice](../../../lower_slice) exercises record operands and result homes from Plan. Set `KOVA_SLICE_FRAME=PATH` to write the compared signature, graph and index bytes of a differing frame for inspection.

# Comparing core graphs

Set `KOVA_INTERNAL_CORE_GRAPHS` to a **new** file outside the build inputs and outputs. On normal command completion the compiler publishes a versioned TSV receipt. It does not request additional graphs or verification, override cache, pack, or optimizer decisions, or change how the command reports errors. It does not overwrite an existing file, and receipt I/O failure is silent; the caller must require a complete receipt. An interrupted compiler need not publish one.

```sh
KOVA_INTERNAL_CORE_GRAPHS=left.tsv kova build --no-cache --release path/to/package
KOVA_INTERNAL_CORE_GRAPHS=right.tsv other-install/bin/kova build --no-cache --release path/to/package
python3 tools/core_graphs.py left.tsv right.tsv
```

Use identical inputs, working directory and options. Compare cold builds for graph parity and warm builds separately for reuse. An empty receipt (`end` with zero lanes) means the command did not reach image planning, not that any graphs agreed. A refusal after planning records the first gap. A fragment hit or linked pack entry does not imply an empty graph or trigger another lowering.

A lane names the target, action, route, tier, source snapshot and code-generation options. Graph rows use the [checked-body key](checked_bodies.md) with an explicit variant. Generated recipes without a source origin use their own scope and recipe name, not an invented byte span. Graph-local IDs and image-local binding ordinals refer to their ordered rows, not to live addresses. A graph row carries separate 128-bit BLAKE3 prefixes for lanes, operations (including operand order), blocks and terminators, slots and their bounds, source/effect sites, constants, and ABI shapes. Integers and lengths are unsigned little-endian 64-bit words (signed values are sign-extended); enum and union tags are counted names except for ordinal IDs. Slices are counted and encoded in order, not hashed as pointer-bearing structs.

`pre-opt` is the verified input to the pass pipeline. If lane transport rewrites the graph, `translated` and `transport` show that boundary too. An enabled pipeline pass records its output even when unchanged or skipped by its own applicability check. Stages are observed in place: verification runs at the compiler's ordinary sites, including builds that verify only the last edited pass. Leading guards and late native unrolling have their own stages at the sites that produce them.

The ordered tape records roots and call edges, image entries, constants and recipes, resolution and splice decisions, variant retention, and late reservation and reuse. It is not sorted. The comparator names the first differing field at each matched body and stage, missing rows, and the first tape difference in each image. It exits 0 for equal complete receipts, 1 for differences, or 2 for unusable input.

# Compiler seam fixtures

`seam_fixtures.py KOVA SOURCE WORK` captures a build twice in fresh cache namespaces, at identical input spellings. It compares the command's status, streams and written files with the recorder off, then compares both captures. It removes each copied source tree before replay. Use a Zig-built host install with its `kova-runtime/std-prefix.image`. `--invalid` records a refused `check`; `--release` records release planning and its resolver. `WORK` must be new. The recorder is `KOVA_INTERNAL_SEAM_FIXTURES=DIR`; the harness sets it together with the receipts it compares. To record by hand, also set `KOVA_INTERNAL_CORE_GRAPHS`: the core and warm recorders take their body keys from that receipt, and without it they write `core.failed` or `warm.failed` (`MissingKeys`) instead of `core-N.ksc` and `warm-0.ksw`. Captures are inputs of one compiler build: read them with the replay of the same build. The four-byte magic carries the format version, and each record and object carries a check keyed by its row type's name, which catches a renamed type but not a changed field.

## Checker and core

| Input | Rows in storage order | Zig consumer and comparison |
|---|---|---|
| `front-N.ksf` | Request (target, purpose, root selection, package visibility, selected std modules); C headers (logical path and existing `KCR` table); ordered source snapshots and parser rows, including pending bodies; incoming diagnostics | `kova --internal-replay-checker front-N.ksf front-N.ksd`: runs the checker, compares `front-N.tsv` (ordered diagnostics/edits) and its lane of `bodies.tsv` (coverage and body, type, occurrence, edge, fact, edit and demand streams). |
| `front-N.ksd` | File scope rows; ordered local signatures and type declarations, using the installed std prefix's slots for inherited references | Reader binds sources and table positions and supplies the decoded local signatures to body checking. Declaration collection still rebuilds its private indexes and AST-dependent default bindings. |
| `core-N.ksc` | Route/target/ABI inputs, snapshot and image roots; C tables; neutral checked image metadata; local layouts and sparse prefix layout changes; functions, sparse prefix functions, tests and source keys | `kova --internal-replay-core core-N.ksc`: binds the installed prefix and runs planning, checked-fact lowering, verification, optimisation and native emission without running the package checker. Compare the ordered `graphs.tsv` and verified pre-Opt `graphs.rows`. |

The body lookup key is the existing checked-body key: logical package and file, half-open source byte span, role (including nested origin), and ordinary, template, or concrete type arguments. Do not match body rows by mangled symbol or the function slot alone. Slice order is significant. Function/type slots are joins into the recorded prefix-plus-local row spaces; occurrence, binding and node references are local to their recorded owners. These are not runtime addresses or names that survive a declaration reordering.

### Reading in another implementation

The schemas are the explicit row types in `src/driver/front_fixture.zig` and `src/driver/core_fixture.zig`, each file's sections declared in storage order as its `wire.Format`. [`fixture-schema.txt`](fixture-schema.txt) is printed from those types for a reader or writer in another implementation: each `KSF`, `KSD`, `KSC`, `KSW` and `KSL` file's sections, and each type's fields in order with their encoded width, presence bytes, union tags and enum values, object ordinals and external references, and the check key of every row and object type. `zig build fixture-schema` rewrites it; `python3 tools/test.py fast` fails its `fixture-schema` check when it differs from the types, after an edit to the printer, the codec or a file of a type it lists. Read the four-byte magic (`KSF`, `KSD`, `KSC` plus byte `3` for the checker/core formats), a counted `u32` object-offset directory (the length is in bytes), a counted object-byte region, then the counted row sections in the order above. The common codec is `src/checker/std_prefix_wire.zig`: little endian integers at their declared width rounded to a byte, one-byte presence bits, declared union/enum tags, and counted slices. Checked expression item runs use an object ordinal instead of an inline slice so separate constant reads retain the same run and its first-use ordering; the object is a `u32` count and that many expression references, and every empty run in a file is one object. A row section starts with its count and its exclusive row ends; each row starts with an eight-byte check. An object starts with its payload size and an eight-byte check, followed by the same field encoding. Addresses become object ordinals; bind external source and C prototype references through their file/table rows. Allocate object slots before filling fields so a long expression spine needs no recursion. The remaining shapes:

- Hash maps (types with a `KV` declaration): a `u32` count, then that many key/value pairs in the map's iteration order (insertion order for array hash maps). A repeated key is malformed.
- Lists (types with `items` and `fromOwnedSlice`): their `items` slice, a `u32` count and the elements. `[]const u8` is the count and the raw bytes; fixed arrays are their elements without a count; `void` is nothing.
- Floats: the IEEE bit pattern as an unsigned little-endian integer of the float's width.
- Pointers to an internal object: a `u32` ordinal into the object-offset directory.
- C tables: a `u32` table ordinal. In `KSF`/`KSD` the table ordinal is the importing file's position in the file rows; in `KSC` it is the position in its C table section.
- Sources and C function prototypes: a one-byte tag, then for tag `0` (bound) a source's `u32` file position, or a prototype's `u32` table ordinal and `u32` position in its table's function map; for tag `1` (standalone, not in any file or table row) a `u32` object ordinal. Version 2 packed these into one `u32`, with the high bit marking a standalone object, which a prototype at position 32,768 or later collided with.

The eight-byte check is little-endian `Wyhash(seed = key ^ index, payload)`. `key` is `Wyhash(seed = 0, name)` of the Zig `@typeName` of the row or object type, with `checked.facts.` and `checked.value_types.` spelled `facts.` and `value_types.`; `index` is the row's position in its section, or the object's byte offset in the object region. It only guards against reading the wrong type at that position, so another implementation may skip verifying it and read the eight bytes as opaque. The version and declaration-sidecar identity must match; these are compiler-internal inputs, not a supported interchange API.

The checker consumes `KSF` sources/pending spans and `KSD` signatures/scopes; for `import c`, feed the `KCR` blob to the existing C table reader. For lowering, read checked bodies, locals, occurrence templates, sparse overlays and ABI inputs from `KSC`; compare the verified result using the existing Kova reader in `compiler/src/core/fixture.kova`. `graphs.rows` is not an input to checked-to-core replay. Keep per-lane absence/decline distinct from an empty body. A `.failed` file means capture did not finish that seam.

## Native selection and written linking

| Input | Reader | Output checked |
|---|---|---|
| `mir-I-N.ksm` (`KSM` v1) | `kova --internal-replay-mir INPUT` | Runs selection, allocation and emission on a saved post-Opt graph, after late unroll. Compares the existing `MIR2` allocation input and allocation output, then the actual emitted fragment. |
| `fragments-I.kfr` (`KFR` v1) | Re-run the core replay with `KOVA_INTERNAL_SEAM_FIXTURES` set to a fresh directory | Every final ordered neutral fragment (not only the graph witnesses), including witnesses, constants and any late reservations that survived. |
| `link-I.ksl` / `archive-I.ksl` (`KSL` v1) | `kova --internal-replay-link INPUT OUTPUT` | Calls the native executable writer and compares the executable. The archive fixture also re-runs runtime reduction from the input archive members. |

The selection fixture carries the first emitted graph and, when there is one, the first that has both a branch and a call, with the actual emission ordinal and logical body key. It does not repeat the whole binding table for every body of a large image. Read `KSM` as a magic followed by four counted runs: request, ABI bindings, options and graph rows in the graph kernel wire (one run); `MIR2` input including its end word; allocation result; and one image wire fragment. The `MIR2` pair can also be given to the existing allocator replay. `KFR` is the magic, a count and fragments in image-wire format.

`KSL` uses the same framing as the front/core input. Its sections hold the machine and file writer options, the generated fragments and runtime objects (existing image and runtime-closure wire), then the archive bytes in input order, if any. The bound fixture records the route actually taken; it does not reopen archives to fake an archive walk on an installed-index hit. Pass `--archive` to the harness to use a copy of the install without runtime indexes, forcing the ordinary archive-input path.

## Warm and release

`--warm` builds a program twice in each image form's necessary order: a hosted run primes the summary and fragment stores; a second hosted run must hit both without reconstructing a body. A written build then sees the same summaries but no usable fragments. The harness requires zero new summaries in both warm runs, actual fragment writes in the second form, and reconstruction events, and compares the written executable to a cold build.

For the warm replay pass `core-0.ksc warm-0.ksw front-0.ksf front-0.ksd` to `--internal-replay-core`. `KSW` v3 carries logically keyed body sources, ordered resolved calls and interleaved recipe requests, followed by the completed local types, interning rows and C-function type/entry slots. The reader resolves declarations and builds private indexes, not bodies. It supplies the recorded summary to the planner; on demand it uses the usual private body materializer and verifies the recorded call tape. The replay has no package body/fragment store to publish into. The warm control is for non-generic program summaries, not independent installed-pack replay.

For release, use `--release --out-of-line PACKAGE::FUNCTION` on a program with one other splicable callee. `graphs.tsv` must show a retained and an out-of-line variant plus a resolver query and splice admission. The checked input carries the optimisation and out-of-line settings; replay re-runs the real demand stack, preserving its per-pass rows, resolver and budget order. The option is not a mutation of the recorded resolver results.

`--release --budget` instead requires a caller whose hot splices run out of the per-caller growth budget: `graphs.tsv` must show both an admitted splice and a `budget` refusal. A loop that calls one mid-sized (large, not small) callee from about sixty sites is enough.

## Coverage

`python3 tools/test.py fast` captures and replays `seam_smoke.kova` (a scalar branch program like the first row; checker, core, MIR, fragments and written link) after a change to the fixture writers and readers, their codec or `src/checked*.zig`; `--only seam-fixtures` runs it by hand. Each row passed the harness: two captures identical, recorder off and on identical, and the replay byte-equal at every seam the input reaches.

| Input | Checker | Core | MIR | Fragments | Written link |
|---|---|---|---|---|---|
| Scalar branch program (single file) | yes | yes | yes | yes | yes |
| Same, install without runtime indexes (`--archive`) | yes | yes | yes | yes | yes, archive walk too |
| `tests/cases/c-abi/c_narrow_args_program` (`import c`, system C link) | yes | yes | yes | yes | not replayed (system C link) |
| Calls to prototypes 1, 32,768 and 39,999 of a 40,000-prototype C header (`import c`) | yes | yes, bound at their table positions | yes | yes | not replayed (system C link) |
| `tests/cases/modules/package` (three modules) | yes | yes | yes | yes | yes |
| 32,768-operator wrapping expression with branch and `List` cleanup | yes | yes | yes | yes | yes |
| Same with a late unknown name (`--invalid`) | yes (refusal and edits) | none | none | none | none |
| Generated 100k-line package (seed 964) | yes | yes | yes | yes | yes |
| All 29 scoreboard packages, development build | yes | yes | yes | yes | yes (`math_fns` with an archive walk) |
| Warm hosted hit, then written fragment miss (`--warm`) | hit, no replay | yes, from `KSW` | yes | yes | yes, equal to cold |
| Release retained and out-of-line variant (`--out-of-line`) | yes | yes | yes | yes | yes |
| Release growth budget exhausted (`--budget`) | yes | yes | yes | yes | yes |

Not covered: the system C link (the program object and the C driver's link), packed std fragment replay, test and library images, hosts other than x86-64 Linux, and every graph of a large image at the MIR seam (two witnesses per image; the fragment seam compares all of them). The recorder's cost with it off was not measured. With it off, each stage checks one null pointer, while the MIR allocation hook (`mir_tape.observe`) and native emission (`Native.fragment`) check one per body.

## Using the fixtures from another implementation

A port of one stage reads the fixture of the seam before it and writes what the next seam reads, so it can be built and tested before its neighbours exist. A port's receipt is its output encoded in the next seam's neutral row format, compared byte for byte with what the Zig capture wrote. `bodies.tsv` and `graphs.tsv` are Zig-internal receipts: their digests hash Zig's in-memory layouts, so they serve only Zig-to-Zig controls, such as the replay commands above, and another implementation cannot reproduce them. Capture with this harness from the reference Zig install, then:

- **Checker port:** read `front-N.ksf` (sources, pending bodies, C tables, incoming diagnostics) and `front-N.ksd` (scopes, signatures, type declarations). Compare its diagnostics and edits with `front-N.tsv`. Encode the checked bodies it produces as the checked-body rows of `core-N.ksc` (functions, sparse prefix functions, tests and source keys) and compare those bytes.
- **Core port:** read `core-N.ksc` (and for warm, `warm-0.ksw` with `front-0.ksf`/`front-0.ksd`); encode its verified pre-Opt graphs as `graphs.rows` frames and compare those bytes.
- **Selection and allocation port:** read the graph run of `mir-I-N.ksm`; compare its `MIR2` input, allocation result and emitted fragment.
- **Linker port:** read `link-I.ksl` or `archive-I.ksl` and compare the executable with `product-0` of the capture.

The Zig replay commands above are the reference reader for each file.

## Shared captures of main

`seam_fixtures.py --main COMMIT SOURCE WORK [flags]` copies the capture of `SOURCE` by main's stored ReleaseFast install (the newest one `oracle.py --main COMMIT` published in its store, `oracle.STORE`) into the new directory `WORK`, with the same layout as above plus `inputs.json`, the key it was stored under. It never builds main: without a stored install it fails. On a miss it copies that install and `SOURCE`, checks both copies against the key, captures through `tools/heavy.sh test` (do not wrap the command in `heavy.sh`) and publishes; on a hit it copies the stored files, which takes the time of hashing the install, the host toolchain and the input. The store is `SEAM_STORE/COMMIT/KEY`, a private per-user directory beside the oracle's. The key is the digest of everything the capture reads: main's commit and tree; the install's store entry and bytes (`kova` and `kova-runtime`); the input's name and bytes (paths, types, executable bits, link targets); every option except `--main`; the pinned environment and host toolchain (`baseline.host_inputs`, as the oracle's); Python; and this harness's files. A changed input, flag, install, toolchain or harness therefore captures again rather than reusing a stale receipt; give a generated input the same directory name everywhere to share it. The only compiler is main's stored install, so a branch never writes its own output into the store.

`baseline.share` holds the store lock only to look up, publish, evict and copy, so a hit never waits for a capture. Concurrent misses of one key wait on that key's lock and the later ones copy the first publication; a killed capture publishes nothing, and the next caller captures again. Eviction keeps the 64 most recently used entries per commit and the 3 most recent commits, never a commit with a capture in progress (its shared lease), and never an entry being copied (the store lock). Read your copy in `WORK`, never the store.

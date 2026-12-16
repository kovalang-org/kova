# Compiler seam fixtures

`seam_fixtures.py KOVA SOURCE WORK` captures a build twice in fresh cache namespaces, at identical input spellings. It compares the command's status, streams and written files with the recorder off, then compares both captures. It removes each copied source tree before replay. Use a Zig-built host install with its `kova-runtime/std-prefix.image`. `--invalid` records a refused `check`; `--release` records release planning and its resolver; `--pack` records a build that links installed std fragments; `--link-refused` expects the system C link to refuse the build. `WORK` must be new. The harness sets `ZERO_AR_DATE=1`: without it Apple's linker hashes its input objects' modification times into a system-linked executable's UUID, so no two builds match. The recorder is `KOVA_INTERNAL_SEAM_FIXTURES=DIR`; the harness sets it together with the receipts it compares. To record by hand, also set `KOVA_INTERNAL_CORE_GRAPHS`: the core and warm recorders take their body keys from that receipt, and without it they write `core.failed` or `warm.failed` (`MissingKeys`) instead of `core-N.ksc` and `warm-0.ksw`. Captures are inputs of one compiler build: read them with the replay of the same build. The four-byte magic carries the format version, and each record and object carries a check keyed by its row type's name, which catches a renamed type but not a changed field.

## Checker and core

| Input | Rows in storage order | Zig consumer and comparison |
|---|---|---|
| `front-N.ksf` | Request (target, purpose, root selection, package visibility, selected std modules); C headers (logical path and existing `KCR` table); ordered source snapshots and parser rows, including pending bodies; incoming diagnostics; installed std pack forms | `kova --internal-replay-checker front-N.ksf front-N.ksd`: runs the checker, compares `front-N.tsv` (ordered diagnostics/edits) and its lane of `bodies.tsv` (coverage and body, type, occurrence, edge, fact, edit and demand streams). |
| `front-N.ksd` | File scope rows; ordered local signatures and type declarations, using the installed std prefix's slots for inherited references | Reader binds sources and table positions and supplies the decoded local signatures to body checking. Declaration collection still rebuilds its private indexes and AST-dependent default bindings. |
| `core-N.ksc` | Route/target/ABI inputs, snapshot and image roots; C tables; neutral checked image metadata; local layouts and sparse prefix layout changes; functions, sparse prefix functions, tests and source keys; installed std pack forms | `kova --internal-replay-core core-N.ksc`: binds the installed prefix (and packs, when the capture used them) and runs planning, checked-fact lowering, verification, optimisation and native emission without running the package checker. Compare the ordered `graphs.tsv` and verified pre-Opt `graphs.rows`. |

The body lookup key is the existing checked-body key: logical package and file, half-open source byte span, role (including nested origin), and ordinary, template, or concrete type arguments. Do not match body rows by mangled symbol or the function slot alone. Slice order is significant. Function/type slots are joins into the recorded prefix-plus-local row spaces; occurrence, binding and node references are local to their recorded owners. These are not runtime addresses or names that survive a declaration reordering.

### Reading in another implementation

The schemas are the explicit row types in `src/driver/front_fixture.zig` and `src/driver/core_fixture.zig`, each file's sections declared in storage order as its `wire.Format`. [`fixture-schema.txt`](fixture-schema.txt) is printed from those types for a reader or writer in another implementation: each `KSF`, `KSD`, `KSC`, `KSW`, `KSL` and `KSX` file's sections, and each type's fields in order with their encoded width, presence bytes, union tags and enum values, object ordinals and external references, and the check key of every row and object type. `zig build fixture-schema` rewrites it; `python3 tools/test.py fast` fails its `fixture-schema` check when it differs from the types, after an edit to the printer, the codec or a file of a type it lists. Read the four-byte magic (`KSF`, `KSD`, `KSC` plus byte `3` for the checker/core formats), a counted `u32` object-offset directory (the length is in bytes), a counted object-byte region, then the counted row sections in the order above. The common codec is `src/checker/std_prefix_wire.zig`: little endian integers at their declared width rounded to a byte, one-byte presence bits, declared union/enum tags, and counted slices. Checked expression item runs use an object ordinal instead of an inline slice so separate constant reads retain the same run and its first-use ordering; the object is a `u32` count and that many expression references, and every empty run in a file is one object. A row section starts with its count and its exclusive row ends; each row starts with an eight-byte check. An object starts with its payload size and an eight-byte check, followed by the same field encoding. Addresses become object ordinals; bind external source and C prototype references through their file/table rows. Allocate object slots before filling fields so a long expression spine needs no recursion. The remaining shapes:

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

## System C link

A program with `import c`, `[c]` sources or libraries, or exports is not linked by kova's own linker: kova writes one relocatable object of its code and the system C driver links it with the runtime, the program's C and `std`'s C. The capture covers that route on the host's Linux (glibc); cross-Linux and macOS links are not recorded.

| Input | Reader | Output checked |
|---|---|---|
| `system-I.ksx` (`KSX` v1) | `kova --internal-replay-system INPUT DIR` | Writes `DIR/kova-code.o` from the recorded object request; compare it with `system-I.o`, the object the build wrote. Then writes each recorded link input to `DIR/object-N.o`, runs the recorded argv through this host's C driver with `DIR/program` as its output, and compares the driver's exit status and streams with the recorded ones (the replay fails on a difference). Compare `DIR/program` with the build's executable. |

`KSX` uses the same framing as the front/core input; `fixture-schema.txt` gives its row types. Its sections, in order:

1. Request (one row): target, sanitizer, checking heap, entry kind (program or tests).
2. One run: the laid fragments the object writer took, as a count and fragments in image-wire format (as in `KSL`).
3. The C namespace's renames as the object writer reads them, `{name, alias}` sorted by name: after the runtime's own names were taken out of it.
4. Link inputs `{role, bytes}`, in argv order: the runtime object, then the program's C objects (a `[c]` source by package, `name@version` or empty for the package built, and path; a `c.h` side file by its header as messages name it), then `std`'s C, one object per module by its directory under `std/`. The bytes are the objects as linked: neither cache nor install paths are recorded, and the roles match the objects `duplicates` checks, so its symbol tables can be rebuilt from the bytes.
5. The driver's argv: a literal word, or the output, kova's object, or link input N. A word after the driver's own that names a path no role covers refuses the capture (`system.failed`).
6. The driver's result: exit code (absent if it did not exit), stdout and stderr, each argv path in them replaced by `<output>`, `<kova>` or `<object N>`.

System libraries (`-lz`, `-lm`) and the driver itself are the host's: the replay assumes the same C toolchain, libraries and `LIBRARY_PATH`. With `--link-refused` the build must fail at the link (a library the linker can't find); the replay must fail the same way, and the command's own diagnostic is compared with the recorder off. The diagnostics kova renders around this link (`runtimeClash`, `duplicates`, `linkFailed`) read the checked C tables and package rows; they are not replayed here.

## Warm and release

`--warm` builds a program twice in each image form's necessary order: a hosted run primes the summary and fragment stores; a second hosted run must hit both without reconstructing a body. A written build then sees the same summaries but no usable fragments. The harness requires zero new summaries in both warm runs, actual fragment writes in the second form, and reconstruction events, and compares the written executable to a cold build.

For the warm replay pass `core-0.ksc warm-0.ksw front-0.ksf front-0.ksd` to `--internal-replay-core`. `KSW` v3 carries logically keyed body sources, ordered resolved calls and interleaved recipe requests, followed by the completed local types, interning rows and C-function type/entry slots. The reader resolves declarations and builds private indexes, not bodies. It supplies the recorded summary to the planner; on demand it uses the usual private body materializer and verifies the recorded call tape. The replay has no package body/fragment store to publish into. The warm control is for non-generic program summaries, not independent installed-pack replay.

For release, use `--release --out-of-line PACKAGE::FUNCTION` on a program with one other splicable callee. `graphs.tsv` must show a retained and an out-of-line variant plus a resolver query and splice admission. The checked input carries the optimisation and out-of-line settings; replay re-runs the real demand stack, preserving its per-pass rows, resolver and budget order. The option is not a mutation of the recorded resolver results.

`--release --budget` instead requires a caller whose hot splices run out of the per-caller growth budget: `graphs.tsv` must show both an admitted splice and a `budget` refusal. A loop that calls one mid-sized (large, not small) callee from about sixty sites is enough.

## Packed std fragments

A development `build` for the host links each std function it can from the install's packs (`kova-runtime/std-written.pack`, and `std-hosted.pack` for a hosted image) instead of checking and emitting it. Packs are not used for release builds, `check`, other targets, or packages with C sources, libraries, `import c` or their own marks. `--pack` captures that route: the harness drops `KOVA_INTERNAL_NO_STD_PACK` and requires a `packed` event in `graphs.tsv`, because a missing or mismatched pack falls back to source without a word.

A pack is an install input like the std prefix image, so the fixtures name it and do not copy it. The last section of `KSF` and of `KSC` is one `std_pack.Opened` row: the forms the build opened (`none`, `written`, or `both`). A section added at the end needs no new magic: readers find sections by position and skip those after the ones they read. This matters because a function is linked only when every open form has it. The replays open the same forms from the replaying install and fail with `MissingStdPack` if they are absent. A linked function's checked row carries `pack_flags` and a boundary-only body, and core emits nothing for it. Its fragment is the pack's: `fragments-I.kfr` ends with the packed run, after the bodies and constants. That run holds each packed name the image requested, in request order, then each name their imports reach that neither the constants nor an earlier packed fragment define, each copied from the pack (`Link` in `src/std_pack.zig`). An emission port reads that run from the same pack file and compares the whole ordered `KFR`. The written link fixture holds the packed fragments like any other.

## Coverage

`seam_corpus.py KOVA OUT` captures every row below with one install (`--list` names the rows, `--only NAME...` picks some). Each `pass` is a row that passed the harness on that host: two captures identical, recorder off and on identical, and the replay byte-equal at every seam the input reaches. The hosts are x86-64 Linux (glibc), arm64 Linux (Fedora, 4 KiB pages) and macOS on Apple silicon, each with a Debug install of the same compiler sources. `python3 tools/test.py fast` runs the `scalar` and `pack-hello` rows after a change to the fixture writers and readers, their codec, the std pack reader or `src/checked*.zig`; `--only seam-fixtures` runs them by hand.

| Row | Input | Seams reached | x86-64 Linux | arm64 Linux | macOS arm64 |
|---|---|---|---|---|---|
| `scalar` | `seam_smoke.kova`, a branch and a call | checker, core, MIR, fragments, written link | pass | pass | pass |
| `scalar-archive` | Same, install without runtime indexes (`--archive`) | same, and the archive walk | pass | pass | pass |
| `c-narrow-args` | `tests/cases/c-abi/c_narrow_args_program` (`import c`, `[c]` source, exports) | checker, core, MIR, fragments; on Linux the system link (object and executable) | pass | pass, before `KSX` | pass, no `KSX` |
| `c-narrow-args-release` | Same, `--release` | same | pass | not run | not run |
| `c-link` | `tools/selfhost/witnesses/c_link` (`[c]` source, `libs = ["z"]`, `std::checksum`'s C) | same | pass | not run | not run |
| `c-link-release` | Same, `--release` | same | pass | not run | not run |
| `c-link-absent` | `tools/selfhost/witnesses/c_link_absent`, a library the linker can't find (`--link-refused`) | checker, core, MIR, fragments; the system link's object and the driver's refusal | pass | not run | not run |
| `wide-header` | Calls to prototypes 1, 32,768 and 39,999 of a 40,000-prototype C header (`import c`) | checker, core (bound at their table positions), MIR, fragments; system link not yet replayed | pass | pass | pass |
| `modules` | `tests/cases/modules/package` (three modules) | all five | pass | pass | pass |
| `wide` | 32,768-operator wrapping expression with branch and `List` cleanup | all five | pass | pass | pass |
| `wide-invalid` | Same with a late unknown name (`--invalid`) | checker (refusal and edits) | pass | pass | pass |
| `scale-100k` | Generated 100k-line package (seed 964) | all five | pass | pass | pass |
| `warm` | Warm hosted hit, then written fragment miss (`--warm`) | checker hit without replay; core from `KSW`, MIR, fragments, link equal to cold | pass | pass | pass |
| `release-out-of-line` | Release retained and out-of-line variant (`--out-of-line`) | all five | pass | pass | pass |
| `release-budget` | Release growth budget exhausted (`--budget`) | all five | pass | pass | pass |
| `pack-hello` | `tests/cases/programs/hello` with the installed packs (`--pack`) | all five, packed run in `KFR` | pass | pass | pass |
| `pack-wordfreq` | `tests/cases/programs/wordfreq` (`--pack`) | all five, packed run in `KFR` | pass | pass | pass |
| `pack-100k` | The 100k-line package (`--pack`) | all five, packed run in `KFR` | pass | pass | pass |
| `score-*` | All 29 scoreboard packages, development build | all five (`math_fns` with an archive walk) | pass | pass | pass |

The written link is ELF on Linux and Mach-O on macOS, where the product's signature and UUID are compared too. The `--warm` row launches hosted images on each host, but the harness only uses them as controls and records no hosted image.

Not covered: the system C link on macOS, for another target, under a sanitizer or for a library, and the diagnostics kova renders around it; hosted images (`run`, and so the hosted pack form), test and library images, 16 KiB-page arm64 Linux (`--host linux-arm64-16k` runs it), and every graph of a large image at the MIR seam (two witnesses per image; the fragment seam compares all of them). The recorder's cost with it off was not measured. With it off, each stage checks one null pointer, while the MIR allocation hook (`mir_tape.observe`) and native emission (`Native.fragment`) check one per body.

## Where the fixtures come from

Regenerate them; keep none in git. A capture is an input of one compiler build: the row checks name types, not fields, and the readers bind the installed std prefix and packs by position. A committed copy would go stale with the next change to a checked type, and the full set is about 500 MB per host, two thirds of it the two 100k-line rows. A port takes them for its base commit, the first way that applies:

```sh
python3 tools/selfhost/seam_corpus.py --main MAIN_SHA OUT            # x86-64 Linux, compiler unchanged
python3 tools/selfhost/seam_corpus.py zig-out/bin/kova OUT           # a branch that changes the Zig compiler
python3 tools/selfhost/seam_corpus.py --host linux-arm64 OUT         # arm64 Linux
python3 tools/selfhost/seam_corpus.py --host macos OUT               # macOS arm64
```

- **The shared store** (`--main`, the default for a port that does not change the Zig compiler): each row is copied from the store described under "Shared captures of main", by main's stored ReleaseFast install, and captured there only on a miss, so all agents on this host share one capture per main commit, input and flags. `MAIN_SHA` is a main commit with a stored install (a commit directory in `oracle.STORE`); nothing is built. Add `--only NAME...` for the rows a port needs; for an input outside the corpus, use `seam_fixtures.py --main MAIN_SHA SOURCE WORK [flags]`.
- **Its own install** when the branch changes the fixture writers, a checked type or anything else the capture reads: a branch's output must never enter the shared store.
- **Another host** (`--host`) for arm64 and Mach-O fixtures, which have no shared store: it runs the second form there through `tools/remote_run.py` (it needs `KOVA_REMOTE_HOST`), with a Debug install of HEAD's commit built on that host (`--at REF` picks another), and streams the tree back into `OUT`.

`OUT/NAME/one/` holds a row's fixtures, `OUT/NAME/plain/product-*` its cold build's products, and `OUT/coverage.tsv` lists each row's result and the seams it reached. Capturing the whole set takes about 12 minutes on an x86-64 desktop and about 8 on an M4 Pro or in its arm64 Linux VM, plus the build; a store hit takes seconds. The files are host-independent data: a port can read another host's capture anywhere. Only the Zig replay commands need the capturing host's install, because they bind its prefix and packs.

## Using the fixtures from another implementation

A port of one stage reads the fixture of the seam before it and writes what the next seam reads, so it can be built and tested before its neighbours exist. A port's receipt is its output encoded in the next seam's neutral row format, compared byte for byte with what the Zig capture wrote. The digests in `bodies.tsv` and `graphs.tsv` hash Zig's in-memory layouts, so another implementation cannot reproduce them; every other field of those rows is neutral text (logical keys, ordinals, names, reasons and counts), and the neutral rows below stand in for the digests. Capture with this harness from the reference Zig install, then:

- **Checker port:** read `front-N.ksf` (sources, pending bodies, C tables, incoming diagnostics) and `front-N.ksd` (scopes, signatures, type declarations). Compare its diagnostics and edits with `front-N.tsv`. Encode the checked bodies it produces as the checked-body rows of `core-N.ksc` (functions, sparse prefix functions, tests and source keys) and compare those bytes.
- **Core port:** read `core-N.ksc` (and for warm, `warm-0.ksw` with `front-0.ksf`/`front-0.ksd`); encode its verified pre-Opt graphs as `graphs.rows` kind-0 frames and compare those bytes. Planning and optimisation compare the rows listed under [Neutral rows](#neutral-rows).
- **Selection and allocation port:** read the graph run of `mir-I-N.ksm`; compare its `MIR2` input, allocation result and emitted fragment.
- **Emission port:** compare its ordered fragments with all of `fragments-I.kfr`. For a `--pack` capture, append the packed run from the install's pack, as `Link` does.
- **Linker port:** read `link-I.ksl` or `archive-I.ksl` and compare the executable with `product-0` of the capture.
- **C integration port:** read `system-I.ksx`; write the object and compare it with `system-I.o`, then link it with the recorded inputs and compare the driver's result and the executable with `product-0`.

The Zig replay commands above are the reference reader for each file.

## Neutral rows

One recorder writes them: the core graph receipt (`src/core/graph_receipt.zig`), whose `graphs.tsv` rows the seam harness captures with `graphs.rows` beside them (`KOVA_INTERNAL_CORE_GRAPH_ROWS`; format: [Comparing core graphs](../core_graphs.md), `CGI3`). A row is joined by its lane and receipt ordinal, never by a symbol or an address. A TSV field that is neutral is compared as text; a digest is compared through the `graphs.rows` frame at the same lane and ordinal. Each row's fields are in the writer's own call; the TSV row kind names it.

| Boundary | Rows | Packet input |
|---|---|---|
| Graphs after each optimiser pass | `graph` rows in tape order: `translated` and `transport` when lane transport rewrites a body, `pre-opt` (kind-0 frame: graph and index), each enabled pass, a kept `leading-guard` variant and the late `unroll` stage (kind-1 frames). A pass's input is the same body and variant's previous frame; an `unchanged` or `skipped` stage has an empty part, and its graph is that input. | rebuild/simplify and every later pass |
| Plan | lane header (frame: optimiser configuration), `plan-constant`, `root`, `entry`, `edge`, `closure`, `import`, `export`, `callback`, `outline`, `recipe`, `key-recipe`, `clone-recipe`, `display-recipe`, `visit-recipe`, `cleanup-recipe`, `task-recipe`, `witness-recipe`, `witness-method`, `binding`, `witness-slots`, and the first `gap` of a refused plan. Rows ending in a digest have a kind-2 frame with its value. | plan entries and image demands |
| Resolver, variants and splices (release) | All neutral text, in demand order: `resolve` (caller entry, callee, whether one call splices it), `resolved` (caller, callee, variant number or `null`), `variant` (body name, `whole`, `leading-guard`, `declined`, `out-of-line` or `operator`, variant number, then callee, instructions, blocks, and the variant store's units, bytes, called-once units and cap flag), `inline-admission` (caller, block and instruction, callee, variant, reason, price), `copy-declined`, `copy-created`, `copy-reused` (specialised copies), `optimizer-declined`, `held`, `held-emitted`, `held-dropped`, `packed`, `fragment-hit`. Variant numbers count kept variants in the order they were kept. Admission reasons: `candidate` (no splicable variant), `arguments`, `placement` (with the price in instructions, or class, block rank and growth when sites are ranked), `admitted` and `budget` (with the price and the caller's budget after the claim, in the same units). | inline and variants; pass orchestration |
| Summary store and containment (checker) | In `bodies.tsv` (version 3), after the lane's events: `world  LANE  KIND`, then `cache  LANE  SEQ  KEY  STEP  OUTCOME` rows in decision order: `lookup`, `record`, `publish` and `contain:PHASE` with their outcomes, keyed by the checked-body key (an instance's with its type arguments). Full list: [Checked-body receipts](../checked_bodies.md) "Version 3". The checker replay drops these rows: it has no store. Capture cold, then `--warm` (exact world, hits); an edited package (carried world) is a capture of the `--warm` input after a body edit. | world and body cache admission |
| Archive pulls and placement (written link) | `placement-I.tsv` beside `link-I.ksl`, all text: `bind` (ordinal, generated, direct and archive input counts, objects bound) and its `pull` rows (object number, archive ordinal, member index key) for every binding of the link, the runtime reduction's included; then for the final binding `layout`, `segment`, `class` (range and writer reserve), `boundary`, `tls`, `import` (hex scope and spelling), `array`, `section` (object, section, class or `dead`, offset in its segment, size, file-backed size, merged strings) and each live section's `fixup` rows (object, fixup, offset in the segment, kind, bound value, file binding, addend). Numbers are hex except ordinals, counts, kinds and addends. A store hit on the runtime closure skips the reduction's binding: capture in fresh caches, `--archive` for the walk. | archive binding and section placement |

## Shared captures of main

`seam_fixtures.py --main COMMIT SOURCE WORK [flags]` copies the capture of `SOURCE` by main's stored ReleaseFast install (the newest one `oracle.py --main COMMIT` published in its store, `oracle.STORE`) into the new directory `WORK`, with the same layout as above plus `inputs.json`, the key it was stored under. It never builds main: without a stored install it fails. On a miss it copies that install and `SOURCE`, checks both copies against the key, captures through `tools/heavy.sh test` (do not wrap the command in `heavy.sh`) and publishes; on a hit it copies the stored files, which takes the time of hashing the install, the host toolchain and the input. The store is `SEAM_STORE/COMMIT/KEY`, a private per-user directory beside the oracle's. The key is the digest of everything the capture reads: main's commit and tree; the install's store entry and bytes (`kova` and `kova-runtime`); the input's name and bytes (paths, types, executable bits, link targets); every option except `--main`; the pinned environment and host toolchain (`baseline.host_inputs`, as the oracle's); Python; and this harness's files. A changed input, flag, install, toolchain or harness therefore captures again rather than reusing a stale receipt; give a generated input the same directory name everywhere to share it. The only compiler is main's stored install, so a branch never writes its own output into the store.

`baseline.share` holds the store lock only to look up, publish, evict and copy, so a hit never waits for a capture. Concurrent misses of one key wait on that key's lock and the later ones copy the first publication; a killed capture publishes nothing, and the next caller captures again. Eviction keeps the 64 most recently used entries per commit and the 3 most recent commits, never a commit with a capture in progress (its shared lease), and never an entry being copied (the store lock). Read your copy in `WORK`, never the store.

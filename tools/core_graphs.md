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

## Replaying graph and index rows

Set `KOVA_INTERNAL_CORE_GRAPH_ROWS` alongside `KOVA_INTERNAL_CORE_GRAPHS` to a second new file. The optional `CGI3` fixture holds the receipt's neutral rows: what each digest in the TSV stands for, in a form another implementation can write byte for byte. It does not request a second verifier run. Use a cold build; the recorder never fills a cache or pack omission.

After the four bytes `CGI3` come frames, then a zero word. Each frame is little-endian `u32` words: the size of the rest of the frame, the lane, the receipt ordinal, the kind, the size of the part, then the part and, for kind 0 only, the index rows. The lane and ordinal join the frame to its TSV row; the lane header's frame has ordinal `0xffffffff`. Frames follow the TSV's row order.

| Kind | TSV row | Part |
|---|---|---|
| 0 | `graph` at stage `pre-opt` | the graph rows and the verifier's inputs, then the index rows: the actual Zig definition/predecessor/RPO/rank/immediate-dominator/interval rows |
| 1 | `graph` at any later stage | the graph rows; empty for an `unchanged` or `skipped` stage, whose graph is the same body's previous frame's |
| 2 | the lane header, and every tape row whose last field is a digest | that digest's value |

Graph rows are the typed graph rows and payloads, source/effect sites and the prototype fields. Values use the same flat form: fields in declaration order, integers as one word (two for wider ones, low first), enums and union tags by ordinal, optionals and booleans as a word, slices counted, a link name as its scope and spelling. Type and file references are the slots and file rows of the checked image the build read, as in the graph rows. The verifier's inputs end a kind-0 part: whether this compiler applies the trace-line rule (development and `-Dverify-lowered` builds) and whether it verified the graph as a pass's output (transport); Plan's entry, import, callback, outline, closure and witness counts; the prototypes of the entries, imports and runtime functions the graph calls, each once, in first-call order; and the checked layout answers its array receipts read: each member step from a slot's stored type, and the array the last type holds. With them a frame is verified without the plan or the checked types.

The kind-2 rows are, with their values:

| Row | Value |
|---|---|
| lane header | the optimiser configuration |
| `plan-constant` | the constant's type and static data |
| `entry` | shape, handoff, coverage, whether it has a summary, result home, operator flag, calls and references |
| `binding` | the binding's ABI shape |
| `import`, `callback` | the C import shape; the callback prototype |
| `key-recipe` | the key type |
| `task-recipe` | arguments, result, error tag, publication (statement, saved bindings, slots) and frame bytes |
| `witness-recipe`, `witness-method` | the base tables; receiver, shape and receiver index (a method-less slot has no frame) |
| `witness-slots` | the slot names |
| `gap` | the gap's record and position |

Every other tape row (roots, edges, closures, exports, outlines, recipes, resolver queries and results, kept variants and their costs, splice admissions and budgets, copies, held fragments) is already all fields in the TSV and has no frame.

Before running the recipe, apply the repository-root `stash`, `CPATH` and `CC` settings in [Porting Kova's compiler](../compiler/PORTING.md) so the pilot finds and links `libkova_cread` and `libkstash`.

```sh
# From the repository root, with zig-out/bin/kova built and a fresh $out.
export KOVA_CACHE=0 LC_ALL=C SOURCE_DATE_EPOCH=1
KOVA_INTERNAL_CORE_GRAPHS="$out/zig.tsv" KOVA_INTERNAL_CORE_GRAPH_ROWS="$out/zig.cgi" \
  zig-out/bin/kova build --no-cache --release --out-dir="$out/program" bench/lox/kova
zig-out/bin/kova build --release --out-dir="$out/replay" compiler/pilots/core_graph_rows
"$out/replay/core_graph_rows" "$out/zig.cgi" "$out/kova.cgi"
python3 -B tools/core_graphs.py --rows-for "$out/zig.tsv" "$out/zig.cgi" "$out/kova.cgi"
```

The replay reads one body at a time, decodes into the reusable Kova owner, verifies it with the recorded inputs as the existing verifier does, and writes fresh graph and index rows. It stops at the first refused graph. The prototype encodings are written back as recorded. The replay passes frames of kinds 1 and 2 through unchanged. The comparator requires a frame for every graph row and lane header and names the body and stage, column family (graph, index or value), and byte of the first difference. This developer fixture is not a supported or untrusted-input format.

### Verdicts and malformed controls

`core_graph_rows verdicts FIXTURE` prints each kind-0 frame's verdict: `accepted`, or the first fault in the existing verifier's words (reason, pass, then the item receipt or the block and operation, with its source site). `core_graph_rows controls DIR FIXTURE...` writes one fixture per verifier rule into `DIR`: the first frame, in the order given, that has the operation the rule is about, with that rule broken. It skips frames with an array receipt, since only the recording answers their layouts. `kova --internal-verify-graph-rows FIXTURE` decodes each kind-0 frame into the existing compiler's graph and verifies it with the frame's inputs; a refusal stops it with the verifier's report, as a build would, and it skips frames with an array receipt. `tools/selfhost/graph_controls.py` runs both verifiers on each control and compares the verdicts:

```sh
mkdir "$out/controls"
"$out/replay/core_graph_rows" controls "$out/controls" "$out/zig.cgi"
python3 -B tools/selfhost/graph_controls.py zig-out/bin/kova "$out/replay/core_graph_rows" "$out"/controls/*.cgi
```

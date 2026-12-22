# Comparing core graphs

Set `KOVA_INTERNAL_CORE_GRAPHS` to a **new** file outside the build inputs and outputs. On normal command completion the compiler publishes a versioned TSV receipt. It does not request additional graphs or verification, override cache, pack, or optimizer decisions, or change how the command reports errors. It does not overwrite an existing file, and receipt I/O failure is silent; the caller must require a complete receipt. An interrupted compiler need not publish one.

```sh
KOVA_INTERNAL_CORE_GRAPHS=left.tsv kova build --no-cache --release path/to/package
KOVA_INTERNAL_CORE_GRAPHS=right.tsv other-install/bin/kova build --no-cache --release path/to/package
python3 tools/core_graphs.py left.tsv right.tsv
```

Use identical inputs, working directory and options. An empty receipt (`end` with zero lanes) means the command did not reach image planning, not that any graphs agreed. A refusal after planning records the first gap. A linked pack entry does not imply an empty graph or trigger another lowering.

A lane names the target, action, route, tier, source snapshot and code-generation options. Graph rows name a body by its hex-escaped package and file, half-open byte span, role and instantiation (`ordinary`, `template`, or `concrete` and the hex of its type arguments), with an explicit variant. Generated recipes without a source origin use their own scope and recipe name, not an invented byte span. Graph-local IDs and image-local binding ordinals refer to their ordered rows, not to live addresses. A graph row carries separate 128-bit BLAKE3 prefixes for lanes, operations (including operand order), blocks and terminators, slots and their bounds, source/effect sites, constants, and ABI shapes. Integers and lengths are unsigned little-endian 64-bit words (signed values are sign-extended); enum and union tags are counted names except for ordinal IDs. Slices are counted and encoded in order, not hashed as pointer-bearing structs.

`pre-opt` is the verified input to the pass pipeline. If lane transport rewrites the graph, `translated` and `transport` show that boundary too. An enabled pipeline pass records its output even when unchanged or skipped by its own applicability check. Stages are observed in place: verification runs at the compiler's ordinary sites, including builds that verify only the last edited pass. Leading guards and late native unrolling have their own stages at the sites that produce them.

The ordered tape records roots and call edges, image entries, constants and recipes, resolution and splice decisions, variant retention, and late reservation and reuse. It is not sorted. The comparator names the first differing field at each matched body and stage, missing rows, and the first tape difference in each image. It exits 0 for equal complete receipts, 1 for differences, or 2 for unusable input.

## Replaying graph and index rows

Set `KOVA_INTERNAL_CORE_GRAPH_ROWS` alongside `KOVA_INTERNAL_CORE_GRAPHS` to a second new file. The optional `CGI3` fixture holds the receipt's neutral rows: what each digest in the TSV stands for, in a form another implementation can write byte for byte. It does not request a second verifier run. Use a cold build; the recorder never fills a cache or pack omission.

After the four bytes `CGI3` come frames, then a zero word. Each frame is little-endian `u32` words: the size of the rest of the frame, the lane, the receipt ordinal, the kind, the size of the part, then the part and, for kind 0 only, the index rows. The lane and ordinal join the frame to its TSV row; the lane header's frame has ordinal `0xffffffff`. Frames follow the TSV's row order.

| Kind | TSV row | Part |
|---|---|---|
| 0 | `graph` at stage `pre-opt` | the graph rows and the verifier's inputs, then the index rows: the definition/predecessor/RPO/rank/immediate-dominator/interval rows |
| 1 | `graph` at any later stage | the graph rows; empty for an `unchanged` or `skipped` stage, whose graph is the same body's previous frame's |
| 2 | the lane header, and every tape row whose last field is a digest | that digest's value |

Graph rows are the typed graph rows and payloads, source/effect sites and the prototype fields. Values use the same flat form: fields in declaration order, integers as one word (two for wider ones, low first), enums and union tags by ordinal, optionals and booleans as a word, slices counted, a link name as its scope and spelling. Type and file references are the slots and file rows of the checked image the build read, as in the graph rows. The verifier's inputs end a kind-0 part: whether this compiler applies the trace-line rule (development and `-Dverify-lowered` builds) and whether it verified the graph as a pass's output (transport); Plan's entry, import, callback, outline, closure and witness counts; the prototypes of the entries, imports and runtime functions the graph calls, each once, in first-call order; and the checked layout answers its array receipts read: each member step from a slot's stored type, and the array the last type holds. With them a frame is verified without the plan or the checked types.

The kind-2 rows are, with their values:

| Row | Value |
|---|---|
| lane header | the optimiser configuration |
| `plan-constant` | the constant's type and static data |
| `entry` | shape, handoff, coverage, result home, operator flag, calls and references |
| `binding` | the binding's ABI shape |
| `import`, `callback` | the C import shape; the callback prototype |
| `key-recipe` | the key type |
| `task-recipe` | arguments, result, error tag, publication (statement, saved bindings, slots) and frame bytes |
| `witness-recipe`, `witness-method` | the base tables; receiver, shape and receiver index (a method-less slot has no frame) |
| `witness-slots` | the slot names |
| `gap` | the gap's record and position |

Every other tape row (roots, edges, closures, exports, outlines, recipes, resolver queries and results, kept variants and their costs, splice admissions and budgets, copies, held fragments) is already all fields in the TSV and has no frame.

`python3 tools/core_graphs.py --rows-for LEFT.tsv LEFT.cgi RIGHT.cgi` compares two recordings of one TSV receipt. It requires a frame for every graph row and lane header and names the body and stage, column family (graph, index or value), and byte of the first difference. This developer fixture is not a supported or untrusted-input format.

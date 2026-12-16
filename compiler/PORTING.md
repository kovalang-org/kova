# Porting Kova's compiler

The lexer, syntax tree, parser, document printer and formatter mirror the Zig front end at `666185402`, with the omissions below. This package builds the `kova_format` command, not the full compiler. It uses the repository's [licence](../LICENSE).

From the repository root:

```sh
zig build
# Use the native archive: linux-x86_64, linux-arm64 or macos-arm64.
stash=$PWD/vendor/kstash/linux-x86_64
export CPATH="$PWD/zig-out/include:$stash${CPATH:+:$CPATH}"
export CC="cc -L$PWD/zig-out/lib -L$stash"
zig-out/bin/kova build compiler/
zig-out/bin/kova build --release compiler/
zig-out/bin/kova test compiler/
```

Run `compiler/kova-out/dev/kova_format <source>` to write formatted bytes to stdout without changing the file. Use `--std` before the source path for standard-library syntax.

The changes since `8847a3f42` are:

- `cfabaf34b`: `can_index` ignores `debug_print` sites for std, but not for an ordinary package. The producer of the checked std image is outside this package.
- `07a955a6c`: `c_names` appends source spans rather than storing borrowed strings. It uses the same code token walk, including interpolation and repeated names in encounter order.
- `ce906237c`: a deferred parse takes ownership of the index's digests. Like the tree's spelling spans, digests refer to the unchanged parsed source; the tree does not retain a copy of it. The formatter guard ignores digest metadata. The digest payload in the span-index encoding is not ported.
- `d29076c0d`: the in-memory span entry can distinguish an omitted identifier list from an empty one. The package cache that sets the flag and the decoder that rejects such an entry when identifiers are required are not ported.

There are no changes to Zig's parser subjects or its document printer in that range.

## Zig shape → Kova shape

- Lexer `[]const u8` text → byte-indexed `String`; borrowed result fields (`StringLayout.indent`, `LayoutError.indent`, float suffixes) and borrowed-or-new text returns own their bytes.
- Lexer `Allocator` + fallible `ArrayList` and arena slices → owned `List`/`String`, no allocator arguments or allocation-only error unions. Token and segment offsets keep their Zig widths.
- Lexer snake_case tags, enum payloads and anonymous enum kinds → capitalized named-field variants and named `ForeignStringKind`/`LayoutErrorKind`; enums and records compared with `==` implement `std::Equality`. `isReserved` attaches to `Tag` as `is_reserved`.
- Lexer `StaticStringMap` built from `reserved_words` → string `match` plus the public `RESERVED_WORDS` array; Kova has no compile-time map builder.
- Lexer value-returning `if`/`switch`/`for` → statement arms and branch-assigned bindings; `lex` lifts the two-byte operator switch into `two_char_tag`, `parse_float` lifts `Part.digits` into a file-level function, and checked matches unpack `LayoutOrError` before using its payload.
- Lexer constant arrays of `{ name, ns }` → a `span_units()` array literal and a local table in `span_fix`; records containing `String` cannot be constants.
- Lexer 128-bit span arithmetic → checked `u64` arithmetic with a reduced fraction in `span_fix` (overflow rejects the fix); `span_text` takes `i64`, the signed nanosecond range used by the front end.
- Lexer overflow and saturation intrinsics → `math::checked_*`, wrapping operators, and explicit saturating depth decrement.
- Lexer scans for raw and foreign strings only on a candidate prefix byte, avoiding the release cost of returning empty scanner records for ordinary tokens.
- After lexing a raw string token, its opening width and token span give the closing fence without rescanning the body. The formatter keeps the original span if it does not shorten the fence.
- The lexer looks ahead for operator bytes only in the punctuation path, and only checks a third byte for a possible three-byte operator. An ASCII letter test folds case before checking a single range.
- Raw-string body and fence-width scans test the current byte before slicing the input and checking a closing fence; width zero keeps the original empty-fence path.
- Lexer `std.mem` byte searches and whitespace sets → `String`/slice APIs plus local `index_byte`, `index_of_none` and `indent_width`; handle empty prefixes before `String.starts_with`.
- Lexer Zig radix/UTF-8 helpers → local `char_to_digit`, `parse_unsigned` and `utf8_width`; validate scalars before `utf8::push`, which replaces invalid input instead of returning an error.
- Lexer `ValueScan`'s optional mutable pointer and undefined scratch array → mandatory `mut ValueScan`, a zero-filled array, and scratch scan with recording disabled in the token scanner. `max_strays` becomes the top-level `MAX_STRAYS` because Kova constants are top-level only.
- Lexer `valueEnd`/`scanString` mutual recursion with a fresh thread stack → the same scan/resume states on a `List<ValueFrame>`, with a shared string-text pass. Kova has no stack query or synchronous fresh-stack call; plain recursion overflows on 100,000 nested interpolations at an 8 MiB stack limit in both dev and release. The list keeps nesting bounded by memory.
- `checked.Type`: open `enum(u64)` → a one-`u64` struct with module constants; tag numbers and packed fields are unchanged.
- `Type.fromName`: comptime tag reflection and `StaticStringMap` → literal string match; integer and signed classification test contiguous tag ranges, and lane queries index tables by tag instead of parsing reflected tag names.
- `Type.maskOf`: Zig's stack formatting buffer → a Kova interpolated name for `from_name`.
- `Type` integer bounds: `i128` → sign and `u64` magnitude; Zig `target.zig`'s 64-bit pointer width is a local constant.
- `diag` allocator-backed records and slices → owned `String` and `List<T>` fields, transferring owners into `Source`, `Diagnostic` and `Piece`; no allocator arguments or allocation error unions.
- `diag.Source.LineCol` and `Diagnostic.verify_edit`'s inline enum → module-level `LineCol` and `VerifyEdit`.
- `diag.List` → `DiagnosticList` (`List` is built in); `List.print` → interpolation at each call; `List.quote` and `quoteParts` → free functions without the allocator receiver.
- `Diagnostic.line_text` stored view → source slot and line number; `render` borrows the line from the matching original `Source` in a caller-supplied slice, without cloning long lines per error. `render_one` receives the line as a separate view.
- Zig I/O writers and `Article` formatting → a writable `String` sink and `std::Format`; callers can send the completed text to stderr.
- Zig context-argument sort predicates → attached `before` predicates passed to Kova's stable `sort_by` (`Diagnostic.less_than` is rejected as an operator name).
- `applyEdit` and `editedFrom` shallow-copy and sort pieces → sort `(start, index)` keys, so owned `Piece` text isn't cloned.
- Zig assertions and `unreachable` in `Type` and edit helpers → explicit Kova panics on invalid inputs.
- `dropHidden`'s slice compaction → in-place list swaps and truncation, tracking the hiding diagnostic by index instead of storing a borrowed file name.
- `ends`'s pair of slices → byte indices into the original string; `quote` returns an owned string even when nothing is cut.
- `pad` checks the UTF-8 decoder's replacement case for invalid bytes to keep Zig's one space per invalid byte; `article` uses local ASCII byte case helpers.

- AST arena pointers → typed append-only indices (`ExprRef`, `Ref<T>`) into `File.arena`; `Arena.add_expr`/`expr` and each `Store.add`/`get` keep shared identity without a stored view or recursive cleanup. Recovery writers use `->expr` and `->get`; readers borrow the completed arena.
- AST statement slices → `Stmts` runs in the arena. Operands, fields of literals, string pieces, branches, match arms and their patterns, and anonymous function parameters likewise use typed `Run<T>` spans into flat stores. Other slices use owned `List`s; `Pending.imports` owns its snapshot.
- Lexer tokens and comments already carry byte offsets. AST names, canonical type arguments, literal digits and decoded string pieces carry spans into the original source or its shared synthesized-text buffer. Diagnostic header rendering and the formatter guard resolve each span against its original source; the std index copies the names it retains.
- AST `Expr` uses an 80-byte stride on x86-64 with plain payloads (Zig uses 112 bytes). A recovered postfix `?` keeps diagnostic text in a separate arena store.
- AST nested and anonymous declarations → module-level named types (`ExprKind`, `ForHeader`, `PatternKind`, `Pending`, etc.); nested constants → module constants (`CHOICES`, `CHOOSE`). `CCallMark` becomes `CcallMark` for the type-name rule.
- AST tagged unions → capitalized, named-field variants (single record payloads use `value`); variants require explicit values for defaults. Reserved fields take a trailing `_`: `implements_`, `iterator_`, `extends_`, `indirect_`, `mut_`, `match_`. `Spec.fill` uses `u32` for Zig's `u21`.
- AST borrowed `Choice` payloads → `Choice` variants pointing to the original arena expression; `len`/`block`/`complete` read the selected node, and `strip_parens`/`whole_write` follow links by index.
- AST allocator-only errors and Zig format writers → ordinary returns and source-aware rendering into a `String` for `Param` and `FnHeader`.
- AST `BinOp`'s constant `EnumArray` and generated reverse indexes → matches with the same groups and lexer tags, checked by lexer round trips. `Syntax` stores `first` and optional `second` because it cannot store the Zig token slice as a view and an owning list would allocate per lookup; `from_token` takes a runtime group. `Mark.c_call` matches the three spellings instead of reflecting enum names.
- `BinOp.group` matches the operator directly, so token lookup and chain grouping don't build a `Syntax` record.
- AST byte helpers → local ASCII case tests/conversions and a delimiter scan for `has_word`; `without_type_constraints` returns an owned string even if nothing is stripped.
- AST `walk`/`children` reflection (`holds`, inline field and variant visits) → explicit `Walkable` implementations and exhaustive variant matches. Use `walk_list` for slice roots and unwrap optional roots at the call site. The public `Walkable` interface names `Walker` so other roots can schedule parts.
- AST `Walked(V)` → a stop/skip/descend result on the `Visitor` interface. All three statement hooks are required; return `Descend` for the ordinary traversal of an assignment, return or loop. A fallible visitor keeps its error in its own state.
- AST fresh-stack recursion → an explicit heap work list for expressions and statement blocks; descendant callbacks request `Walked.Descend` rather than recursing. Pattern expressions stay out of a containing walk.

- Parser Zig allocation errors → ordinary values and an explicit `Error.Syntax` for fallible syntax; use result tests where state must be restored before propagating an error.
- `Parser` borrowed source, tokens, diagnostics and skip spans → owned fields. The shared parse entry points lend and restore the source, token list and diagnostic list by swapping. Body-index entry points take the index owner. `pending_body` and `parse_local_alone` also lend the caller's AST arena; a deferred body is named by its `Ref<Pending>`.
- Parser persistent slices of names, types, parameters and expressions → span records, owned lists and the AST's typed arena indices. Optional output aliases `loop_has_break` and `spreads` are optional values, saved/restored by the enclosing parse; `attach_marks` takes a writable declaration slice and optional index.
- The parser's reserved-declaration preflight only looks ahead on top-level declaration candidates.
- Parser `collect_identifiers` thread-local flag → explicit token-based parse option retained on the parser; `scan_names` reads the receiver's own tokens so it need not borrow them separately across a writable receiver call.
- The name scan borrows identifier text only for qualified paths and possible lane names; lane spellings end in a digit.
- `Habits`'s reflected `EnumSet` → a one-byte bitset with explicit bits and a name match.
- Parser subject re-exports and local declarations → shared module namespace, attached methods and named result/parameter records (`ElseBody`, `TypeHead`, `AssignOp`, `MemberMark`, etc.). Local `lv.of` → `bitwise_level`; reserve distinct names for `python_raw_at` and `python_raw`, and for `is_spec_name` and `is_name`.
- Zig's anonymous `typedLiteral` call payload → the stripped call's `ExprRef`; the formatter matches `ExprKind.Call` in the existing arena instead of copying the payload.
- Borrow the variant name in `literal_after`: either caller still needs it when no literal follows. A range head only reads its second name, and `list_braces` only reads the diagnosed name.
- Subject-local literal lookup tables are named module constants; Rust arithmetic trait lookup uses parallel name and operator arrays instead of Zig's heterogeneous comptime map. `COPY_ADVICE` spells out the parentheses from `binaryRangeBound`.
- Expression parser `defer` and labelled blocks → outer save/restore methods and tested results for unary depth, postfix continuation edits, type arguments, indices, argument spreads, and aggregate and parenthesized literals. Recovery keeps Zig's distinction between state restored on every exit and depth decremented only after a closing token is read.
- Unary `-` folds its operand and builds its diagnostic in `finish_negation` after recursion, so a long unary prefix run reaches the unchanged nesting limit in development builds.
- The Zig compiler's 64 MiB command stack → the same recursive parser and 1,024-level syntax guard, with a joined I/O task (8 MiB stack) at every 32nd level of the five depth guards. Kova has no stack-size setting or query, a capability can't be a `Parser` field, and a joined CPU task can run inline on one CPU. So the parse entry points, `pending_body`, `replacement_stmt`, `format_checked` and every parser method on a path to a guard take `std::Io` last; the guard's reparse passes it on. The first 32 levels use the caller's stack: on Linux a development build needs a stack limit of about 1.5 MiB. That avoids starting a task on every invocation.
- Postfix continuation edits use a `PostfixContinuation` record across the suffix loop's exits. Cast repairs and redundant parentheses update diagnostic pieces in place; no borrowed copies of owned edits are retained.
- The bitwise chain moves its accumulated lists out of `Parser.chain` to extend them. Binary tag checks and mixed-operator fixes use explicit matches on arena nodes; `at_pair` takes the repeated token tag directly instead of looking up a comptime operator slice.
- Primary expression arms that need cleanup or large branches are private methods (`primary_paren`, `primary_ident`, `primary_qualified`, and the literal and foreign-token arms). The shared brace-item reader retains the same skip-to-close recovery for both list spellings. Calls and aggregate literals stage their operands and field initializers on reusable parser stacks; a failed read truncates only its own scratch run.
- Primary identifiers probe foreign calls, dotted paths and generic or braced forms only when following tokens can start them; a written `c` qualifier is already a source span.
- Generic and qualified names, negative floats, and repair snippets copy bytes only when an owned spelling is needed; `go_make` computes the slice's zero spelling while the owned `TypeNode` is in scope instead of retaining a pointer to its item.
- Expression fixes using Zig trim sets or byte substitutions use byte scans and `String` operations. Leading-zero diagnostics reuse `lexer::parse_int` with `0o` for the C reading and decimal `u64.parse` without grouping underscores. C words use `Tag.is_reserved` rather than reflecting the token variant names.
- Expression helpers with no mutable work take read-only receivers; `bound_text`, `default_side` and `guard_words` are called with `.`, as is the loop repair `range_fix` that uses `bound_text`. `bad_int` retains the syntax result signature used by type reading, even when it only reports a diagnostic.

- Formatter repair helpers share the parser module; `range_bound_text` takes the arena that owns the expression, and `replacement_stmt` returns null on bad input rather than propagating an allocation-only error.
- `TypeNode` pointers → owned nodes behind `indirect` fields and in lists, with a `TypeReturn` variant instead of an `indirect` optional. The ternary repair's recursive branch likewise owns its child indirectly.
- Temporary type names carry spelling spans. A contiguous path reuses the source bytes; trivia and repairs use the synthesized buffer. A bare type name needs no intermediate rendering.
- `takeParens`'s borrowed result slice → a half-open token index pair so callers can report while reading the tokens. The loop fix's `i128` literal helper uses `checked::IntBound` (sign and `u64` magnitude).
- Statements and loops: Zig `defer` restores parser modes, depth and scope → scoped parser calls save an error result, restore state, then forward the error or the value. `Into` owners are lent with `mem::replace`.
- Statements: Zig's shallow `Parser`/`InlineArm` copies → a recoverable-arm cursor and metadata checkpoint, staged trial statements and in-place removal of rejected diagnostics/metadata. The last bitwise chain is lent, not cloned; the enclosing loop's break flag and call's spread list stay shared, as in Zig. Rejected arena nodes remain unreachable.
- Statements: `unwrapBlock` assumes a closing-brace byte; `unwrap_block` emits advice without an edit when the missing `}` leaves the close at EOF.
- Statements: optional list pointers in Go header recovery → a writable list argument and explicit Go-header flag; the enclosing statement owns its local and the branch points to a copy indexed in `Arena.locals`.
- Statements and loops: Zig arena statement slices → a temporary owned list for the outer block, committed as an arena run. `for let` prepends its synthetic declaration and null test before that commit, without cloning the written statements.
- Statements: pattern and bound pointers → arena lookups on `ExprRef`; `unwrapped_name` takes the arena and copies only a recognized binding's name. `let_match_pattern_text` lends the spelling directly from the parser source.
- Loop repairs: byte-set trimming, position-based searches and Zig edit-piece slices → byte-set scans on views, searches on suffixes with rebased offsets, and owned piece lists. Integer literals compare by `IntBound`, normalizing negative zero for the signed comparisons.
- Statements: ASCII uppercase byte classification → an `'A'`–`'Z'` test; Zig's labeled value blocks and catches → typed branch bindings, scoped helpers and explicit syntax-result tests.
- `std_index.indexFile`: a fallible duck-typed walk → the existing `ast::Visitor` and its `Descend` result. The visitor collects handles so it does not need to store a source view; the indexer resolves and filters them afterward and keeps owned names.
- `parser/names.zig` math name-pair table → a fixed array of two-string rows; `eqlLoose` is local to `math_names.kova`, with byte lowercasing since `ascii.lower` takes a whole string.

- Declaration visibility's Zig `inline else` → exhaustive variant arms; `habitName` matches the three diagnosed spellings instead of converting names through enum reflection.
- Declaration, written-type and function `defer` scopes → scoped parsing helpers or saved results. Restore state before returning errors only where Zig defers restoration; parameter and Go result lists, parenthesized types and function types keep Zig's success-only cleanup.
- `TypeNode`'s shallow copies → temporary depth changes for diagnostic spelling and an owner swap for C pointer recovery; the single argument of `Ptr<T>` moves out of its list into the pointer's indirect item. Type binding order uses explicit enum cases instead of ordinal comparisons. The prefix parser names its raw-pointer and parenthesized branches as helpers.
- Declaration and type fixes' byte-set trims and ASCII case tests → byte scans and comparisons; dotted paths identify the first comment line by iteration rather than slice-pointer identity.
- Anonymous expression bodies store a one-statement arena run, and recovery records use that run's return expression and `Ref<Reported>`. Hoisted functions own their inherited parameters; exported parameter and deferred-body import snapshots copy the owned lists they retain.
- Read-only lookahead and fix helpers take `.` receivers even where the Zig signature takes a mutable parser pointer.
- `marks.zig`: the owned pending marks move into the declaration or enum key; `mem::replace` takes a list slot without moving out of a borrowed item. Mark argument skipping reuses the balanced close scan after consuming its opening token; the three `#c` arguments are checked explicitly, not by enum reflection.
- `strings.zig`: single-line quoted strings without escapes or interpolation keep a body span without decoding. The interpolated token is copied once so its text views survive a writable parser call. The nested parser lends and restores the source, diagnostics, arena, imports and accumulated facts; its independently lexed tokens are rebased by byte offset in place.
- `strings.zig`: the labeled backquote repair is an early-return helper; explicit scans replace byte searches, ASCII space-only trimming and UTF-8 lead-byte width checks where needed. UTF-8 validation preserves Zig's fallback rather than counting replacement characters; `u32.parse` keeps the Zig decimal overflow fallbacks.
- `marks.zig` and `concurrency.zig`: `defer` restoring a counter or header mode → a wrapper or a result check that restores state before returning an error. Concurrency repairs read statements and expression payloads through their arena spans and indices and retain binding spans across block reads.
- `recovery.zig`: borrowed slices selected by a resizable local or held in optional array slots → byte indices or optional tokens; the constant-name fix tests the original spelling instead of comparing string pointers. `guard_at` names the shared selection between whole-value and inner-expression advice.
- `recovery.zig`: a ternary repair consumes its owned branch tree as it writes, preserving nested `if` and the iterative `else if` chain. Token-only lookahead in concurrency and recovery takes a read-only receiver.

- Document and command child slices → offset/count runs in an owned flat document store; source text/comments are byte spans, and fenced metadata stays in its own store.
- The formatter emits ordinary tokens as source spans without entering string layout, and uses the already-read token offset to collect its leading comments.
- Formatter documents store single-byte punctuation and spaces inline (including `IfBreak` punctuation), other synthesized text as spans in a per-part byte buffer, and fenced metadata by `u32` index; plain document nodes have no per-node cleanup.
- `doc.Printer` writes into `List<u8>` for in-place trailing-space trimming. The checked formatter compares a byte view and only copies it on a rewrite. The ordinary collection allocator replaces `arena_backing.zig` and recoverable allocation errors.
- The document arena clears between top-level parts. A format workspace keeps document buffers, reusable staging lists and printer stacks between files; member, match, argument, parenthesis, method-chain and operator lists come from and return to the staging pool.
- The printer keeps the active fitting run in local indices and saves only runs with unvisited siblings on the scratch stack. Printing updates both coordinates of its current run through one writable view.
- Formatter arena allocations → owned `String`/`List` state and `FormatError.Mismatch`; the checked result owns the changed source and tree. The parser and formatter lend the same lexer buffer in turn; the formatter walks past newline tokens instead of building a filtered copy.
- Formatter duck-typed item writers → typed slices and callbacks; nested argument lists select children by expression kind. The API sink is `SurfaceSink`; declaration metadata uses explicit variant matches.
- Type grouping tracks saved owning builders in a list instead of keeping writable pointers to them. Function-type parameters in the formatter use subspans of the canonical type spelling.
- A type spelling that is exactly the next identifier token is emitted directly into the caller's document list, without a grouping builder.
- Formatter expression pointers → AST handles; postfix, argument, operator/parenthesis and nested `if` block continuations use heap work lists in place of Zig’s fresh-stack recursion. A run of prefix unary operators appends its tokens in order before formatting its operand.
- The formatter guard compares fields explicitly instead of reflecting them, and uses arena-relative expression and statement work items. It ignores the same offset fields and source indexes, and preserves the parser’s `nesting` exception.
- A repeated run can clear and reuse lexing, source line and spelling buffers, and the parser's scratch and AST arena lists after each file. The tree's handles and spellings are valid only until their arena and source buffers are reused.
- The single-file CLI scans the input for declared habit names before parsing, as the Zig driver does across its inputs; it shares the initial lexing with the formatter guard.

### Target facts, instruction fields and fixups

- Zig target reflection and bitsets → ordered target constants and typed platform words. Target names used for builds are exact; filename diagnostics accept the same aliases and share their snake-case conversion with the front end.
- Zig encoder allocators and sub-byte operands → one reusable `List<u8>` per encoder, typed register banks and operation enums, with explicit masks, shifts and little-endian stores. The operand and clobber checks are explicit; no byte stream depends on Kova's memory layout.
- Zig's open relocation kind and `i128` expressions → an opaque `u16` image tag decoded by the selected ISA, typed bindings, and a signed high limb plus an unsigned low limb. Range checks precede writes; only modulo words and no-check fields keep low bits intentionally. The local A64 branch patch still rounds to word units; external branches reject misalignment.
- The package tests use the Zig instruction vectors and recorded relocation bytes, including unchanged bytes on refusal. From the repository root, with the pinned Zig and a built `zig-out/bin/kova`, refresh the relocation vectors with:

  ```sh
  (
    set -e
    scratch=$(mktemp -d)
    trap 'rm -r -- "$scratch"' EXIT
    ln -s "$PWD/src" "$scratch/src"
    cp tools/selfhost/record_target_vectors.zig "$scratch/"
    (cd "$scratch" && zig run record_target_vectors.zig) > "$scratch/relocation_vectors.test.kova"
    cp "$scratch/relocation_vectors.test.kova" compiler/src/abi/
    zig-out/bin/kova check compiler/
  )
  ```

  The recorder prints the supplemental instruction bytes, patch results and logical-immediate digest on stderr. No Kova MIR or image placement code calls these encoders yet.

## Core graph: Zig shape → Kova shape

- `ArrayList` rows and arena slices → `core::Graph` owns writable rows; the body workspace owns one separate `core::Payloads`. Short operands stay inline; calls, checks, panics, static data, sites and variable-length runs live in the append-only store. Rows keep typed IDs and runs, never views.
- **Rewrite rows, share payloads.** Give the pass separate input and output row owners and pass the same `Payloads` to both. For a rewrite that keeps IDs, start with the source lanes and block parameters, rebuild the block ranges, and bulk-append untouched instruction spans; append only the new call row and argument run for a changed call. End any payload views before appending; reacquire them from the same store for verification or emission. Consume or discard both graphs before resetting the store at the body boundary. Neither row owner borrows the other beyond the row copy.
- Reset clears or drops columns by size, including the initialized instruction prefix. Excluding headers and allocator overhead, each graph and index keeps at most 1 MiB of column reservations; the shared payload store keeps at most 1.25 MiB. There is no per-pass copy or private payload suffix to recycle.
- `Index.g` and pointers to definitions → index-owned dense arrays, `defining_inst(graph, value)` and borrowed predecessor runs. Input-depth DFS uses heap frames. Successor order is yes/no, success/failure, or stored switch targets including the default; predecessors are filled in block-ID and then successor order without deduplication. Reverse postorder and the dominator fixed point use that same edge order.
- `verify` builds the index and checks, in one ordered walk as the existing verifier does: index rows; item receipts in order (fault order is the receipt's one-based position, without a block); then per block each instruction and the terminator, with local shape, SSA and lane rules, guard proofs, access extents within item receipts, exact copy and fill ranges, the trace-line rule, binding ordinals and call shapes at their Zig positions. `Fault.describe` words a fault as the existing verifier does.
- **Inputs, not owners.** `VerifyInputs` holds what verification reads beyond the rows: the call shapes of Plan's entries, imports and runtime functions by ordinal (sparse: the counts bound ordinals without a shape), the call-site prototypes a call row's `prototype` names, the binding counts and the compiler's rules. Checked layouts are the `Layouts` interface: the two questions an array receipt's base walk asks. The graph-row fixture records both; the planner and the checked value types will supply them.
- `verify_local` is `verify` for a producer without Plan's bindings: calls, runtime calls, binding addresses and array layouts get only their local checks. Lowering moves to `verify` once Plan's bindings are ported.
- Receipt scratch (per-value item strides, walked projections, read-only inputs) lives in the index and is evicted with it; the read-only input scan allocates only when a descriptor receipt needs it.

## C declaration tables

- **Own at the seam.** The native `libkova_cread.a` borrows the request only for the call. A `std::Cleanup` owner frees the foreign result on every return. Copy its bytes once, then decode after that owner is gone.
- **Publish only on success.** Check the table (`KCR`) and optional receipt (`KCP`) within their own versioned bounds. Check counts before reserving rows and use a depth-limited worklist for nested types. Keep one table owner: callers borrow ordered rows and raw byte ranges, and expand relative paths only when needed. Checker usage, caching and C builds stay separate.
- **Use the reader's profile for cache keys.** For the lookup, call the [reader's `PROFILE` mode](../vendor/aro/README.md#c-header-reader) with the same target and environment as the `TRACE` read. A host target without an environment is not a native read. Key the profile fields in the order used by `src/c_header_cache.zig` alongside the other preprocessing inputs. Before publishing, require the actual `TRACE` profile to match the lookup profile and validate the include observations separately. On a mismatch, use the fresh table uncached; never publish it under the lookup key. No compiler-side CPU probe is needed.
- **Compare interpreted rows.** `python3 tools/test.py fast --only=c-table-parity` compares Zig and Kova re-encodings for a declaration header and a missing include. CI runs this with each host's native archive, not a cross-built fixture.

## C header reads and their cache

- **`c_build::Reader` reads through the cache.** The table is content addressed in `store::Blobs` (the port's own store; keys and records reach no output, so they are not Zig's bytes). A discovery record under the rooted key (profile, environment, names in the order asked, path) holds the table's key and the closure the reader traced; a second record under the digest of `c.h`'s bytes finds a read of another checkout, or of the same bytes under new stamps, once each local file proves its bytes, and is written back with the stamps found. A table is published only when the read had no C error, the trace's profile bytes equal the lookup's (`Table.profile_bytes`), every observed input has a digest, and the closure holds now. A record, a table blob of another version, one cut short or of another target is a miss: the header is read again.
- **One owner per record.** A decoded record (`Manifest`) owns its bytes; its observations name paths by span into them, as a table's receipt does into the table's wire (`Table.wire_bytes`). Stamps and digests come from `host.c` (`kova_host_stat`, `kova_host_open_read`): the receipt's kind numbering and 96-bit nanosecond times, BLAKE3 over the bytes with the stamp before and after equal.
- **The environment is an input, not a global.** `c_build::Inputs` holds `CPATH`, `C_INCLUDE_PATH`, `SOURCE_DATE_EPOCH` and `SDKROOT`; `Inputs.from_process` reads them. The system include directories are the host's three on Linux, `SDKROOT`'s on macOS, the bundle's beside `kova` for another Linux. Finding the macOS SDK without `SDKROOT` (`xcode-select`'s choice, else `xcrun`) is not ported.
- **The C input of a command (`read_headers`).** Headers are numbered by `checker::attach_headers`; a package's `c.h` is read with the names after `c::` of its units in unit order, its C errors become `c-header` diagnostics, and each file it includes that the package as a dependency doesn't hold, `c-left-out` at the quoted `#include` of it. Their source lines are the C file's, so they come back with the line (`Cdiagnostic`) for `diag::render_one`. `headerless` and `write_left_out` leave out a check's modules whose `c.h` needs another target's system headers. A module of std gets a row without a table: its declarations are std's own tables.
- **Receipt.** `compiler/tests/c_headers` compares tables of recorded builds byte for byte (cold miss, then warm hit), the cache's hits and misses with the existing compiler's `KOVA_TRACE_C_HEADER=1` over the same edits, and the C errors; see [its README](tests/c_headers/README.md). Side files, the C namespace, library headers, the object cache and the include trace of a C compile are not ported yet.

## Deferred scalar bodies

- The parser's deferred handle is read at the body check, not at declaration collection. The checker borrows resolved declaration rows and appends to the checked owner's unpublished suffix; the owner records the open job, so a second one cannot start before the first publishes or rolls back. A body whose check reports an error is published as the existing compiler publishes it: the whole tree, one error expression per body where a value failed (an operator over it is that expression too, and a `return` of it is left out), marked erred, without facts, and never lowered. Rollback is only for a job that is abandoned.
- Each walker (checking, fact sealing, lowering, row writing) has one frame enum on the shared `work::Work<T>` stack and one driver loop that stops at the base it started from: a block's statements, an expression with its hint, an operator's left/right turn, a statement waiting for its value. Children are pushed, never called; a finished expression's value goes to the frame below it. Fact sealing follows the existing fact builder's turns and fills its template columns, with every ID local to the body's packet; an occurrence names an evaluation, not an expression node. Cleanup points share action tails across exits rather than copying a scope's active owners per exit.
- Lowering advances a separate occurrence cursor, reads the binding and return boundaries, and runs each exit's point actions and tail through the selected cleanup bindings. It builds and structurally verifies the existing core graph, without running Plan or Opt. An absent or erred body does not start a graph. Inputs come from the recorded checker seams; see [the slice driver](tests/body_slice/README.md) for the scope and reproduction.
- **A call resolves its callee before its arguments.** The callee is the file's function of that name, its slot and signature an input of the body check (`checker::Callee`); an unknown name or a wrong argument count is reported without checking the arguments, as the existing compiler does. Each argument is then a turn of its own, checked against its parameter's type; the checked values wait on the workspace's argument stack (`work::Work`) and become the call's item run when the last one is in. A call published in an accepted body leaves its facts to the sealing port: the body is published without facts, and its checked row writes the fact packet as an opaque object, whose kind alone is compared.
- **A declared operator is a call its operands' types find.** Once both operands are checked, the binary and unary checks ask the file's declared operators (`checker::DeclaredOperator`, an input of the body check) before refusing a record operand: the left type and the right's (any number type, for one that scales) select the declaration, and `k * v` uses `v * k`, its call marked reversed with the operands in written order. A literal beside a record takes the number type its `*` or `/` scales by. A compound assignment to a record goes through the same lookup, without commuting, and the assignment names the operator's function. The operator-types, operator-scalar, operator-assignment and operator-recursion reports are the existing compiler's, in its order.
- **A pointer call is one frame over its values.** A dereference or a call of a function of `std::ptr` pushes one frame (`PendingPointer`) under the turns of the values it checks first, in the existing compiler's order (`ptr::read(p, x)` checks `x` first; `ptr::add` and `ptr::write` report the pointer before checking the value after it), and its rule reports once they are in. `std::ptr` is called by the name the file imports it as (`BodyInput.ptr_bound`). No parameter or local this slice takes is a raw pointer yet, so no value is one: each form reports, and one that would go on with a pointer leaves the slice. A fix's local is named and typed in place (`fresh_name`, `shows_type`), for the values this slice checks, not by the existing compiler's trial check of the fix.
- **A body reads the package's type table.** `BodyInput` is built once per check and carries the `checker::TypeStore` declaration collection left (`types`) beside the file's functions, callees, operators and the first function declared on each type's value (`value_fns`, Zig's `Table.value_fns`); each function's own span, name and signature are set before its check, so nothing is cloned per body. What a record's value is comes from the table, as in the existing compiler: `TypeStore.moves` (`Types.moves`: not plain data, or an interface), and held only for its drop (`held.zig`'s `heldOnly`, for the package's own records). The slice's own boundary sits on top (`BodyInput.ownership`): plain data that implements nothing, and of the moving records only those that implement `std::Cleanup` alone with no field, whose move errors' words it writes. A body check reads the table and makes no row. `TypeStore.replay` makes a recorded row as declaration collection made it, for the drivers that stand in for collection.
- **Receipts are the recorded row formats.** `seam::encode_function` writes a checked body as the checked image's function row, field by field with the recorded tags and widths, with objects numbered in first-reference order; `compare_row` compares it with the recorded row of the same body key, object references as a bijection between the two numberings. `core::compare_frame` writes a verified graph as its `graphs.rows` frame. A port packet extends the row writer for the statement and expression kinds it adds; it never compares by hash of an in-memory layout.

## Image planning

- **Discovery is a worklist over entries.** `core::Plan->program` requests `main`, then plans each requested entry in request order: its prototype from the checked signature, then a scan of its body that requests each direct callee as it meets it. Requesting appends an entry once (an index by function slot); a call counts once per site and records its (caller, callee) edge. The scan walks the checked tree in the existing compiler's field order on one frame stack (`ScanFrame`, `work::Work`), taking each occurrence of the body's facts as it reaches it, so the IDs a gap names are body-local.
- **Gaps don't stop discovery.** A gap is recorded with its function and occurrence and the entry marked uncovered; the image's receipt reports the first. A form this port doesn't plan stops planning with `PlanFault.Unported` instead, naming the form: an image it can't plan whole has no plan here, since every later entry's ordinal depends on what the stopped scan would have requested.
- **Layouts as planning asks them.** `ValueLayout` says how a value is held (nothing, one lane, an address, or a home of its size), for scalars, `String`, and plain records and arrays from their checked layouts; a value past the target's 32-bit displacements has none, which is a gap. Other values are `PlanForm.Layout` until their packets port them.
- **Receipt.** `Plan.tape` writes the receipt's plan rows (roots, entries, edges, bindings, or the first gap), each digest's value in its neutral frame form; see [the slice driver](tests/plan_slice/README.md).

## Checked image storage

- **The store holds a whole recorded image.** `seam::read_checked_image` reads every row and object of `core-N.ksc` into a `checked::Module`, and `CheckedImage.write` writes it back in the recorder's layout. Each recorded object (an expression, location, statement, variant arm, facts, template, lexical frame, `export fn` type, C record, C function type, C type, prototype, source or spec name) is one store row with an ID, so an object the recording names twice is one row; the writer numbers objects as the recorder does, in the order they are first named, all rows before any object. Every empty expression item run is one object. The core options and the C table sections are not checked rows and are kept as recorded bytes.
- **Refused before publication.** Each template is validated before it is published, and each overlay against its published template once every template is read; an overlay over a slot that was reserved but never published, such as one whose template was refused, is refused too (`FactError.Unpublished`). The file is refused whole on any malformed row: an ID or range outside its template, a count that disagrees with another column, an object ordinal outside the directory or read as another kind, a count past the bytes left, or statement lists and anonymous function bodies nested deeper than the format holds (`MAX_DEPTH`; the reader recurses on them).
- A writer reads a template through its whole columns (`FactRows.*_rows`), not through `value()`, which cannot yet apply an `in` formal's read-origin mode.
- An interpolation spec's `width_name`/`places_name` (a pointer to the parser's name node) → `checked::SpecName`, a row with the name's span and spelling: the only parser node a checked image holds. The spec's `u21` fill is three bytes on the wire, its width rounded up to a byte.
- **Receipt.** `compiler/tests/checked_image` writes each recorded image back and compares rows and objects byte for byte; see [its README](tests/checked_image/README.md).

## Written types, signatures and layouts

- **One table, names behind an interface.** Written types read the rows of `checker::TypeStore` and ask it for the instances they name (`instance`, `pointer`, `array`, `slice`, `function`); the store owns interning and its journal. What declaration collection made of names is `checker::NameScope`, as Zig's resolver takes its names generically: a name's declaration in a file, a type alias's target and the file's imports. The resolver decides which rows a spelling names and which instances it asks for, in the existing compiler's order.
- `TypeStore.is_plain` is the held analysis's plainness: a row's cached answer where it has one, else worked out from its fields without keeping it. `own` on a function type's parameter of plain data is dropped once the fields are read, but not while instances are given theirs, which the existing compiler fills first. A raw pointer held in place makes a handle, C function pointers included.
- `Written` reads one spelling by byte ranges into it, not by copying parts. It recurses on the spelling's nesting, which the parser's type depth guard bounds. `partStart`'s source search and `innerStart`'s offset within the spelling are kept, since they place the diagnostics.
- Field types of declared structs and enums are read in declaration order; an instance's fields are its declaration's with each type argument in place (`TypeStore.subst`), asking the store for each nested instance.
- `signature_types` reads a declared function's parameter and return types with the signature's own rules: a capability's mode, `own` on plain data and on a slice's items, `void`, a returned slice without `in`, and `main`'s C `int` read as the `u8` its fix writes. The value a function is declared on reads without the constraints it adds, which its scope holds already.
- `Layouts` lays out each named type once, after the named types its fields hold in place, on an explicit work stack: a chain of structs held by value is as deep as the source makes it. A type on a by-value cycle reads as empty while it is walked, as before. Sizes stop at 2^50 bytes. A size and alignment is the checked model's `Layout`, the one `TypeDecl.layout` holds.
- **Receipts compare one field at a time.** `seam::spans` finds each top-level field of a recorded row from a written shape of its type (`seam/shape.kova`); `seam/declarations.kova` writes the port's value of a field in its recorded encoding. A row matches when each field the port computes equals its recorded span. Diagnostics are compared one by one, those of other steps skipped with the reason. See [the slice driver](tests/types_slice/README.md).

## Package intake and declaration collection

- **A unit owns its snapshot and its tree.** `checker::Unit` holds the `diag::Source` and the `ast::File` that spells its names through it, so the two move and drop together; the request (`checker::Request`) owns the package rows, which modules and imports borrow by row number (`diag::Source.package`) rather than by pointer.
- **The front end's handoff reads files the way the command does.** With the span index on, a cleanly parsed file of a module that declares no habit is indexed (`parser::index_file`); when the index already holds its entry, the declarations are read again from tokens lexed around the skipped bodies, each left `Pending` with the imports read before it. Only the reach of std reads a file's name uses, so the handoff drops them. The package world's digests are computed by the world cache, outside this slice; a unit records that they were attached (`world_digests`).
- **A deferred body is read at its check** (`Unit->read_body`), into the unit's own arena, its tokens lexed from the body's span at their file offsets; a second read returns the first.
- **Modules and scopes are numbered once per check**, as the existing compiler numbers them: `std`, `std::ptr`, std's other modules, then the units' modules, std's files first. A file scope holds, per module, where the file first imports it and the name it binds; rejected imports and lone aliases keep positions into the file's imports, not copies. The circle walk over the package's import graph keeps its path on a list.
- **C headers are numbered by the handoff** (`checker::attach_headers`), as the command makes them: one per std module or per package, in unit order of the first file that imports `c`. Whether a header's declaration table was read comes from the request (`Request.c_tables`). The typed-local flag is the formatter's choice and stays an input.
- **Declaration heads before types.** `type_heads` and `signature_heads` give each declared type and function in collection order with what its declaration alone says; resolved types, attachments, layouts and the interned instances that follow the declared types are the written-types pass's.
- Not yet ported here: the import habit rows (`habits/types.findImport`; an import they name gets the ordinary advice), member repairs against an installed std prefix's import members (only the units' own declarations are candidates), C literal rewriting (`c_names.literals`), twins (`#also_mut`), and collection beyond the heads.
- **Receipt.** `compiler/tests/declaration_intake` reads a recorded check's `front-0.ksf`, reads each source again with this parser, and compares: each unit row (source, declaration tree and pending bodies, header, typed flag) byte for byte; each scope row byte for byte; signature and type rows field by field for the fields a declaration gives, a recorded row past the port's heads skipped only when it is not a declaration a unit's file writes (a type parameter, an interface's function, a type of std or of C) and unmatched when it is; the parse and import diagnostics as the first rows of `front-0.tsv`, naming the first recorded row past them, which a later pass should own; and each deferred body read against the same body in a whole read of its file. It counts expected, matched, skipped (with the reason) and unmatched rows. A unit read whole holds statements, which the unit row writer does not cover: such rows are skipped, so the unit rows are compared on a capture whose span index was warm (`seam_fixtures.py --warm`). The recorder's format does not depend on this port, so a capture by main's stored ReleaseFast install serves; the error cases come from the shared store (`--main`, add `--invalid` for a failing check). The `--warm` control on `tests/cases/modules/package` stops after both captures with `warm.failed: MissingKeys`, which the store refuses, so that capture is made by the same install outside the store; the receipt reads only `one/front-0.*`, which the harness has compared between the two captures by then. From the repository root, with `KOVA` a stored main install's `bin/kova`, `kova` a host install, and the C reader paths set as above:

  ```sh
  work=$(mktemp -d)
  python3 -B tools/selfhost/seam_fixtures.py --warm "$KOVA" tests/cases/modules/package "$work/warm" || true
  python3 -B tools/selfhost/seam_fixtures.py --main MAIN_SHA --invalid tests/cases/modules/err_import "$work/err_import"
  kova build compiler/tests/declaration_intake
  compiler/tests/declaration_intake/kova-out/dev/declaration_intake warm "$work/warm/one"
  compiler/tests/declaration_intake/kova-out/dev/declaration_intake cold "$work/err_import/one"
  rm -r -- "$work"
  ```

## Opaque cache blocks

- `store.Bodies` owns a kstash handle and one bounded batch. It copies bytes on admission, not on lookup. A read hands the live keys and writable output buffers to the synchronous C call. Only the answered prefix of the length buffer may be inspected. Misses consume no bytes; an empty value is a hit. `lost` counts writes from flushed batches that kstash refused. Abandoning the owner drops pending bytes instead of flushing them.
- `store.Blobs` pins a shard for reads and does read/merge/replace under its writer lock. It stages beside the destination, cleans up failed writes, and trims oldest-first using access and modification times from open files. The daily marker is read and written on the locked inode. Keys and blob envelopes are versioned: the Kova store uses std's SHA-256 instead of Zig's hashes. Compiler builds do not share hits; they share quotas.
- `store.Package` flushes immutable manifest and result blocks before publishing the small head. It keeps two worlds, with a base, a bounded patch window and inherited blocks that retain their original keys. A lookup exposes the manifest as opaque bytes for the caller to validate. A kind's record index borrows ranges of one packed read buffer; it does not reassemble or copy payloads. A writer owns its open block, so another use of the batch cannot overwrite it.
- Two parts of `src/body_store.zig` and `src/store.zig` stay with the body consumer: `KOVA_CACHE_VERIFY=1`, which recomputes every hit and fails the build on a mismatch (`Store.getMany`, used by the case runner's cache-verify mode), and the fast per-body key hash (`BodyKeyBuilder`, `bytesDigest`). `store.KeyBuilder` is SHA-256, sized for package and blob keys, not one key per body.

### Replay cache fixtures

`python3 tools/test.py fast --only selfhost` runs the Kova replay with isolated stores. It checks hits, misses, unchanged bytes, edit invalidation, corruption, quota, lock refusal and failure cleanup. The fragment and digest are frozen from the Zig fragment fixture; no producer or consumer implementation is imported into the Kova store.

To record the Zig side independently, from the repository root with the native kstash archive selected as above:

```sh
scratch=$(mktemp -d)
cp -R src "$scratch/src"
cp compiler/src/store/fixtures/store_fixture.zig "$scratch/src/"
mkdir "$scratch/store"
zig translate-c -lc "$stash/kstash.h" >"$scratch/kstash_c.zig"
printf 'pub const compiler: [32]u8 = @splat(0);\npub const body_store = true;\n' >"$scratch/cache_options.zig"
zig build-exe -lc -lm "$stash/libkstash.a" --dep cache_options --dep kstash_c \
  -Mroot="$scratch/src/store_fixture.zig" -Mcache_options="$scratch/cache_options.zig" \
  -Mkstash_c="$scratch/kstash_c.zig" -femit-bin="$scratch/replay"
"$scratch/replay" "$scratch/store"
rm -rf -- "$scratch"
```

## Neutral image and launch records

- `Packet` owns one byte pool for section data (including development PC rows), names and launch arguments. `Image` owns flat ordered columns; fragments name runs in those columns, and a fixup's section and symbol ordinals are local to its fragment. `Ref` names a fragment and one of its symbols. None of these addresses a mapped or linked image.
- Decoding takes the existing byte list and checks schema, sizes, tags, terminators, name hashes and neutral references before returning a packet. Encoding writes the existing little-endian format into a private byte list. Target-specific fixup widths, binding, file layout and executable memory stay outside this module.
- `decode_fragment_run` reads a count and that many fragments after a header its caller checked, as an ordered fragment list (`KFR`) holds them, through the same fragment reader and budgets.
- From the repository root, refresh the vectors using the Zig wire reader and writer:

  ```sh
  (
    set -e
    scratch=$(mktemp -d)
    trap 'rm -r -- "$scratch"' EXIT
    ln -s "$PWD/src" "$scratch/src"
    cp tools/selfhost/record_image_vectors.zig "$scratch/"
    (cd "$scratch" && zig run record_image_vectors.zig) > "$scratch/vectors.test.kova"
    cp "$scratch/vectors.test.kova" compiler/src/image/
    zig-out/bin/kova check compiler/
  )
  ```

## Register allocation

- `mir::Allocator` owns every allocation column (input rows, control flow and live sets, full mode's assignment, the local pass's plan) and reuses them from body to body. A body grows a column to what it needs and initializes only the prefix it reads; pushed columns are cleared, not dropped. After the body (`end_body`), the workspaces measure what they hold together, a pushed column by the room its largest body left (doubling from four rows), and drop every column at once past `WORKSPACE_BYTES` (1 MiB), so one large body does not pin its peak for the rest of the compilation.
- Allocation reads a narrow row per instruction (`classify`), not the whole `Op`: its allocation kind, operand span, result and its pin, clobbers, and an edge word. Those are the rows of the `MIR2` projection the existing compiler records at the allocator, so `read_mir2` fills the same rows from a fixture. Walk orders, ties, bit planes, the live-word budget, weights and edit order are the existing allocator's; equal-key order after its sorts is kept, Zig's sort algorithm is not.
- Edits and parameter homes are tagged rows (`EditKind`, `HomeKind`) rather than unions, so the plan is flat columns. `write_receipt` writes the plan as the recorded allocation receipt: outcome and counts, each point with its operand registers where emitted, the edits, spill slots, homes, and from full mode loop depths, loop alignment and the control flow columns frame layout reads. [The slice driver](tests/alloc_slice/README.md) compares it with recorded fixtures.
- `Func.loop_depths` is the existing `liveness.depths`: loop depth by core block from the allocator's own control flow and depth-first order, for selection, which reads it before allocation (arm64's multi-instruction constants stay out of loops). It builds throwaway rows and columns per call; selection asks at most once per body.

## Emission

- `mir::Emitter` owns the x86-64 encoder, the frame layout's workspace and every per-body column (jumps, addresses, slot offsets, the data, symbols and fixups beside the code) and reuses them from body to body; `end_body` measures them as the allocator measures its workspaces (`Retain`) and drops them all past `WORKSPACE_BYTES`. It allocates the body with the caller's `mir::Allocator`, lays out its frame, encodes it and appends the fragment to the image's packet (`image::Packet<image::Image>`), whose data owns its names and bytes. Emission reads the allocation plan's columns in place, not a copy of the plan.
- The selected body's slots are the graph's slot rows, then the C entry's record homes (`Func.homes`); layout reads them as one `SlotShape` column. Full mode's shared homes (`Frame.pack`), the bounded homes' envelopes and the spill slots' physical places are the existing layout's, with its 16-home pool, its 16 active ranges and its lifetime-order sweep: a stable sort of (first instruction, slot) keys, which is the existing order. Layout maps spill slots to physical ones (`Frame.spill`) instead of rewriting the plan's edits.
- Jumps are written long, then shortened and loop tops padded as the existing emitter does; each moves every code offset taken so far (addresses, jump tables' anchors, fixups, the PC table's entries), in the same order and with the same cursors.
- Names a body imports are made in the image's packet at each use; a runtime entry's name comes from its ordinal (`runtime_names.kova`, in the existing compiler's order), a binding's from `core::Bindings`, which owns its names' text.
- `mir::Constants` is the image's constant pool: objects keyed by the spelling of their content digest, the existing compiler's framed BLAKE3 key (`store::Blake3`), kept in first-named order, each copied into the pool's own storage once. `Constants.fragments` appends their fragments after the bodies'.
- `Allocator.check` is the existing allocation checker: it replays the plan over the body's control flow and returns the first fault. `Emitter.check` runs it before every body, as a development compiler does.
- [The slice driver](tests/emit_slice/README.md) compares each emitted fragment with recorded fixtures and finds the fragments it produced among the image's ordered ones. Not ported: arm64 emission (arm64 selection is not ported yet), the image's fragment order (held bodies' reserved places, cache restores and the packed std run), which the core build drives, and the spill report (below).

## Installed std assets

- `std_assets` reads the declarations image (`std-prefix.image`) and the code packs (`std-written.pack`, `std-hosted.pack`) in their existing formats: one frame (`directory_count`, `matches_headers`), the image's section directory (`PrefixImage`), the packs' record table (`Pack.find`), the choice of open forms (`InstalledPacks`), the packed run (`PackLink`), and the lookup of std's generated C tables (`std_c_table`). Interpreting the image's rows is the checker's; producing either asset is the build's.
- The Zig compiler maps each asset and reads only the pages a build touches; Kova's standard library has no read-only mapping yet, so an asset is read whole into a `String` that owns it. The readers take views of that owner, so a mapping replaces the opener alone. The machine cache of produced images (`Cached`: its naming, touch and sweep) goes with producing them.
- Stamps are `store::KeyBuilder` keys over the compiler's identity, then the host target and the fields the Zig stamps add, in their order; the caller passes the stamp it accepts. No receipt can compare them with the Zig stamps, which hash the Zig compiler's identity. The C header slots (`HeaderSlots`) come from std's sorted C file list, as the build lists them, not from a constant.
- A packed fragment is read in place (`Image.read_fragment`): the image reader borrows its input, so the run's byte spans are offsets in the pack, which outlives the image rows; `PackLink.finish` also returns each fragment's range of the pack, its wire form as stored.
- The pack flags (`PackFlags`) live in `std_assets` and the I/O backend (`IoBackend`) in `host`, the modules that own them; `checked` and `image` import them.
- `host::precompiled` names the install's runtime and std C files. With no query of the running host in the port, its predicates take the host target and C library as arguments.
- [The asset receipt](tests/std_assets/README.md) compares these readers with a Zig install and its captures.

## Launching programs and the process

- `host/host.c` holds what Kova code can't do: the system calls, a C constructor and a signal handler. The constructor runs before the runtime's start-up, which ignores nothing new but gives SIGPIPE a handler, makes an ignored SIGCHLD the default and opens descriptors. For every command but the helpers, it makes SIGCHLD waitable. For one that starts programs (`run`, `test`, `--internal-llvm-tests`), it also takes the launch state: which of SIGPIPE, SIGIO and SIGCHLD were ignored, the inherited descriptors that stay open across exec, and `/dev/null` in each standard stream's slot that came closed. It runs in every executable that links the package, and a test executable takes nothing. Spawns, the relay's exec and the qemu-user filter are single calls. The signal scope's handler and its 256 child slots live in C too: a handler runs no Kova. Platform branches (`/proc` against `/dev/fd`, `close_range`, seals against plain files, the macOS parent guard's kqueue loop) are C `#ifdef`s, so the Kova code has none.
- `host.LaunchState` is the launch state's owner: a mask and an ascending descriptor list, written as the word the relay and the helper read back (`spec`, `parse`). `restore` puts back the open-file limit the process started with, which the runtime raises on macOS (`start` does too, so the compiler and its tools run under the limit `kova` got), and closes each gap by `close_range`, falling back to closing descriptor by descriptor from the open-descriptor listing where the system refuses. A malformed word is refused before anything closes; Zig closes some ranges first, which nothing can observe.
- `host.Child` is a child that its drop ends with SIGTERM and reaps, as Zig's spawn does, unless it was waited for. It is spawned by `posix_spawn`, never `std::process`, which can't give a child this process's standard streams, close one, keep a descriptor at its number or give it the signal mask the process started with. `Spawn` and `RunOptions` are plain option records; `Stream` says where each standard stream goes.
- `SignalScope` and `Tracked` are owners whose drop ends the scope, re-raising a caught signal, or the tracking. `Temp` can't remove its directory in a drop, which is I/O: every path ends it with `finish`, which removes the tree before the scope closes. `forget` and `check_interrupted` read the C state. `FileSizeLimit` keeps the limit and SIGXFSZ disposition it found, and its drop puts both back: that is two system calls, no I/O, and the soft limit goes back under the hard limit it found, so no path can forget it.
- `host.run` reads a child's two pipes in one loop on `poll`, with the test leader's exit descriptor (a pidfd, or a kqueue on macOS) among them, rather than a watcher thread beside a reader: as the leader exits it reaps the orphans this process adopted, and at the deadline it kills the leader's tree, then reads on to both ends. The leader stays waitable until its wait. The runner-only options (`signals`, `session`, `head`, output into a file, the stopped observer) and `process.zig`'s runner-only calls (`raiseDefault`, `takeTerminal`, `stackLimit`, `privateDir`, `noCoreDumps`, `abortOutput`) stay with the case runner; the C include trace's observer belongs to its own port.
- `io_failure`'s note is a value: `FileFailure` carries what was being done (`Doing`) with its cause, set where the failing call is made, so there is no process-wide last note to forget. `Cause` keeps Zig's error names, `Cause.of` maps `std::IoError`, which folds a quota into a full disk and a read-only file system into a refusal; a caller that knows the finer cause gives it. Running out of memory isn't recoverable, so its message is not ported.
- `io_backend.Eligibility.of` reads the checked model's prefix and local function rows and its tests. Sites are a list keyed by source and offset, a later site at one place renaming it in its first place, as Zig's map did. The note takes each shown site's file, line, column and package from its caller, which owns the sources.
- `hosted.helper_main` makes the helper's checks in Zig's order and reports the same setup byte: its command line, its report and image files, the request (`image::decode_request`), a runtime pin's mode, the lifeline and the launch state. A request that passes reports `Setup.Unsupported`: loading and entering an image belong to the loader's port, as does a forked run's test server (`platform/test_fork.zig`), whose servers fork from a helper that has loaded its runtime.
- `start.kova` is the entry's prologue: `helper` dispatches the relay, qemu-user's relay, the parent guard and the hosted helper from their first argument; `start` pins the malloc thresholds and reads the launch state. [The launch slice](tests/launch_slice/src/main.kova) is `kova run`'s written start on top of it.

### Launch receipt

`tools/selfhost/launch_receipt.py KOVA OUT` builds the launch slice and a probe with a Zig-built install and runs each row through both: `kova run` of the probe against the slice's `run`, and the relay, qemu-user relay, guard and helper command lines given to both binaries. It compares status, output, error output and what is left in `$TMPDIR` or the helper's report, byte for byte. `--host linux-arm64` or `--host macos` runs it there through `tools/remote_run.py` with a ReleaseFast install built at the commit.

## Not ported

- `doc.zig` test “a failed write leaves no pending documents”: ordinary collections do not expose a recoverable write allocation failure or a test allocator.
- `doc.zig` test “allocation failure during fitting discards both stacks”: ordinary collections do not expose a recoverable fitting allocation failure or a test allocator.
- `host/files.zig`'s mappings (`mapReadOnly`, `mapImmutable`, `unmap`): their readers, the installed std image and the static linker's archives, are ported with them.
- `host/fresh_stack.zig`: the lexer, AST walker and formatter use the heap continuations above; the bounded parser uses joined tasks. There is no portable stack query, thread-owner lending or whole-command fresh stack (`callOrHere`) in the port.
- Checking, fact sealing and lowering outside the deferred scalar slice (the store reads and writes the whole image). Layouts of C records (`c_record`) are not read. A field default's value is not checked, and the written-type rules [the written-type slice](tests/types_slice/README.md) lists as not read are not ported.
- `diag.zig` package/checker/driver-only metadata and helpers: `Source` root, partial-module/package, package, cast-probe, internals and own-lines fields, `prefix`, `isProgram`, `CastProbe`, `piecesIn`, `Diagnostic` typed-fix/kept/cause, and `List` trial and `warn`.
- Checker-only helpers, tables and math diagnostics have no front-end callers. The parser module owns the shared literal, index and math name classifiers.
- Std index generation (`makeIndex` in `driver/std_units.zig`), embedding (`carried` in `std_index.zig`) and span-index serialization (`encode`, `encodeOne`, `decode`, `unlisted` and helpers) have no caller here: the formatter parses whole files and does not read or install an index. Tests of the embedded or serialized index do not apply to the in-memory index.
- The span cache (`src/driver/spans.zig`), including the shared source digest in `a452d34f3`, is outside this package. Callers must discard a tree's cached digests if they replace its source, just as they must stop using its spelling spans.
- The `kova doc` driver and its guide lookup tests (`0925ea5dd`) are outside this package. `doc/` is the formatter's document printer.
- `mir/spill_report.zig`: the opt-in spill rows a driver writes for `--internal-spills=`. There is no Kova driver yet, and no fixture records the rows.

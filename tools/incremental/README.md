# Body key differential

A compiler with `KOVA_INTERNAL_RESULT_HASHES=FILE` writes each result beside the key computed in the same invocation. The dump alone never enables the store. With a store-linked compiler and `KOVA_CACHE_VERIFY=1`, a mutation run also recomputes and compares every stored check or fragment hit. The extra `KOVA_INTERNAL_RESULT_HASHES_ONLY=1` stops after machine code, without linking or executing the program. The format is in `src/result_hashes.zig`.

`python3 tools/test.py full --only incremental` compares fixed pairs and 2,000 seeded package declaration mutations. Each side is a fresh tree because development builds can rewrite files. Equal keys must give equal results, including data, names in relocations and trace tables. Check results with diagnostics or pending edits cannot be reused. An error or edit on just one side is a stale hit if the other side could have published a clean result. Warnings about unused declarations and imports depend on uses in other bodies, so they are counted separately and must be recomputed from summaries. An input that fails before body checking has no results to compare; the report counts these too. A crash, a missing dump, a stale hit or a non-deterministic base fails the run.

Formatting precedes checking. The dump records a pending format edit against the unformatted input, but compares emitted fragments on the formatted text. It also records typed-local insertions even when an earlier error prevents the compiler from writing them. All import bindings enter the file's key: an unrelated alias can occupy a name the compiler needs to write an inferred type.

Another 600 mutations change the standard library through `KOVA_INTERNAL_STD`. Its contents, including compiler-selected helpers, are a common input to every key, just as the embedded library is part of the compiler identity. These pairs require complete invalidation; they do not count toward the package mutations.

`replay_pairs.py` sets `KOVA_INTERNAL_NO_STD_PACK=1` so the differential and store probes exercise the body keys of `std` itself. A packed fragment would report a symbol in place of a body key and skip the store.

The differential and the ordinary case lanes set `KOVA_INTERNAL_CONTAIN=1`. It checks declaration reads against the transitive closure of the fingerprints in the current body key. Compiler-built types and generic instances are checked through their declarations and argument types. A read outside the set excludes the body from publication and fails the invocation. The dump includes the total and outside read counts; the differential requires the counters, not just matching results. Diagnostics are a separate result: suggesting nearby spellings and fixes can search every declaration. A `diagnostic` row records the probe, a key including the complete ordered declaration table and sources, and how many reads needed that wider context. A check without diagnostics must fit the narrow key, including on retries. The differential still compares the original probe, so a cached clean result that would hide an error is a failure. A development check using the store checks containment for summaries it can publish. A check without an image does not publish deferred standard library bodies. Image builds can publish them when their plans can be replayed. Replaying a hit and visiting a generated body never publish summaries. Explicit audits and verification still observe those visits. Without a dump, audit or active store the compiler computes no keys.

With a Debug compiler, `KOVA_INTERNAL_CONTAIN=1` also checks every answer against an eager walk of the full dependency graph for that scope, without reusing any constructed-type checks. The compiler stops on the first disagreement.

## Package world keys

The prefix unit test also compares the fine keys with `checker/world.zig`. Ordinary builds replay an exact package world by its local keys (`src/world_cache.zig`); `KOVA_CACHE_VERIFY` and `KOVA_INTERNAL_CONTAIN` take worlds too, so verification compares each world hit with a fresh result, while the result-hash differential keeps the fine keys alone. It checks a body edit, movement of a later body, edits to the declaration environment and rebinding a reference after an insertion. The two kinds of equality are different: an unrelated declaration changes the exact world but need not change any spelling a body uses. A body moving down a line can keep the world and lose its own key.

A lookup hint only selects a history. The exact root binds the closed library, target and checker environment, effective package and file scopes, resolved C headers and the length-framed bytes between parser-proven gaps. A local key covers the displayed origin, line and column, marks, signature and body, distinguishing a writable twin. The immutable manifest holds no body variants: a result needs its own local key and the root, as well as any specialization, generated source, image or inlining inputs. References are local to the publishing dictionary and a missing or ambiguous translation is a miss. On a declaration change a compatible fence alone proves nothing: the ordered spelling buckets, including additions and removals, the file scope and the body's own declaration dependencies still have to agree.

## Reproducing the differential

For a smaller reproduction with an installed compiler:

```sh
python3 tools/incremental/replay_pairs.py fixed --kova zig-out/bin/kova
python3 tools/incremental/replay_pairs.py cache-probe --kova zig-out/bin/kova
python3 tools/incremental/replay_pairs.py fragment-probe --kova zig-out/bin/kova
KOVA_CACHE_VERIFY=1 python3 tools/incremental/replay_pairs.py mutations --form check --n 20 --kova zig-out/bin/kova
python3 tools/incremental/replay_pairs.py mutations --kova zig-out/bin/kova --pkg bench/lox/kova --seed 3 --n 20
```

`--form test` builds the tests instead. Pass `--pkg` a compatible checkout of a larger package such as raft to mutate that package, or add `--std lib/std` to mutate the library as used by the package. `commits --repo DIR --pkg RELATIVE-DIR --commits FILE` compares each revision listed in the file (one per line) with its first parent, for a package that builds at both revisions. None of these commands edits the input tree.

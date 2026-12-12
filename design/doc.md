# Documentation (`kova doc`)

Part of the [design brief](README.md). Related: [Tooling](tooling.md) (CLI, formatter, warnings, tests), [Modules and packages](modules.md) (packages, `public`, dependency cache), [Encoding](encoding.md) (compiler-written `serialize`/`deserialize`).

**One source serves two audiences.** Agents and humans in a terminal get `kova doc`: offline, bounded plain Markdown embedded in `kova`. A website, built outside `kova` from the same `docs/` files and `kova doc --json`, gets HTML. `kova` carries no HTML.

## Command surface

```text
kova doc                         bootstrap sheet: identity, core snippet, topic and std map
kova doc <target>                exact lookup: topic, topic#section, module, Type, Type.member
kova doc --search <words...>     ranked search across topics, recipes, std, package, and cached deps
kova doc --src <symbol>          source of a symbol, or generated body of a compiler-written function
kova doc --list [std]           flat one-line-per-symbol dump
kova doc --json [std]           structured JSON export of topics, sections, and API entries
```

`doc` looks up the nearest package from the working directory. Change directory to inspect a different package; the command takes names, not paths. `-s` is short for `--search`.

- **Search results don't turn a failed lookup into a success.** `kova doc <target>` exits 1 on a miss and prints up to five ranked hits on stderr, with the same short preview as `--search`. A silent fallback would hide typos and could change the answer when a package adds a symbol sharing a query word.
- **Exact names take precedence over alternate spellings.** `std::http.Body.read_all` and `http::Body.read_all` name the same symbol. A lowercase std receiver like `io.within` can stand for `Io.within`, and a bare std method name can resolve without its owner.
- **Ambiguity fails loudly.** A bare name matching several targets, as a dependency named `json` beside `std::json`, exits 1 and prints the disambiguated commands (`kova doc std::json`, `kova doc pkg:json`, `kova doc topic:errors`).
- **`--search` is a mode flag, and the remaining arguments are the query**, so `kova doc --search sorting array` needs no quoting and no subcommand word can collide with a module named `search`.
- **Search prints a ranked list first, then the top match's body when it is short**: ten matches with kind and one-line summary, then match #1 in full if it is a symbol or a section of at most 25 lines. Output stays bounded while most queries are answered in one call.
- **Bare `kova doc` bootstraps an agent that knows nothing in one read**: a short identity, an annotated snippet of what differs from other languages (`let`/`var`, `mut`/`->`/`own`, views, `?T`, `T!E` and `try`, `io: std::Io`, `testing::World`), the command list, the topic index and the `std` module map.
- **`kova doc --src` prints source, compiler-written functions included**, as `Order.serialize`.
- **Plain text only:** no colour, no pager, so output is the same in a terminal and an agent's pipe.

## Scope, packages, and third-party libraries

- **Inside a package**, lookup covers the built-in topics, `std`, the package's own modules and every direct dependency already in the local cache. **Outside a package**, topics and `std`; an unrecognised module qualifier points the reader to the importing package directory.
- **A package with errors doesn't stop a lookup.** The writer reaches for `kova doc` most while fixing errors, so a lookup, search or `--json` answers from the topics, `std` and the files of the package and its dependencies without errors. One line on stderr per package names the files and directories left out, or says that a `kova.toml` with errors left the whole package out, with `kova check` as where to read the errors. Only `--lint` and `--list`, which document the package itself, stop at its errors.
- **A dependency shows only its root module and the modules its manifest makes `public`** ([Modules](modules.md)). The current package shows all its modules, internal ones marked, since an agent editing it needs them.
- **Offline always.** `kova doc` never fetches; a dependency not yet cached is named, with `kova check` as the fix.
- **A package's overview is its root module's doc comment** ([Docs in source](#docs-in-source-std-and-packages)), not a README: dependency hashes leave `README.md` out, so the overview is always hashed, cached and offline.

## Docs in source (`std` and packages)

- **A doc comment is the run of `//` lines directly above a `pub` declaration** (or above its marks). No `///` token. The last `//` block before the first `import` or declaration of a module's primary file documents the module, as Go takes the block next to `package`: a licence header above it, set off by a blank line, is not documentation, so a port of Apache-2.0 code keeps its header first in each file. A block starting `Copyright`, `SPDX-License-Identifier` or `Licensed` is a licence header, never the overview, even alone: a file with only a header has no overview, and the lint says so.
- **A type's page shows its fields, variants and requirements in declaration order, each with its doc**, as rustdoc and `go doc` do: a struct's field order is part of its explanation, and literals follow it. Methods stay sorted, for lookup.
- **Types print as a reader writes them:** `Slice<T>` shows as `[]T`, and lookup accepts both `[]T.sort` and `[]T->sort`.
- **What the compiler provides has stub declarations in `std`** (`u32.wrap`, `String.from`, `io.within`, …), so one pipeline documents every callable API. Syntax forms (`T(x)`, `u64.MAX`, `for` ranges) are documented in topics.
- **Cross-references and coverage are checked.** In `std` every `pub` declaration outside internal modules has a doc comment, and every backticked qualified symbol in one must resolve. For a user package the check is optional (`kova doc --lint`). Fields, variants, and methods implementing a requirement of an interface their type names after `implements` need none: the type's doc or the requirement's covers them (rustdoc carries a trait's docs to its implementations; Go's lint skips fields). The lint can't tell a useful member doc from one that restates the name, so requiring one forces the second.

## Topics and recipes (`docs/`)

- **Guides and recipes are `docs/*.md`, embedded in `kova` at build time**, so they are offline and match the installed compiler.
- **Each file starts with YAML frontmatter** (`id`, `title`, `section`, `summary`, `aliases`, optional `section_aliases`) that both the CLI and a site generator read.
- **Terse and example-first, for a reader who knows C, Rust, Go, Zig or TypeScript:** no words on universal concepts, complete on Kova's own rules. A beginner's tour is separate.
- **Start each topic, including the overview, with a short linked section map.** Give the rule or action that matters first, not just the section name.
- **Sections are addressable as `<id>#<slug>`**, as `ownership#views`, with short plain headings so a reader can guess the address. `section_aliases` maps a local slug to a list of alternate lookup targets, including guesses like `types#integers` and names of compiler concepts without declarations. Search lists the canonical address.
- **One line per paragraph**: an edit changes one line instead of reflowing a paragraph.
- **Correct over complete.** Prose isn't compiler-checked, so a claim stays only if verified; a rule that needs several caveats is narrowed or cut. Only built features are documented. Each fact has one home; others link to it.
- **Every code block is self-contained and checked by the test suite**, so examples never drift and a raw `.md` file holds copyable code, with no hidden lines: a `kova` block passes `kova check --release` (and runs its tests or `main`), a `kova error[<code>]` block fails with that code, and a `c` block supplies a header to the next. Cross-references and the kebab-case words in prose must resolve too.
- **No error-code registry.** Diagnostics already carry readable names and inline fixes; topics mention the codes that matter, so search finds them. Lookup by code opens the section that names it in prose. If several sections mention it, a section alias can name the primary explanation.

## Search

- **Search is lexical, over an index built into `kova`**: `docs/` sections and `std` symbols at build time, the current package and cached dependencies on the fly. Words are split at `_`, `::`, `.`, `->` and case changes, lightly stemmed, and ranked by BM25, names and headings above body text. For prose queries, the lead line of a section or API doc comment carries more weight than mentions further down, especially if it contains the query as a phrase. A whole final name that also matches the rest of the query outranks partial names.
- **A curated table maps other languages' words to Kova's**: `vec` to `List`, `dict` to `Map`, `goroutine` to `spawn`, `exception` to `T!E`, `trait` to `interface`. Qualified API guesses like `fs::Metadata` suggest `fs::Stat` without making the guess a valid symbol. With recipe sections, `kova doc --search sorting array` returns the idiomatic snippet offline in milliseconds.

## Structured export (`--json`)

**`kova doc --json` prints a versioned object of topics and modules** (sections, declarations, doc comments, resolved links, source locations), from which a site generator builds HTML, browser search, raw `.md` pages and `/llms.txt`. The object also carries the lexer's reserved words and span units (`syntax`), from which an editor grammar is generated, so the grammar follows the `kova` release rather than the compiler's source.

## Costs accepted

- `docs/` must change beside `design/` when a rule changes; checking every code block catches most drift.
- The synonym table is curated by hand.

## Alternatives considered

| Idea | Why not |
|---|---|
| A neural embedding model for search | Breaks the binary-size and memory goals, and lexical search with stemming, synonyms and recipes covers a CLI whose caller is often an LLM. A website can embed `--json` itself. |
| Falling back to search when lookup misses | Hides typos, exits 0 on a missing symbol, and collides with package names. |
| A central error-code registry, as `rustc --explain` | Diagnostics print their fixes inline; codes named in topic prose are searchable at no upkeep. |
| HTML rendering in `kova`, as `rustdoc` | Templates and web assets in the compiler; `--json` keeps HTML outside. |

### Not yet

- **A static website and a narrative tour:** once `kova doc` and `docs/` have proven themselves with agents reading them cold.

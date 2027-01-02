# Later checks

A first `kova check` of a program leaves an *index* of it. A later check compares the sources with the index, and checks only a *slice*: the bodies whose messages an edit can have changed, and the declarations those rest on. It prints what a check of the whole program would print.

A check of `cmd/` or `cmd/<name>/` has its own index, apart from the whole package and from each other program. Naming a file in a program selects the same program as naming its directory. Each check discovers the files and imports again; if that selection has diagnostics, the command is checked whole.

The indexes lie in `programs/`, beside the [other caches](build.md#machine-caches), and `KOVA_CACHE=0`, `KOVA_CACHE_MIB=0` and `--no-cache` turn all of this off. A check with `--release`, with `--fixes`, of a standalone file, of a selection under `src/`, or of less than 64 KiB of source never uses it, nor does one with a `KOVA_INTERNAL_` variable that isn't known to leave the result as it is (`HARMLESS` in `code_reuse.kova`).

The 64 KiB threshold counts the source the command compiles from the root and all dependencies, whether fetched from Git or read from a local path. A small root can have as much to rebuild as a large one. Below that size, a one-off command avoids [the cost of filling the cache](../build.md#costs-accepted). The file catalog gives an upper bound before lookup. For a selection by imports, the compiler checks the size again after discovery, counting only selected files. Generated modules and installed code do not count.

## The rule it rests on

A body is checked from the heads of other declarations, never from their bodies, and it can learn of a declaration in four ways only:

1. **By a name** in its text or its own head.
2. **By use:** it calls a function, or takes it as a value.
3. **By a value:** it holds a value of a type, and what that type *is* (whether it is copied, has a cleanup, may cross threads) matters without a word for it. Each such property is a `TypeFact` in `tables/natures.kova`. It has a value of each type on the way to a place that it assigns, too. The index keeps one digest of all of them for each type, its *nature*.
4. **By a table looked through**, as a message does that suggests a similar name.

The first three say which bodies an edit makes *stale*. A body that is generic or takes an interface is read wherever it is used, so whoever uses it is stale with it. A body that got a message is always checked again. The fourth is allowed only to a body with a message, and is what the notes below are for.

## What nobody writes

That a value is compared, hashed, cloned, cleaned up, shown or read from text has functions compiled for its type and for all that it holds. One of those can have a message, as that it needs a bigger instance of itself without end, and the body that leads to it has no word of it. So these are not looked for by the body: **the slice checks what is compiled for each type whose head, held types or own functions changed**, whether a body, a constant, a global or a type argument leads there (`slice/derived.kova`). For a type with parameters it takes the types without any that hold it, and the bodies that have a value of one. A body that something leads to for the first time is taken too, by the index's note of those that had been (`LIVE`). Any message found there sends the program to a whole check, so it doesn't matter which it is, nor whom it blames.

## What happens

1. `check_command.kova` takes the index nearest to the program, by the sizes of the files, among those that the project's worktrees left. On a tie it prefers more bytes of apparently matching text. This ranking uses the first eight bytes of each file’s SHA-256 and needs a digest only where the indexes disagree. File sizes rank indexes but never rule one out: a single new line can change the length of the program's largest file. The compiler still compares the text with the chosen index.
2. `slice/program.kova` makes one list of declarations: the index's *rows* for files whose text is the same, then new rows for edited files.
3. `slice/changes.kova` compares the edited files' declarations with their old rows; `slice/stale.kova` follows the changes to the stale bodies and heads.
4. `slice/slice.kova` adds what those rest on, name by name. `slice/cut.kova` parses only the declarations taken, at their places in the file, so messages keep their positions.
5. `checker/check_package.kova` checks that as a program of its own. For omitted bodies, the checker reads calls and uses of functions as values from the index (`checker/omitted.kova`). It counts uses and walks the calls and function values from the current starting points on every check. A generated method or an interface requirement can have a type's row rather than a function row.
6. The checker's tables note each question that is asked of them, and who asks (`src/cells/`). `checker/slice_recording.kova` holds each question of whoever has a message against the index: if the program has more of an answer than the slice, that is *wanted*. Types whose nature differs from the index's want their holders.
7. If something is wanted, the slice grows by it and is checked again. If nothing is, its messages are the program's, and are printed. If a question can't be judged (*lost*), the whole program is checked.
8. The slice leaves an index too, in place of this worktree's own, when the next check would pay about the cost of writing one just to repeat the work. There are three measures: more than 1/100 of the text in bodies that changed or are stale, more than 1/50 of the declarations taken for several changed or stale rows, or more than 1/25 of the text in several changed files. Even a change to a comment makes a later check parse that file again. The last two measures don't apply to one row or one file alone: editing it again would cost the same with a new index. These are estimates, not a time bound. Counting work rather than elapsed time keeps the choice independent of machine load. An index needs nothing in the slice but what the messages need, and the types that hold an instance of a changed one: each declaration that is as it was has its row from the old index, in an edited file too, and what an edited file uses of its module is read from its text (`slice/merge.kova` says which row comes from where, `index/merge.kova` makes it). A program with something wrong in a head leaves none: the slice goes on from the old one.

So step 4 is a guess that costs a round when it is wrong. Steps 3 and 6 are rules: if one is wrong, the output is wrong.

A whole check is asked for by an import that may close a ring or whose module is gone, by other packages or settings (a dependency changing version is one), and by a few messages: a ring of types, instances without end, a mark for C that can't be proved, a fix that has to be tried.

### When a slice costs too much

The first check without code may cost up to 1/5 of the program's text. A declaration taken whole counts in full. A function signature taken without its body counts half: it still needs parsing and binding, but not a body check or code. If the slice later takes the body too, the whole declaration counts in full. A second look can cost as much as the first, especially on an error. So for retries the compiler counts the actual text of every look, signatures included, at least 1/10 of the program each. It stops before their sum would exceed half the program. Builds have a separate allowance for code below.

When the edited files cover more than a quarter of the text, the compiler estimates the work before following any uses. It counts declarations whose head and body have no matching digest in their file against the first allowance. It counts every declaration in a renamed file, one whose imports changed (even in order), or one with a file diagnostic in the index.

For a build or test it also estimates the cost of a second look for code. It counts those same declarations, matching bodies whose stored code position changed, and a quarter of the edited text against the 3/5 code allowance. The last term prices parsing the edited files again: in a 50,000-line program in one file, an edit with no bodies to check costs about a quarter of a full build. Moving half the bodies fits the code allowance alone but loses to a whole build with that second read.

These estimates can only rule a slice out: the ordinary matching and staleness checks still decide what can be kept. On an early refusal `SlicePlan.complete` keeps the parsed edits and reads just the remaining files. The compiler skips this shortcut when, for example, a test selection, diagnostic or change in how names parse gets in the way.

## The index

`src/index/` is the format: arrays of fixed-width numbers, read in place. `checker/index_rows.kova` makes the rows from the syntax, `checker/index_draft.kova` adds what only a check knows: what each body uses, the types it has values of, the natures. It holds digests, no text and no messages. What it says of a body with a message is only that there was one.

The project chooses where to look, not what to trust. The index compares the ordered packages, including dependency versions, public modules and local paths. The root version is a declaration in the generated `kova_toml` module: changing it makes its uses stale. A file's identity includes its package number and displayed path. For the text it compares SHA-256 of the whole file, including comments and imports. The index and build receipt can share this digest in either direction. A receipt lookup hands over the bytes with their digest, never a digest for a later read or an editor overlay. A whole check can supply digests for the next receipt where source and catalog positions and paths agree. Only an edited file needs its declaration digests compared. Declaration keys use the full module path, including the package name; matching an edited declaration also requires the same file. A dependency's bodies can be stale like any others, but its tests are not selected, its warnings stay private and its sources are never rewritten.

For a build of commands under `cmd/`, a change to the root's exports also passes if the same exports appear in both selected programs. An unchanged list still passes if selection changes (for example when a test-only module gains its first ordinary source). Discovery follows imports before the visibility check, even private imports. The checker's module table contains those modules (including transitive imports and modules with only tests) and `std`. Only a module in that table can be imported, suggested or checked for a public signature. Exporting even an indirectly reached module can therefore require a whole check. The manifest itself stays complete: in particular the fix for a private import lists all the exports.

Discovery needs the explicit imports before it knows which files to compare. A selected build saves their path spans in source order, including empty lists. A later build can take them from a candidate index on a full file digest match, then resolve them against the current catalog. A path not written literally, a package-dependent `js` import or missing evidence means scanning the text. A scan includes misplaced imports even after errors; the checker's recovered tree need not contain them. The same discovery tells the build which files to read for C macro probes, in catalog order before splitting off a slice.

`src/reuse/` is the file: one for each project, selection, worktree, target and compiler (for builds see [below](#builds)). It is written under another name and renamed, so a reader has a whole file or none. For each selection, target and compiler, a project keeps at most the 16 newest worktree files, subject to the [shared size and age limits](build.md#machine-caches); a worktree whose own went takes its nearest sibling's. Two checks at once don't wait: one writes. A project is a git repository's common directory and the package's path in it, so its worktrees share and a clone or a copy doesn't; without git it is the package's own path. A file that is missing, cut, damaged or made by another compiler is as none, and one that can't be written is left out, as in a home that is read-only or another user's, both without a message. Every part has a checksum. Offsets are 32 bits; a larger file isn't written.

## Builds

`kova build` and `kova run` rest on the same rule, and nothing else says what is stale. The first build of a program leaves its index and, after it in the same file, the machine code of each definition of its image, with the names that each has (`src/code_store/`). A later build checks a slice, as above, makes code for the bodies that changed or are stale, and links the rest from the file. The product is byte for byte what a clean build makes.

1. `slice/code.kova` turns what is stale for a check into what is stale for code. Code has more in it than messages can tell: how the types it holds are laid out, copied and cleaned up, all the way down, and the line that it panics at. So it adds what holds a changed type at any depth, and bodies of edited files that begin at another line.
2. `code_store::Store.good` follows that over the names in the code: a definition that nobody can ask for by a row of the index, as an instance or a cleanup, is as good as what it names.
3. `checker/kept_code.kova` gives the passes over the package the kept definitions in place of bodies, from `main` on. A body that has to be made and isn't in the slice makes the slice grow by it. If a type changed that much of the program has, the bodies to be made again are many, though few of them can say anything new. A build fits up to 66% of the actual text, counting signatures in full, and all looks together up to the size of the program. When the code pushes a slice over the smaller check allowance, the compiler first tries to check without those extra bodies. If that fits, an error can end the build before it pays for code. Otherwise it uses the complete fit.
4. `code_reuse.kova` links the kept code and writes the next file.

A callback in the slice starts a check even if the last executable never took its address. Then no code tells what it calls. When sizing the slice, `slice/slice.kova` follows the index's calls from that callback and from bodies a previous look asked for, stopping where the last build made code. This is a guess about what to read, not what code is good. A callback outside the slice brings nothing in.

An interface call goes through a generated function with no body in the source. Making that function anew would mean making its callers again just to ask for it. Its name says which method, but not which slot or how to pass the arguments. So it spells the receiver's type just as other generated names do (`checker/image_interfaces.kova`). The store looks up that type's row, or refuses the code if it can't. Changing the interface, an interface it extends, or a type in a signature spoils the code. Installed types go with the compiler. The function takes the implementation from the receiver's table at the call, not from the set of types reached in this build. The table and its adapters, not the dispatch, name the implementing type and its methods.

The compiler names the `serialize` and `deserialize` methods it writes by the same rule (`generated_method`). Adding or removing a written method changes which function is called, even if the type still implements both interfaces. So `slice/derived.kova` counts those methods with the type, as it does `clone` and `format`. A change to the imports of the declaring file counts as a change to the type too: an import can take a local name from the method. Its trace then names another column though the type's text is the same.

A field can name an alias without importing the module of its target. The generated method binds that module privately, using the resolved type's declaring file rather than looking the module up by name. Changing the alias reaches the field through its declaration; changing the target reaches it through the types it holds.

A program's code is as large as its image, so worktrees share it. The first build writes a *whole* file for all of them; of many that start at once one writes, and the others build clean without waiting. A worktree writes one of its own only where a check would leave an index (step 8 above, or a whole check), and that is a *small* one, which names a whole one by its digest and rests on it. It has all of the index, which a check compares with, but of the code only the definitions whose bytes aren't those that the whole file has for the same name, and where only bytes within it differ, as a line's number in a body that moved or the place of a field, a patch in place of the code. So a build that had to check everything still leaves a small file. For what differs in nothing it has one bit, and a list of where the whole file's rows are now. `Store.read` makes one store of the two. A small file never rests on a small one.

With a complete image, a build writes a whole file instead if the small file would hold more than a quarter of the whole file’s code. A direct link without C has no complete image to save. It keeps the small file even above that limit, so later edits need not generate the same code again.

Each direct link must place every definition whose code differs from the whole file’s, even when the small file holds only a few bytes of patch. Once these definitions exceed an eighth of the total, the next such build with an index to save claims a new whole file. If it gets the file it links the ordinary way to fill it. This costs more once but lets later links use the new layout. An eighth cost less than a quarter or no limit both in edits across the modules of a large program and in recorded edits of smaller ones. Builds with C keep the code size limit and skip this count: they save the linked image separately, and replacing the whole file made subsequent edits to the compiler more expensive.

`reuse.kova` keeps the whole files that the newest small ones name, up to four, the one used last, and up to four in all those that a worktree started from within a day; a small one whose whole one is gone or damaged is as none.

On Linux x86-64 a development `build` without C can link directly from the whole file (`native_direct.kova`). A directory beside its executable gives each definition’s text, data and PC-table runs, alignments, symbol size and block boundaries, and says how many of the stored dependencies are imports. The remaining dependencies invalidate code but do not keep bodies live. From startup, walk today’s imports by scope and spelling. Fresh code wins, then the nearest index’s good definitions and the installed pack. Definitions can enter or leave. Even through a small file only a packet from the whole itself can reuse linked bytes.

Placement is a function of the live names and sizes, not of the old holes. Order by module and name. Split modules above 256 KiB of 16-rounded code on successive bits of the internal name’s SHA-256. Give text and data separate cursors. At leaf and module ends round the bytes used up to a 4 KiB step doubled while the step fits in an eighth of that run. Pack PC rows densely in code order. Where placement changes, resolve fixups from the original packet at the new site and destination, including in unchanged callers. A trace row moving alone can rebase its proved field-relative addresses. Zero gaps and update the ELF symbol table.

The old runtime needs the same interface, backend and region boundaries. Otherwise link it against a stand-in for the generated code: `main` and exactly today’s external names. The ordinary ELF writer reserves the generated runs, binds the runtime and writes its sections, headers and tables. No chain of saved edits: the checked whole file alone supplies bytes for a new private output and digests for unchanged 64 KiB blocks. A missing image or unsupported layout takes the full link.

On the same host, a development `build` with C can keep the PIE that the system linker made (`native_shell.kova`, `link/shell.kova`). Two facts must hold independently:

- The C link is unchanged. Check the ordered command and inputs (including runtime, package, side and standard objects), tools, environment and observed driver and linker lookups. A new library earlier on a search path matters too. Only the generated object and the private destination stand for slots in that proof. It is recorded only for a known silent link.
- The generated slot makes the same request. Check the ordered external entries and every live import's final spelling after alias assignment and its relocation kind. These fields can pull archive members and retain C sections. Recompute capacities from today's runs: 64 KiB for text, read-only and relocated data, 4 KiB for PC rows, 64 relative relocations at a time. Constants follow code in first-use order; their content names must not reorder functions. Unused PC rows have size zero and increasing addresses beyond the code. Spare relative relocations point into a reserved prefix, not into live constants.

Patch a private copy as for the direct link, including when packets move. With all addresses fixed, only fresh packets need work. Otherwise repeat placement from the compact records and repair references to moved definitions, PC rows and debug symbols. The walk still supplies all live imports for C preparation and all thread-bound sites for diagnostics.

When a patch cannot be proved, expand omitted packets from the code store or pack in the order just computed, including the new block ends. If the request still fits but, for instance, a jump from C or a relative relocation needs rewriting, fill all the runs again. Restore the two original symbol-table headers, discard appended names and symbols, clear the holes and restore the original relative relocation records. Preserve the linker's own words in the reserved prefix. Check this PIE as on a fresh link. A changed request needs a new link; both cases use the same packet writer. Compute the build ID and compiler identity with their slots blank, then the publication digest over the finished bytes. A single file per program and target holds the filled product, its directory, restoration records, proof and block digests. Its checked key binds it to one whole code file. Publication replaces the old image atomically, even across compiler versions. Readers can keep their mappings; a missing or superseded image is a miss, not a broken code file. The ordinary program-cache sweep counts it against the same budget. Edits do not chain products.

A proven new link replaces the image even if the whole code index stays. When the two are written together, the image's slots follow the index. Otherwise the image records each inherited packet's row in the whole index and every other packet's name, in slot order. The walk must write a named packet of the package again or decline the edit. One from the installed pack cannot differ under this key. On a revert the whole file may have the right code under the same name, but the linked image still has the changed body.

A small file can reuse a reached definition’s code from the whole file even when its position, flags, type rows or dependencies differ. For example, moving a leaf function can change its line number without changing its code. The new index takes these details from the index the build read, translating rows and names to their new numbers. Only names from the whole file have the same numbers in every small file. If the small file cannot be written, a build with only the changed packets leaves the index alone: those packets are not a whole image. A build that publishes a whole file can save a new directory and executable with it.

A build of these keeps nothing, and is a clean one each time:

- one with `--release`, a sanitizer, or less than 64 KiB of source;
- a package without a `main`, as nothing of it is linked;
- a program that exports functions to C: what C calls needs more of the image than its code.
- a program in which a `c.h` defines something with a symbol, or has a name that begins with `kova_`: that counts for the whole link, whoever uses the header (`Sides.whole`). Both are rare, as headers declare.

After an edit of a C header all code is made again. The same if headers are looked for elsewhere: a directory in `CPATH`, `C_INCLUDE_PATH` or `SDKROOT` counts by its place below that of `c.h`, so that each worktree may name its own, and by its whole path if it lies outside or the way to it has a link or `..`.

A relative `#include` through `..` from a local header ties the read to its checkout even if it stays in the package. The reader reports only that the read cannot move, just as for a local `#include_next` whose search may have skipped every directory. The list of files cannot tell the two apart. The compiler keeps `kova_cread.h` beside `reader.h` so its own builds can share code.

A body that calls C can be kept, even if it imports a wrapper from a header’s side file or takes its address. The header declarations must still match. The package’s side file can change: the slice writes it in full and the object cache checks that new text. The index records direct C calls even in a build, so a later check can prove a `#c` mark without the body. For the I/O note the slice reads the heads of `#c(thread_bound)` functions in declaration order. Their names and places are current even when only kept code calls them. Only sites in the finished image count. Generic instances still need their bodies: their order depends on discovery.

The adapter that lets a C function call back into the program takes its name from the header, the C prototype and the target, not from a slot in the image. Its code goes with the target's declaration and place: these give the private signature and the checks on entry. Only taking the address makes the adapter, so if it goes stale so does the code that takes the address. A new use reads the target whole: the entry checks need parameter names, which the calling convention alone leaves out.

| | A clean build has it from | A build with kept code has it from |
|---|---|---|
| C sources and libraries, their order | the manifests of the packages that the program's files are in | the same: all files are listed before the slice is cut |
| C headers, their order | the files that import `c`, by package (`attach_headers`) | the first import of each package, in the same order |
| What a header defines, a clash of two, names it takes from generated code | the headers' tables | no such program keeps code; if an edit brings one, a clean build tells |
| Which header's object is linked | whether the image imports a wrapper of it, or it defines something | the first alone, from the finished image including imports in kept code |
| The wrappers in that object | those that the image imports; others are `static inline`, so in no object | the same |
| Whether the C compiler agrees with the reader: assertions, and wrappers that compile | the side file | for the same packages, today’s complete side files checked against today’s inputs; otherwise a whole build |
| `std`'s C and the runtime | what the image imports, and the package's C objects | the same |
| Errors and their places | all of the above | a clean build: whatever the C compiler or the link refuses with kept code in the image is thrown away, unprinted |

A build records what each body contributed to its package’s side file, including uses through a value in a file without `import c`. A slice reads the declaration heads that name C and combines the new bodies’ uses with those of the omitted bodies. Both builds write names and macro fields in sorted order, then direct wrappers by name and pointer adapters by symbol. Even an unused assertion can change `__LINE__` in a wrapper or `__COUNTER__` in a later assertion, so a subset is not enough. A wrapper in the side file needs just the name and symbol, not an old checker slot or a native signature. The installed library’s own checks may still include extra assertions and unlinked wrappers from its fixed sources.

What the image needs of the runtime for some of its code is asked of the finished image, in a clean build too, since only that is the same in both: the plan of a build with kept code lacks what that code does, and the checker's reach has functions that nothing links, as the copy of a type that nobody copies. `order_image` notes it where it finds that no definition has a name, so it costs no look of its own.

| | How it is decided |
|---|---|
| Whether startup reads the hash seed | startup is made first, by what the plan says, and once more if the image says otherwise (`correct_start`); the body of `main` may be kept, but its declaration still asks for the formatter of any error it returns |
| The I/O backend, and the note that names the `#c(thread_bound)` functions | after the image is made: by those that it has, and by whether it makes a simulated world (`Eligibility.of`) |
| Whether a `#c(blocks)` function gets the wrapper that hands it to the pool | it always does with a system link and real I/O: on threads the wrapper calls the body itself |
| Whether `run` and `test` may do without an executable file, as code asks for the program's own | before there is an image, so it may say yes too often, never too seldom (`KeptCode.reads_own_file`): that decides how the program runs, not what it is |

A release image keeps no code, and its optimiser may put a function's code in its caller, so there the plan and the checker's reach decide.

The code also names the operators whose bodies are part of it (`note_inlined`). Nothing was found that needs this, as an edited operator marks its type and that marks whoever uses it; it stays because only it says so of the code itself.

### Tests

`kova test` does the same, with a file of its own: the tests, not the program's `main`, start the test image. A single file or directory selection has its own key. Several paths or a `--name` filter turn code reuse off.

- **Every test is in the image**, so that the list, the order and the count are those of a clean run. One that is as it was is there without its body: the slice has its head alone, from which its row is made (`checker/test_image.kova`), and its code is linked like any other. What it leads to is what its code names (`reach_kept_tests` in `checker/kept_code.kova`).
- **Whether a test ran before** is asked of the finished image, kept code included, and not of the index: `test_cache.kova` keys a pass by a digest of all code that the test leads to (`src/reach/`). The key is of what is linked, not of what should be: if stale code were taken as good, the old pass would be found for it. So a pass rests on `Program.stale_code` as much as the image does, and the lane `tools/incremental/test_passes.py` changes a test's outcome by each road that an edit has.
- **What the key can't see** is kept with the code. A test that leads to a function using a raw pointer keeps no pass, and nothing in the code tells that, so each definition says it of itself (`Made.raw_pointer`). What else decides how tests run is read from the finished image, or from the names that kept code has (`KeptCode.reads_own_file`).

## Names for an editor

A check can be asked what the names in given files mean (`CheckInput.names_of`): for each local and each function that is called or given, its place, its declaration and its type. Nothing else in a check uses these rows, and none are made unless asked for. What the checker keeps of a body anyway can't say it: that has no places, and there is none of a body with an error.

- **A slice takes every declaration of those files**, edited or not, as if it were stale (`slice_units`), and may be larger by their text. So the names come from bodies that are checked now. No index has names, and none can go stale: an earlier function of the same name in another file changes what an unedited line means, and the slice finds that by checking the line.
- **The rows are written by the walk that decides**, not looked up afterwards. A walk that is done again starts anew, and an instance of a generic body writes none, so each name has one row.
- After an error that ends the walk of a body, the names behind it are `unresolved`.

## When you change the checker

| You add | You also | What stops you if you don't |
|---|---|---|
| A question to the tables (`cells::Question`) | say what has to be edited for another answer (`answerer`, `checker/silent_questions.kova`) and how a slice knows that its answer is complete (`Answers.question`) | the compiler, for the second and for the list `QUESTIONS`; for the first the proof: a question it doesn't know stops it |
| A look at a type, a function or a name that the body's text doesn't have | nothing, if `slice/stale.kova` finds the body for it; otherwise a rule there | the proof |
| A place that says what a name means | note it there, if `naming` (`checker/name_rows.kova`): the walk that decides says it, never one that guesses | **nothing** for a name that isn't noted: it is `unresolved`; the `names` lane if a slice says another thing than a clean check |
| A property of a type that a body can meet without naming the type | make it a `TypeFact`, and work it out in `natures.kova` | the compiler |
| A look at a type's members | use `fields`, `list` or `variants`, or `list_for` with the fact that it works out | the proof, but for a `list_for` that names another fact than it works out: **nothing** |
| A field of `TypeRow` | say in `TypeRow.said` (`natures.kova`) whether it is part of what a type is | the compiler |
| A kind of declaration | give it an `index::Kind`, then look at each place that compares `kind()` in `src/slice` and `src/checker` | the compiler for the rows; **nothing** for those comparisons |
| A place whose types the tree doesn't name, as a new kind of statement | add them in `IndexDraft.values` | the proof |
| A pass over the package, before or after the bodies | give it a `PackagePass` and say in `tells_whole` why a slice says the same | the compiler, once it has one; the proof, for a pass that gives a message and has none (`cells::says`) |
| What the language calls or compiles for a value | nothing, if it belongs to the value's type or to what that holds (see below) | an edit in the lanes: `derived` in index_programs.py |
| A local in what the compiler writes for `serialize` or `deserialize`, or a question there | add its name to `WIRE_LOCALS` (`tables/wire.kova`): a function of the module takes it away though nobody names either, so the slice holds each of such a name, and one that comes or goes has the module's types made anew | a panic at its first use; for a question the proof, as those of a written function are its type's |
| A message that looks through a table | take a `Sought` from `cells::seeks` with the name that is looked for; each table that is looked through whole asks for one | the compiler |
| A message that looks at other files | the same: `files.sought`. One file by its number notes a question itself | the compiler |

The proof is a check with `KOVA_INTERNAL_RECORD_TYPES`, which the lanes make of every case: see [how it is tested](#how-it-is-tested).

A body that got no message must not ask anything that the first three ways don't cover: an unedited one isn't in the slice, so nobody asks in its place.

Where the table says nothing, the only guard is an edit in the lanes that shows the difference: add one to [index_programs.py](../../tools/incremental/index_programs.py) in the same change.

## How it is tested

[tools/incremental](../../tools/incremental/README.md) compares later checks with clean ones over written, generated and random edits: `python3 tools/incremental/reuse.py KOVA written --ways=index`. The clean checks of the cases and of those lanes set `KOVA_INTERNAL_RECORD_TYPES`. Then the compiler takes each question that a silent body asked, supposes an edit that changes the answer, and has `slice/stale.kova` itself say which bodies are stale: it stops at one that asked and isn't. What it can't know is whether that edit is all that can change the answer. It is only as good as the programs it sees, so `reuse.py KOVA itself` has it on the compiler's own sources, in about 4 minutes.

`reuse.py KOVA questions` plants what a later change may add, a question, a fact, a pass and others, in a copy of the compiler, and fails if one isn't stopped.

The lanes keep their indexes apart with `KOVA_INTERNAL_INDEX_DIR`, which names another directory, and ask for a clean run with `KOVA_INTERNAL_REUSE=off`. For looking at one check, `KOVA_INTERNAL_REUSE_REPORT=1` says on standard error what was checked again and why, and `KOVA_INTERNAL_REUSE_MIN=0` lifts the limits of size, so that a small program gets a slice.

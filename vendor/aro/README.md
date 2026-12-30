# Aro, vendored

Aro is a C front end written in Zig (upstream: github.com/Vexu/arocc, MIT). `kova` links it, prebuilt in the
[C reader](../cread/VENDOR.md), to read a package's [`c.h`](../../design/compiler/build.md#implementation).

Source: the copy Zig 0.17.1 ships, `$(zig env).lib_dir/compiler/aro`, taken whole: `aro.zig`, `aro/`,
`backend.zig`, `backend/`, `include/` (Aro's builtin headers). Left out: `main.zig` (Aro's command line) and
`assembly_backend*` (code generation). `LICENSE` is Zig's, under which the copy is distributed. Upgraded with
Zig: copy the new version over these files, then apply each patch below again.

Upstream Aro tracks Zig's master branch and has no tags, so the copy that matches the pinned Zig is the one to carry.

## C header reader

[`vendor/cread/source/build.sh`](../cread/source/build.sh) builds `libkova_cread.a` from this copy and the reader's sources beside it, with Zig 0.17.1. The compiler links the resulting [pinned archives](../cread/VENDOR.md), so nothing else needs Zig. The reader omits debug sections, and on Linux the archive keeps only the basenames of its members, so changing the checkout or cache directory does not change its bytes. Link it with the platform C driver; the archive includes Zig's compiler support.

The request supplies the target, header path, optional in-memory source, requested macro names and preprocessing inputs. The caller resolves the system include directories so the cache key and reader see the same search path. The reader owns its temporary storage and gives back one buffer to free with `kova_cread_free`. Header diagnostics are rows in that buffer, not a failure status.

The table starts with `KCR` and a one-byte schema version, then the target, ordered declaration maps, symbol names, source files and diagnostics. The encoding is shared with the cache and installed standard-library tables ([c_header_wire.zig](../cread/source/src/c_header_wire.zig), read by `src/c_table/wire.kova`): integers are little endian, slices have a `u32` count, and boolean, optional and union tags are one byte. Locations under the header directory are relative to it. The schema follows the serialized types in [c_header_table.zig](../cread/source/src/c_header_table.zig); change the version when changing their wire layout. A trace request appends a receipt at `table_len`, starting with `KCP` and its own one-byte schema version. It records the triple, native CPU inputs and system directory availability, plus any usable portability and ordered include observations. A profile-only request gathers the cache lookup inputs without preprocessing; the cache only publishes under a matching profile.

## Patches

Each is marked `kova:` in the code. `diff -ru LIB/compiler/aro vendor/aro` shows them all, where `LIB` is the `lib_dir` that `zig env` prints for Zig 0.17.1 (the files Kova adds and leaves out show too).

1. `aro/Attribute/Wip.zig`, `applyMode`: `__attribute__((mode(…)))` on an integer typedef (`QI`, `HI`, `SI`, `DI`,
   `TI`, `byte`, `word`, `pointer`) gives the integer of that width. Aro ignored it: glibc's `register_t`
   (`mode(__word__)`) had 4 bytes, not 8.
2. `aro/TypeStore.zig`, `alignof`: a vector type is aligned to its size, a power of two, at most 16 bytes, where
   GCC and Clang agree. Aro aligned it as its element.
3. `aro/Attribute/Wip.zig`, `applyDeclAttrsExtra`, and `aro/Attribute/Map.zig`: an asm label (`int f(void) __asm__("g")`) is kept as the
   declaration's `asm_label` attribute. Aro dropped it: glibc's `sscanf` is the symbol `__isoc99_sscanf`.
4. `include/stddef.h`, `include/stdarg.h`: honour glibc's `__need_*` protocol, as GCC's and Clang's do. Aro's
   declared every name, so `c.h` saw `ptrdiff_t` after `<stdio.h>` where the C compiler doesn't.
5. `aro/TypeStore.zig`, `printPrologue`: an enum of a fixed type (`enum e : unsigned char`) is written `enum e`,
   as C writes the type. Aro wrote `enum e: unsigned char`, which the side file's C can't parse.
6. `aro/TypeStore.zig`, `sizeofOrNull`: a float's size is a multiple of its alignment, as C's is. Aro gave x86-64's
   `long double` its 10 bytes of value, not its 16, so a struct that held one was laid out short.

7. `aro/Compilation.zig` and `aro/Preprocessor.zig`: optional Kova input trace for the shared `c.h` table.
   It observes original file bytes and failed include candidates. Pathname macros, aliases and unpinned
   time expansions tell Kova not to persist the result.
8. `include/stddef.h`: on Apple targets `max_align_t` is `long double` (8 bytes, aligned to 8), as Apple's Clang
   has it. Aro's struct of a `long long` and a `long double` gave it 16 bytes there.
9. `aro/TypeStore.zig`, `Type.Record.Layout`, and `aro/record_layout.zig`, `compute`: a record's layout keeps
   `natural_alignment_bits`, its alignment before its own alignment attribute (its fields' greatest as placed:
   Clang's unadjusted alignment), which AAPCS64 places a record by. Aro folded the attribute in first.
10. `aro/Diagnostics.zig`, `to_list.last`: ends the reading at a message the caller chooses, as at a fatal error. The
    reader stops at a header's first error: the rest were Aro's guesses after it, often a dozen for one missing `;`.
11. `aro/TypeStore.zig`, `type`: what stands for no type is `void`: the invalid type an expression has after an error
    in it, as in a macro such as `(*f())` whose call lacks an argument; the marker a nested declarator stands on until
    its outer part is read, which an attribute in `int (*__attribute__((vector_size(16))) f)(int)` asks about; and
    `__auto_type;`. `childType` of a type without parts, as a function's in `goto *f;`, is the invalid type. Each was
    undefined behaviour, which crashed `kova`.
12. `aro/Value.zig`, `realPart`, `imaginaryPart`, `add`, `sub` and `mul`, and `aro/Parser.zig`, `shouldEval` and
    `computeOffsetExtra`: an operand of a wrong or incomplete type, which has had its error, folds to no value. It was
    undefined behaviour, as in `&((struct s *)0)[1]` where the header only declares `struct s`.
13. `aro/Parser.zig`, `decl`, `paramDecls` and `directDeclarator`, and `aro/TypeStore.zig`, `Builder.finish`: a name
    that can only be a type is `unknown type name 'uint64_t'` wherever it stands, as in Clang. Aro said that `int` was
    assumed or that a `)` was missing, and took `void (*f)(uint64_t)` for a list of names, which only a function's body
    may follow.
14. `aro/Tokenizer.zig`, `next`, and `aro/Preprocessor.zig`, `IfContext`: an error at the end of a line, as after
    `#include` with no name, is on that line, and one of an unclosed comment or `#if` is where it opens. Aro gave the
    next line for the first, and the last line of the file for the others.
15. `aro/Preprocessor.zig`, `reconstructIncludeString` and `embed`: a name without its closing quote, as in `#include "x`,
    is `expected "FILENAME" or <FILENAME>`. Aro dropped its last character, so `"x.hh` could find `x.h`, and read past the
    buffer's end; `#embed "x` crashed. So did `#embed M` where `M` is `<x>>`, whose `>` isn't a token of its own.
16. `aro/Source.zig`, `lineCol`: on a line continued by a `\`, a place has the column and the text of its own line. Aro
    counted from the first continuation, so an error on the third line of a macro had the second's text.
17. `aro/Compilation.zig`, `generateBuiltinMacros`: `INTMAX_C` and `UINTMAX_C` take the suffix of `intmax_t`. Aro gave
    `intptr_t`'s, so for a target of 32 bits `INTMAX_C(1) << 40` was a `long`.
18. `aro/record_layout.zig`, `layoutBitFieldMs`, `layoutRegularField` and `compute`, and `aro/Parser.zig`, `recordSpec`:
    MinGW's records are laid out as by Clang 23, whose rules for bit-fields replace Aro's: `aligned` on one that shares a
    unit, `:0` under `#pragma pack`, a union's size and the least alignment of a number were wrong. An unnamed one has its
    place there too, not an invalid one, as calls need it. `tools/c_layout_tables.py` holds the reader to Clang.
19. `aro/Attribute/Wip.zig`, `applyCallingConvention`: on 64-bit Windows `__cdecl`, `__stdcall`, `__fastcall`, `__thiscall` and
    `ms_abi` name the one convention, which leaves a function's type as it is. Aro refused some, and wrote the others into
    the type's spelling, which C can't parse there.
20. `aro/Parser.zig`, `attribute`, and `aro/Preprocessor.zig`, `evalPragma`: for MinGW, `gcc_struct` and `#pragma ms_struct
    off` are errors. A warning would have left the record with Microsoft's bit-fields.
21. `aro/pragmas/pack.zig`: `#pragma pack(0)` is the default packing, and a `pop` too many changes nothing, as in GCC and
    Clang. Aro kept the packing before the first, and packed to 2 after the second.
22. `aro/record_layout.zig`, `twin`, `layoutFields` and `compute`, and `aro/TypeStore.zig`, `Type.Record.Layout`: on x86-64
    Linux a record of at most 16 bytes is laid out twice, by GCC's rules and by Clang's, and `disputed` says that they
    place a bit-field differently. A call passes such a record by what each eight bytes hold, so the two compilers' code
    may take it from different registers, and nothing in the header says whose the library is.
23. `aro/Parser.zig`, `decl` and `usesIntrinsics`: the body of a function that calls an intrinsic,
    which `include/immintrin.h` has none of, isn't read. The table needs its declaration alone, and the C compiler checks the body.
24. `aro/Compilation.zig`, `normalizePath`: on a Windows host a file's path is written with `/`, as elsewhere.
25. `aro/TypeStore.zig`, `signedness`: an enum has the sign of its integer. Aro took each as signed, so a cast to one
    without negative values, as `(SHSTOCKICONID)-1` of `<shellapi.h>`, was -1, not 4294967295.
26. `aro/Compilation.zig`, `findEmbed` and `getFileContents`: the input trace records failed searches and the
    whole file for `#embed` and `__has_embed`, even when the preprocessor takes only a prefix. A prefix
    of a file larger than the 64 MiB digest budget is read as requested, without a reusable trace.
    Embedded data need not be C source and does not enter the table of headers.

27. `aro/Attribute/Wip.zig`, `applyTypeAttrs`: a replacement type keeps the qualifiers of that declarator level.
    Otherwise nullability drops `const` from `char * _Nullable const *`, and `mode` and vector attributes lose it too.
    `aro/TypeStore.zig` separates nullability from a parameter name. `aro/Parser.zig` reads `_Atomic` after `*`
    as a qualifier even when the following declarator starts with `(`. Array parameter qualifiers
    inside brackets belong to the adjusted pointer, not its elements (`decayParam`).
28. `aro/Preprocessor.zig`, `aro/Compilation.zig` and `aro/Source.zig`: `#import` enters a file at most once,
    including the primary file, comparing file ids across links without changing the path used for includes.
29. `aro/Compilation.zig`, `FindInclude`: a quoted relative include within a framework inherits its umbrella
    for subframework lookup. `generateSystemDefines` defines the 16-byte compare-and-swap macro for cx16.
30. `aro/Parser.zig`, `usesIntrinsics`: also recognise Neon calls in inline bodies on arm64.
31. `aro/Parser.zig`: keep declarations inside a parameter list out of the enclosing declaration list,
    and reject a record definition nested inside a definition of the same tag.
32. `aro/Parser.zig` and `aro/Parser/Diagnostic.zig`: allow empty declarations and extra semicolons in records,
    `extern void`, and a flexible array as the sole field of a struct. Diagnose identifier lists outside definitions
    by naming the missing type, including in a function pointer cast. `aro/Attribute/Wip.zig` ignores `_Alignas(0)`.
    `aro/TypeStore.zig` rejects repeated signedness as GCC does, even on a native read.
33. `aro/Compilation.zig` defines `__SEH__` on MinGW. `aro/Tokenizer.zig` treats a NUL between tokens as whitespace;
    `aro/Preprocessor.zig` expands and checks `#ident` and `#sccs` string directives.
34. Reject named or qualified `void` parameters and unterminated strings in expressions (`aro/Parser.zig`),
    zero-byte vectors (`aro/Attribute/Wip.zig`) and duplicate macro parameters (`aro/Preprocessor.zig`).

Four builtin headers are Kova's: `include/arm_neon.h`, `include/immintrin.h`, under each name a program may include for some of the intrinsics,
`include/mm_malloc.h` and `include/cpuid.h`. They stand for the C compiler's own: a new Clang's are written with built-ins that Aro doesn't know.

Added: `build_options.zig` and `system_defaults.zig` (what Zig's build gives Aro: no Tracy, linker defaults
reading never uses), `builtin_headers.zig` (the builtin headers embedded in `kova`).

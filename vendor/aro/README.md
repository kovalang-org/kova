# Aro, vendored

Aro is a C front end written in Zig (upstream: github.com/Vexu/arocc, MIT). `kova` links it to read a package's
`c.h` (design/build.md, Implementation, row `c.h`).

Source: the copy Zig 0.17.1 ships, `$(zig env).lib_dir/compiler/aro`, taken whole: `aro.zig`, `aro/`,
`backend.zig`, `backend/`, `include/` (Aro's builtin headers). Left out: `main.zig` (Aro's command line) and
`assembly_backend*` (code generation). `LICENSE` is Zig's, under which the copy is distributed. Upgraded with
Zig: copy the new version over these files, then apply each patch below again.

Upstream Aro tracks Zig's master branch and has no tags, so the copy that matches the pinned Zig is the one
to carry.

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
   It observes original file bytes and failed include candidates. Pathname macros, aliases, external embed
   reads and unpinned time expansions tell Kova not to persist the result.
8. `include/stddef.h`: on Apple targets `max_align_t` is `long double` (8 bytes, aligned to 8), as Apple's Clang
   has it. Aro's struct of a `long long` and a `long double` gave it 16 bytes there.
9. `aro/TypeStore.zig`, `Type.Record.Layout`, and `aro/record_layout.zig`, `compute`: a record's layout keeps
   `natural_alignment_bits`, its alignment before its own alignment attribute (its fields' greatest as placed:
   Clang's unadjusted alignment), which AAPCS64 places a record by. Aro folded the attribute in first.

Added: `build_options.zig` and `system_defaults.zig` (what Zig's build gives Aro: no Tracy, linker defaults
reading never uses), `builtin_headers.zig` (the builtin headers embedded in `kova`).

# C object symbols and static archive receipt

On Linux x86-64 the generator builds a small C library twice with the reference
compiler and captures the joined object just before `ar`. The joined object is
an input, not a matched output. Kova stages a fresh archive through `ar`, then
the receipt compares all bytes, including the archive headers and symbol index.
It also checks the member names and payloads against `ar t` and `ar p`. A second
archive checks a GNU long name, odd-byte padding and three members in
non-filename order. Its inputs have different mode bits and mtimes between
recording and replay. Native macOS archive output and the preceding library
object join are not covered by this receipt.

ELF symbol rows use `readelf`'s table order, bindings and section indices.
`arm64-macho.hex` is a real object, captured with Clang 21 on Linux using
`clang -target arm64-apple-macos15 -fcommon -c names.c -o names.o` on:

```c
extern int imported;
extern int maybe __attribute__((weak_import));
int tentative;
int *strong = &imported;
int *weak_import = &maybe;
__attribute__((visibility("hidden"))) int hidden = 1;
__attribute__((weak)) int weak = 2;
```

Its expected symbols come from Go's `debug/macho` symbol table in file order.
Separate synthetic Mach-O rows test prebound and non-C names, an invalid string
offset, and empty and truncated inputs. ELF also has empty and truncated
witnesses. Each symbol comparison removes a whole row for its negative control;
archive, member and refusal comparisons remove a byte. A missing or refusing
archiver and an existing staging path are checked separately.

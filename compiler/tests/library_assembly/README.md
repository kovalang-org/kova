# Native Linux x86-64 library assembly receipt

The Zig compiler builds a public export twice: once with just the runtime and once with std math, a package C source and explicit link libraries. The Kova assembly code takes the checked module and pre-join objects, then creates and publishes its own archive, shared object and header. It compares those three files and the joined member byte for byte with Zig's. It also compares observed tool order and argument words, replacing only private path spellings. The mixed case has a constructor, weak and unreferenced definitions, and relocations to symbols that move in the table.

The pre-join objects are inputs, not matched outputs. Both programs root one public export from the emitted image; neither exercises a private-bridge root.

In two synthetic refusal controls, the archiver or shared linker writes a partial product and exits nonzero. The receipt checks the exit, stdout and stderr, verifies all three staging slots are empty, then attempts publication and checks that it fails without writing any final product. These controls do not count as Zig comparisons. Every comparison also refuses a truncated expectation.

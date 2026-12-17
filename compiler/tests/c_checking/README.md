# C names in checked bodies

`c_checking receipt IMAGE STD_DIR (DIR FACT_TARGETS)...` checks a recorded package that imports `c` the way the command does, and compares the result with the recording as rows. `IMAGE` is the install's `kova-runtime/std-prefix.image` and `STD_DIR` the `lib/std` it was written from: with the package's recorded type rows they make the check's type table, as `body_slice` makes it. Each `DIR` is one capture's `one` directory: `front-N.ksf`, `front-N.ksd` and `front-N.tsv` for each check the command ran, and `core-0.ksc` when the first check was accepted. A refused build runs two checks: the first stops at the first body with an error, the second checks every body; the driver replays each.

Per check it:

- reads the units as the command does (`checker::read_units`), numbers their headers (`checker::attach_headers`) and compares the count with the recorded header rows, and each unit's header slot (the `?u32` before the row's typed flag) with its recorded unit row. The tree before the slot is not compared: the unit writer writes no statements of a body read with its declaration, and a capture's unindexed read reads every body so.
- reads the package's `c.h` from the recorded `KCR` table (`c_table::decode`) into `checker::ForeignHeader`, makes each number of `c.h` the file reads a literal (`file_literals`), checks the file's constants, then each function body with the header (`BodyInput.c`). The names a body's read made literals go to the header directly; those its check used go in a job of the type table, published with the body. C record types named in signatures reuse their recorded keys.
- compares, byte for byte:
  - the diagnostics and edits with `front-N.tsv`;
  - for an accepted check, each checked body's function row with the row of `core-0.ksc` that has its body key (`seam::encode_function`). Fact ordinals come from the installed signature count and the declaration signature order, not the checked image. Every compared body must seal its fact packet. Packets from bodies that call C are counted separately from those that do not;
  - C record layout columns and the item or pointee of locally interned member types, at the slots assigned by the checker. The layout comparison includes field and member offsets, alignment and held members, but not reachability or the layout cache;
  - the header rows the check publishes (`checker::header_rows`: names and indirect bridges in first-use order, and externs for functions called or addressed, by symbol or, for definitions in `c.h`, the side file's wrappers) with the image's (`seam::encode_c_header` of both).

The only skipped root function rows are `accept.main` (the `try` statement), `pointers.main` (an ordinary Kova call with a nullable pointer parameter) and `handle_ok.main` (a handle constructor with a field initializer). `accept`, `pointers`, `borrow_ok`, `multi_ok` and `buffers_ok` each require exactly one std `Slice<u8>` equality row, skipped by its source-derived body key. The slice comes from stdout printing or a C byte-array argument. The receipt pins these reasons and keys before opening the checked image. It rejects missing skips, duplicates, other body failures and unmatched rows. Header equality cannot detect an omitted repeat use, so the receipt also checks that the skipped declarations contain no `c::` paths except the two literals rewritten before checking `accept.main`.

`programs/pointers` gives C's pointer parameters `null`, string literals and a string `#define` for a `const char *`, a `const uint8_t *` and a `const void *`, and numbers and a `bool`, as locals, literals and sums, C reads through a `const` pointer to them or a `const void *`; it calls `printf` with a format and a number, and with string literals (including a C string `#define`) and `null` among the extra arguments, and drops the pointer `name_of` returns on a line of its own. It also returns that pointer as `?Ptr<u8>`, passes it to `const char *` and `void *` (directly and from a parameter), and holds and passes a `?AnyPtr` returned from C, including as a variadic argument.

`programs/fresh` uses only scalar or void Kova signatures. It passes a C pointer result directly to a C call, itself nested in a call with a different pointer hint. Its scalar `keep` is called so the image includes a full checked-body row, including the formal slot for `_` before the parameter it reads. In addition to the recorded comparison, the receipt checks the same source without the installed prefix: neither pointer instance exists before checking, and the hint is interned before the result and both rows remain published after the body.

`programs/accept` calls `c.h`'s functions of numbers, defined in the header and in `sums.c`, as values and on lines of their own, with literal, local and nested arguments and a variadic one; converts through a typedef; and reads an enum constant and `#define`s of numbers, a float and a string as literals, in a constant and in bodies. `programs/reject` has a valid `export fn ping` with an unnamed `std::Io` parameter. Its other bodies exercise: a misspelled name (with the names near it, and with none), a constant called, a type as a value, too many arguments, a `i64` and a `bool` where an `i32` is taken, a call of a function that returns nothing as a value, a declaration with no prototype, a variadic `static inline` function, a `long double`, a typedef of a pointer, a C variable (from a body with and without a `#c(…)` mark), a function-like macro, a call with no `#c(…)` mark, an `__int128` constant, a number of `c.h` that doesn't fit, arguments with errors of their own checked before the call's, a number literal for a pointer to `void` and to a `bool`, a string for a pointer to `int32_t` and for one C writes through, a string with a NUL byte, a `u8` and a number literal for C's `char *`, a pointer to a `long double`, a string's error before a later argument's, a NUL byte in a variadic C string, a `Ptr<u8>` and a `?AnyPtr` passed for `const int32_t *`, and a call through C of the package's `export fn` that takes `io`, as a value and on a line of its own (the driver gives the checker each `export fn` whose last parameter is a `std::Io`; it doesn't check the export's other rules, which these keep).

`programs/records` compares a packed header layout, explicit record and member alignment, a flexible tail, held members, a self-pointer, nested pointers and arrays, and direct reads and writes of union fields. `programs/record_errors` compares bit-field reads and writes, misspelled tags and fields, argument diagnostics before the method error, and the overlapping borrow of two union fields. It also checks that an outer record conversion interns after its argument, that a record from a signature is reused, and that an erred body publishes while an out-of-slice array read abandons its body and type rows. `programs/record_sizes` compares the diagnostics at and above 2^50 bytes and checks that one byte below the limit is not refused.

`programs/borrow_ok` compares a writable scalar address and both read and writable whole-array item carriers, including their foreign-argument facts. An enclosing Kova call checks a scalar snapshot taken before a nested C write. The main body also borrows an inline C array field. `programs/borrow_err` compares permission before type mismatch, the missing-`mut` edits for `var` and `let`, and the operand error before an extra `mut`.

`programs/multi_ok` compares fixed C calls with distinct writable places, a scalar read beside a write to that place, disjoint C fields, and whole-array borrows. A later argument may write into a whole array that the outer call writes, and a completed call that returned a raw pointer does not keep its array borrowed. `programs/multi_err` compares duplicate writes, including to the same whole array, before operand errors. It checks which overlap is reported when two writes compete for same-call reads and when two nested writes compete with an earlier array read. It also compares permission and type errors on the second argument.

`programs/buffers_ok` compares whole read-only and writable C record operands and buffer ranges, including a computed bound. `programs/buffers_err` compares overlapping ranges, an earlier read across a later C write, and a writable list range whose items a later Kova call could move. It also compares operand errors: a missing `mut` takes precedence over a wrong item type, and a wrong writable item type takes precedence over a wrong bound. Computed ranges hold their backing place; two ranges of one array are not treated as separate places. Competing later writes are compared in operand order. Deleting any of these diagnostic rows breaks equality.

`programs/handle_ok` compares three bodies passing a handle parameter's direct pointer field in place: a `const uint8_t *` read, a variadic argument, and a call passing the same field to both `const uint8_t *` and `void *` alongside a separate `mut` argument. Each writing body must count its call as a change to the `mut` parameter. `programs/handle_err` compares the read-only parameter and receiver diagnostics, a pointer type mismatch that takes precedence over the change check, and both const and variadic arguments held across a later borrow of the handle. Removing any of these diagnostic rows must break the comparison.

`programs/fn_ptr` compares imported function addresses, inferred and typedef-annotated locals, non-null reads inside positive guards, and scalar `ptr::call` statements and expressions. Nested calls through typedef-equivalent signatures share a bridge. Plain `char` and `uint8_t` get separate bridges even though both take a Kova `u8`. The function and sealed facts must match, and deleting a bridge refuses the header comparison. `programs/fn_ptr_errors` compares calls before and after guards, wrong arity or argument type, an unmarked call, and a different calling convention in both an assignment and an indirect call. Deleting a diagnostic for any of these rules breaks equality.

Not in this receipt: a body read late (`body_literals`: the receipt reads every body with its declaration), addresses and calls of `export fn` types, explicit `mut` borrows in variadic calls, indirect writable places reached by indexing or a place-returning call, C pointers borrowed by address, handle pointers reached through nested places or used outside a direct C argument, nested C pointer result types (pointers to pointers), variadic arguments other than numbers, string literals, raw pointers or `null`, anonymous members, field macros, C records passed or returned by value, callbacks, non-scalar or variadic function pointers, typedefs in declaration signatures, other narrowing forms, exports, and a name first used without declaring and upgraded later (only a function pointer's adapter uses a name so; `symbols` checks the journal's upgrade rule).

Captures come from the shared store of a main commit's install (`tools/selfhost/fixtures.md`). Build the driver with that install. From the repository root, with `main` that commit and `install` its stored install directory:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/accept "$work/accept"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/reject "$work/reject"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/pointers "$work/pointers"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/fresh "$work/fresh"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/records "$work/records"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/record_errors "$work/record_errors"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/record_sizes "$work/record_sizes"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/borrow_ok "$work/borrow_ok"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/borrow_err "$work/borrow_err"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/multi_ok "$work/multi_ok"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/multi_err "$work/multi_err"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/buffers_ok "$work/buffers_ok"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/buffers_err "$work/buffers_err"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/handle_ok "$work/handle_ok"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid --release compiler/tests/c_checking/programs/handle_err "$work/handle_err"
python3 -B tools/selfhost/seam_fixtures.py --main $main compiler/tests/c_checking/programs/fn_ptr "$work/fn_ptr"
python3 -B tools/selfhost/seam_fixtures.py --main $main --invalid compiler/tests/c_checking/programs/fn_ptr_errors "$work/fn_ptr_errors"
stash=$PWD/vendor/kstash/linux-x86_64
CC="cc -L$install/lib -L$stash" CPATH="$install/include:$stash" \
    "$install/bin/kova" build --release compiler/tests/c_checking
compiler/tests/c_checking/kova-out/release/c_checking receipt "$install/bin/kova-runtime/std-prefix.image" lib/std \
    "$work/accept/one" twice_plus,dropped,wider "$work/reject/one" - \
    "$work/pointers/one" greeting_length,read_through,defaulted,forwarded "$work/fresh/one" main \
    "$work/records/one" main "$work/record_errors/one" - "$work/record_sizes/one" - \
    "$work/borrow_ok/one" write_one,write_bytes,write_pair,main "$work/borrow_err/one" - \
    "$work/multi_ok/one" scalars,arrays,main "$work/multi_err/one" - \
    "$work/buffers_ok/one" fields,buffers,main "$work/buffers_err/one" - \
    "$work/handle_ok/one" inspect,change,extra "$work/handle_err/one" - \
    "$work/fn_ptr/one" main "$work/fn_ptr_errors/one" -
rm -r -- "$work"
```

`python3 tools/test.py fast` runs it (`receipt.toml`) on the install it builds `compiler/` with.

Each fixture directory is followed by the comma-separated names of bodies whose sealed fact packets must match, or `-` if none. The required bodies call C except `records.main`, which accesses fields of C records. The required packets cover record field projections and, for C calls, foreign copies, null and raw pointers, scalar snapshots and writable addresses, read-only and writable array items, and static-string borrows in source argument order. Each required comparison must refuse a tampered fact template. `borrow_err` also checks that deleting an edit breaks diagnostic equality. `multi_err` does the same for a row of each overlap and deferred-read diagnostic.

# Deep expression walk

The fixture covers one path through the checker and lowering: the left spine of an eager scalar `+%` / `-%` expression with `u64` parameters on the right. `checker/engine_operators.kova` checks the left operand before the non-literal right operand; `core/translate.kova` emits the binary operation after both operands. A byte per right leaf encodes the operator and parameter in the parsed shape. The checker appends a typed row (the type is always `u64`); lowering consumes those rows in order. The executable reports their count, an order digest and the result. The bad-name fixture checks both name sites even after the left fails; lowering does not run on a failed check. This is a slice, not the compiler's parser, type rules, facts, or graph emitter.

- `explicit`: an 8-byte resume index on a reusable heap list.
- `caller`: plain recursion without an entry handoff (negative control).
- `fixed`: plain recursion in one existing 8 MiB I/O task.
- `joined`: a joined I/O task every 32 levels, passing the same mutable borrow.
- `sized`: plain recursion in a C-created 64 MiB pthread per walk, joined before returning. This prices a stack size in isolation; it is not a runtime API or a low-stack handoff. It does not register the pthread's guard with Kova's panic reporter.

From the repository root, with a Zig-built `kova` in `KOVA` and a dedicated scratch directory in `work`:

```sh
"$KOVA" build --release --out-dir="$work/pilot" compiler/pilots/deep_input
"$KOVA" build --release --out-dir="$work/fmt" compiler
python3 compiler/pilots/deep_input/check.py "$KOVA" "$work/pilot/deep_input" "$work/case" \
  --formatter "$work/fmt/kova_format" --llvm
```

`--llvm` compares the ordered Core arithmetic rows in the development LLVM text as well as the native executable's value. It stops before calling Clang or linking. `--formatter` compares the port with Zig on the last accepted call depth, the first refused one, recovery through 100,000 parentheses and formatting a 100,000-field spine. The field fixture is syntactically valid but ill-typed.

To check front-end entry on a 128 KiB stack, in a scratch copy of `compiler/` rename the formatter command's `main` to `format_main` and add this entry:

```kova
fn main(args: []String, io: std::Io) u8 {
    let status: u8
    taskgroup (io) {
        status = spawn format_main(args, io)
    }
    return status
}
```

Build that copy too. Pass its executable as `--tiny-formatter` to check the same front-end bytes with the fresh task. No production compiler or runtime change is needed. The checker harness sets a 128 KiB soft stack limit on the Zig commands and pilot children except for the normal-stack controls.

For costs, run `deep_input MODE "$work/case/input.tape"` under the same limit, using `perf stat -e instructions:u` and `/usr/bin/time` on Linux, or `/usr/bin/time -lp` on macOS. With `pages` as the last argument the pilot uses `mincore` to sample the resident pages in the walk's address span, summed over its suspended segments, separately for the two walks. Time without `pages`. For stack limits use larger tapes of `acdb` repeated; a failing sized pthread can simply fault. The pilot reads up to 4 MiB of tape.

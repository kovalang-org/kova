---
id: syntax
title: Syntax and Formatting
section: language
summary: Layout and newlines, naming and shadowing, let/var/const, literals, operators and required parentheses, comments, the formatter
aliases: [grammar, keywords, reserved, literals, operators, precedence, parentheses, comments, formatting, fmt, let, var, const, naming, casing, shadowing, semicolon]
section_aliases:
  operators: ["increment", "power"]
  naming: ["shadowing"]
  bindings: ["discard", "unassigned"]
  formatting: ["format"]
---

# Syntax and Formatting

- [Layout](#layout): Newlines end statements; braces enclose blocks.
- [Naming](#naming): Use `snake_case` for names and capitalised type names.
- [Bindings](#bindings): Choose `let`, `var` or `const`; write types where required.
- [Literals](#literals): Give untyped literals a type by context or annotation.
- [Operators](#operators): Use parentheses where Kova does not mix operators.
- [Comments](#comments): Write line comments with `//`.
- [Formatting](#formatting): Dev checks format files in place; release checks report edits instead.

## Layout

- A file is imports first (`import-placement`), then top-level declarations: `const`, `struct`, `enum`, `type`, `interface`, `fn`, `iterator`, and `test` (only in `*.test.kova` files). No top-level code and no mutable globals (`top-level-var`).
- No semicolons, one statement per line. A newline ends a statement unless inside parentheses, brackets or a braced literal.
- To continue an expression, wrap it in parentheses. A line starting with an operator or `.` does not continue the line above.
- `{` goes on the header line (`fn`, `if`, `for`, `match`, ...); `else` goes on the line of the `}` before it.
- Of expressions, only a call can stand as a statement: `n == 7` alone is `unused-value`.
- A function that returns nothing has no return type; one that may fail writes the error type alone, `!E`. There is no `void`: as a return type it is `void-return`, whose fix removes it, and elsewhere `void-type`; C's `void*` is `AnyPtr`.

## Naming

Casing is enforced (`naming`, with the renamed spelling as the fix):

| Kind | Rule | Examples |
|---|---|---|
| Types, type parameters, enum variants | Capitalised, no two capitals in a row, no `_` | `HttpClient`, `T`, `Shape.Circle` |
| Constants | `SCREAMING_SNAKE_CASE` with two adjacent capitals or a `_` | `MAX_CONNS`, `PI`, `u64.MAX` |
| Functions, locals, parameters, fields | lowercase `snake_case` | `read_all`, `retry_count` |
| Files (`file-name`) | lowercase `snake_case` | `word_count.kova`, `lru.test.kova` |

- A constant named like a type, such as `X` or `A1`, is rejected. Module directories and file suffixes: `kova doc modules#file-names`.
- No type is named `String`, `List`, `Map`, `Set` (`builtin-name`), `Option`, `Result` or `Box` (`reserved-name`).
- `::` follows a module (`fs::FileReader`); `.` follows a type or a value (`List<u8>.new()`, `xs.len()`); `->` replaces `.` for a call that may change the value (`xs->push(x)`, `missing-arrow` if absent). A development check writes the arrow for you; `--release` reports it instead. Use `.` for fields and constants (`arrow-field`), even on a `mut` value.
- `io`, `io_*`, `cpu` and `cpu_*` are reserved for capability bindings (`reserved-name`); `io_buffer` is not a name for an ordinary buffer. See `kova doc io#capabilities`.
- **No shadowing** (`shadowing`): a local, parameter or `for` binding can't reuse the name of a visible local or parameter, or of a function of its module. A local may share an imported module's name: `let path: String = path::clean(raw)`.

Reserved words, which can't name a field or a local (`reserved-word`): `fn` `let` `var` `const` `struct` `enum` `interface` `implements` `extends` `import` `pub` `export` `packed` `indirect` `unsafe` `test` `if` `else` `match` `for` `in` `break` `continue` `return` `try` `lock` `as` `become` `unreachable` `mut` `own` `null` `true` `false` `Self` `panic` `debug_print` `taskgroup` `spawn` `hold` `iterator` `yield`. `type` is not reserved. A C field can still be read using its C spelling, even if the name is a keyword (`kova doc c-abi#c-fields-and-unions`).

## Bindings

| Form | Meaning |
|---|---|
| `let x: T = v` | Binds once. Deeply immutable: neither `x` nor its fields change (`assign-let`) |
| `let x: mut T = mut place` | A writable view of a place another name owns (`kova doc ownership#views`) |
| `var x: T = v` | Mutable storage. Needs a starting value (`missing-value`); can't hold a view (`view-var`) |
| `const NAME: T = v` | Top level only (`local-const`), type always written, value fixed at compile time |

- `let mut x` is `let-mut`: use `var`. Parameters can't be assigned (`assign-parameter`).
- There is no `:=` (`short-decl`): `x := v` is `let x = v`, or `var x = v` when `x` changes, and `x = v` when `x` is declared already. A call gives one value: Go's `x, err := f()` with `if err != nil { return err }` after it is `let x = try f()`. An `if` has no statement before its condition: Go's `if x := v; x > 0 {` is the `let` on the line before the `if`, and `if err := f(); err != nil { return err }` is `try f()`.
- An assignment changes one place (`multi-assign`): Go's `a, b = b, a` is `mem::swap(mut a, mut b)`, or `xs->swap(i, j)` for two items of one list. A `return` gives one value (`multi-return`): Go's `return v, nil` of a `T!E` is `return v`, `return 0, err` is `return err`, and several values are a struct.
- Go's declarations get Kova's, one error each: `func` is `fn` (`fn-form`), and a receiver `(p *P)` is `(p: P)`, or `(p: mut P)` with `->` before the name where the body changes `p`. A type follows its name and `:` (`type-colon`): `n int32` becomes `n: i32`, and `a, b int32` becomes `a: i32, b: i32`. A function returns one value (`multi-result`): Go's `(T, error)` is `T!E`, `(T, bool)` is `?T`, others a struct. `type P struct {` is `struct P {` (`type-declaration`). A `const (` group is one `const` a line, or an `enum` for `iota` (`const-block`). `[]u32{1, 2}` is `[1, 2]` (`list-literal`); `make([]uint32, n)` is `List<u32>.filled(n, 0)`, and `make(map[K]V)` is `Map<K, V>.new()`. `switch x := v; x {` is the `let` on the line before `match x {` (`short-decl`). A file has no `package` line (`package-line`).
- A `let` may be declared with its type and no value, then assigned once on every path that reaches a read (`unassigned` otherwise). The assignment gives it its value as `let x: T = v` does: plain data copies; an owner named without `own` gives a read-only view.
- `_` discards in a pattern or parameter. It binds no value, so using it as an expression is `unknown-name`, not a typed hole.
- `let _ = f()` is `discard`: call `f()` on its own line. A `T!E` result can't be dropped (`dropped-error`).
- A `const` value is literals, operators, number conversions and other constants, no calls (`constant-value`), but an empty `List`, `Map` or `Set`, `List<u32>.new()`, which allocates nothing. Its type is a number, `bool`, `String`, `std::Duration`, a plain-data struct or enum, an array of those, or an empty `List`, `Map` or `Set` (`constant-type`). A struct or variant literal gives constant values for its fields, as in `const ORIGIN: Point = Point{ x: 0, y: 0 }` or `const DEFAULT_OP: Op = Op.Add`.
- Unused locals and `var`s that never change are warnings in a dev build and errors with `--release`.

An item of a constant array is available for the life of the program, including through a `let` view of that item.

```kova error[unknown-name]
pub fn missing_value(n: u8) u8 {
    return n + _
}
```

## Literals

| Kind | Forms | Notes |
|---|---|---|
| Integer | `1_000_000`, `0xFF`, `0o644`, `0b1010` | No leading zero (`bad-literal`); `-128` fits `i8` |
| Float | `1.5`, `2e9`, `1.5e-3` | A digit on each side of `.`, lowercase `e`, no suffix |
| Duration | `250ms`, `2min`, `-5s` | Whole number and unit `ns` `us` `ms` `s` `min` `h`; a `std::Duration` with no import |
| Character | `'a'`, `'\n'`, `'\x41'` | One byte, a `u8` |
| String | `"..."`, `"""` fence | Escapes `\n \r \t \0 \\ \" \' \xNN \u{1F600} \${`; `${expr}` interpolates. No octal: ESC is `\x1B`, not `\033`; a NUL before a digit 0 to 7 is `\x00` |
| Raw string | `r"..."`, `r#"..."#`, `r"""` fence | No escapes and no `${expr}`: `r"\d+"` is `"\\d+"` |
| Other | `true`, `false`, `null`, `[a, b, c]` | `null` needs an optional type from context (`untyped-null`) |

- An integer literal has no default type (`untyped-literal`): it takes one from an annotation, a parameter, the other operand, or a conversion `u32(5)`. `for i in 0..<16` counts in `usize`. A float literal defaults to `f64`.
- Literal arithmetic that can't fit its type is `literal-range`: `let x: u8 = 200 + 100`.
- An array literal is typed by context or a conversion: `[_]u32([5, 1, 4])`.
- A `"..."` string ends on its line: `kova doc strings#multiline-strings`.

```kova error[untyped-literal]
pub fn retry_limit() u32 {
    let n = 5
    return n
}
```

## Operators

Tightest first:

| Level | Operators | Notes |
|---|---|---|
| Postfix | `f(x)` `xs[i]` `.` `->` | |
| Prefix | `-x` `~x` `!x` `try` | `try f() + 1` adds to the value; `!a == b` is `(!a) == b` |
| Multiply | `*` `/` `%` `*%` | |
| Add | `+` `-` `+%` `-%` | `+%` `-%` `*%` wrap (`kova doc types#numbers`) |
| Compare | `==` `!=` `<` `<=` `>` `>=` | `a < b < c` is `chained-comparison` |
| And | `&&` | Short-circuits |
| Or | `\|\|` | Short-circuits |
| Default | `??` | `a ?? b`: `b` when `a` is null; short-circuits |

Parentheses are required:

- `??` beside another binary operator or `??`, or as a range bound (`mixed-default`): `(a ?? 0) + 1`.
- `&` `|` `^` `<<` `>>` beside a different binary operator (`mixed-bitwise`): `(cp >> 6) & 0x3F`. `a | b | c` needs none.
- `&&` beside `||` (`mixed-and-or`): `(a && b) || c`.
- The formatter parenthesizes a binary range bound: `(a + 1)..<n`.

- Every arithmetic and bitwise operator has an assignment form (`+=`, `+%=`, `<<=`, ...).
- No `++`/`--` (`increment`), `**` (`power`), ternary (`ternary`), `===`/`!==` (`strict-equal`), or `and`/`or`/`not` (`word-operator`).
- Operands and arguments evaluate left to right, and so do the two sides of an assignment, `=` or compound: `xs[i()] = v()` calls `i` first. `=` finds the item and checks its index only after the right side has run; `+=` reads the item before it, too. Where a call hands out the place, as in `tree->at(i()).n = v()`, the right side runs before that call and its arguments.

```kova error[mixed-default]
pub fn next_id(last: ?u32) u32 {
    return last ?? 0 + 1
}
```

## Comments

- `//` to the end of the line; no `/* */`.
- Doc comments are `//` lines directly above a `pub` declaration or its marks. In a module's primary file (`<module>.kova`, `lib.kova` or `main.kova`), the last `//` block before the first `import` or declaration, set off from a declaration by a blank line, documents the module; blocks above it, as a licence header followed by a blank line, are not documentation. A block starting `Copyright`, `SPDX-License-Identifier` or `Licensed` is a licence header, never the overview.

## Formatting

One layout, no options. Dev `kova check`, `test`, `run` and `build` format each file and rewrite it (`formatted  <file>`).

- 100 columns, 4-space indent, no column alignment, two spaces before a trailing comment.
- Comment lines are filled to 100 columns like a paragraph: write them at any length. Blank `//` lines, lists, indented or fenced text, tables, a licence to the end of its comment and code commented out keep their lines; so does a trailing comment. `Word:` starts a paragraph.
- Blocks always break; struct and enum declarations have one field or variant per line.
- A `match` breaks across its outer braces. An arm with one simple statement that fits stays inline; a multiline or compound arm uses braces.
- When a call has just one argument and it is a multiline array literal, `([` and `])` stay together. Long expressions break before operators, inside parentheses when needed to continue the expression.
- A list stays on one line when it fits, with no trailing comma; broken, one item per line, each with a comma.
- After formatting, the checker fills in missing `->`, `mut` and `own` marks it can determine (`kova doc ownership#modes`). It checks the result before reporting any remaining errors.
- After a dev check finds no errors it writes each missing `let` and `var` type (`typed  <file>:<line>:<column> <type>`), unless the value, after `try`, starts with that type (`User.new(name)`, `List<u8>.new()`, `u16(n)`) or is a string or `bool` literal.
- A converted literal moves into the type: `let z = u8(5)` becomes `let z: u8 = 5`.
- With `--release`, Kova does not automatically reformat sources, fill in marks or add local type annotations: an unformatted file is a `format` error and a missing required annotation is an `untyped-local` error. `kova check --apply=code,...` explicitly applies source edits for the named diagnostic codes, even with `--release` (`kova doc cli#dev-and-release`).

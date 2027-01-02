# Literals, operators and expressions

Part of the [design brief](README.md). Related: [Errors](errors.md) (`try`, `!` in types).

- **Number types are `u8`, `u16`, `u32`, `u64`, `i8`, `i16`, `i32`, `i64`, `usize`, `isize`, `f32` and `f64`.** An index or a length is a `usize`. `usize` and `isize` have the width of a pointer on the target.
- **`u128`, `i128`, `u256` and `i256` are number types too (planned).** They have what `u64` and `i64` have: literals, checked, wrapping and bitwise operators, shifts, conversions, constants, text, byte order and the [numeric constraints](#numeric-constraints). An index or a length stays a `usize`. Money in 38-digit decimals and 128-bit ids fit 128 bits; Ethereum's token amounts are 256-bit numbers; cryptography on 64-bit words needs 128-bit products and sums. They are built in, not `std` types, because such code is mostly literals, `%`, shifts, and wrapping and bitwise operators, which [declared operators](#declared-arithmetic-operators) leave out.
  - `std::math` gets `mul_div(a, b, c)`, which is `a * b / c`, and `mul_mod(a, b, m)`, which is `a * b % m`. Neither overflows in the product: that of two `u256`s takes 512 bits.
  - `u128(a) * u128(b)` is the whole product of two `u64`s. `math::widening_mul` and `math::Product` go once it compiles to the same instructions.
  - In a C signature, `u128` and `i128` are `__int128`, on targets whose C has it. C has no common 256-bit type, so a `u256` crosses as `[4]u64`.
- **A number literal takes the type its context asks for**, as in `var pos: usize = 0` and `var val: f64 = 0`. An integer literal is decimal, hex (`0xFF`), octal (`0o644`) or binary (`0b1010`), and may group its digits with `_`, as `1_000_000`; a literal with a fraction or an exponent, `1.5` or `2e9`, is a float. A decimal literal has no leading zero: C reads `007` as octal, so it doesn't compile. Octal exists for permission bits, written as Go, Rust, Zig, Python and JavaScript write them. A `-` written directly before a literal is part of it, so `-128` fits an `i8`.
- **A float literal that nothing gives a type is an `f64`; an integer literal has no default.** `let r = 0.5` and `var sum = 0.0` are `f64`s, as in every language the writer knows. `let x = 5` doesn't compile, and the error names `let x: u32 = 5` or `u32(5)`: the width a program wants differs by job (an index, a count, a byte), and the languages disagree. The one place an integer takes a type unwritten is a range loop's counter ([Control flow and forms](control-flow.md)).
- **A conversion types the whole constant expression inside it, and arithmetic on integer literals alone is checked as the program compiles, wherever a type reaches it.** `u8(255 - 44)` compiles and says where the number came from; `u8(300)`, `let x: u8 = 200 + 100`, `f(200 + 100)` for a `u8` parameter and `const LIMIT: u8 = 200 + 100` don't: each would fail its overflow check on every run, a panic the compiler can prove ([Principles](README.md#principles)). Each step is worked out in the type, as the program would run it, so `u8(200 + 100 - 100)` doesn't compile either, where Go's exact constants give 200. The expression is evaluated to check it, never replaced by its value.
- **An array literal takes a type the same two ways:** `let xs: [_]u32 = [5, 1, 4]`, or `[_]u32([5, 1, 4])` where there is no binding to annotate, as `for x in [_]u32([5, 1, 4])`. `_` is the length of the literal it types, so a table isn't counted by hand: `const PRIMES: [_]u32 = [2, 3, 5, 7]`. It stands only in a `let`, `var`, `const` or such a conversion, and only as the outer length (`[_][2]u8`, not `[_][_]u8`). `[N]T(x)` takes a literal only: converting an existing array is a loop.
- **A span of time has a literal: a whole decimal number and a unit, `ns`, `us`, `ms`, `s`, `min` or `h`**, as `250ms`, `2min`, `1_500ms`. It is a `std::Duration` ([Clocks](effects.md#clocks)) wherever it stands, and needs no `import`. A fraction (`1.5s`) and `m` for minutes don't compile; the errors give `1500ms` and `2min`. `-5s` is one literal, as `-128` is.
- **The escapes in string and character literals are `\n`, `\r`, `\t`, `\0`, `\\`, `\"`, `\'` and `\xNN` for one byte.** A string also takes `\u{1F600}` for a code point, stored as UTF-8, and `\${` ([Strings and slicing](strings.md)). Ordinary `"…"` ends on the line it starts on; a `"""` fence holds text over several lines.
- **There are no octal escapes, and `\0` with an octal digit after it doesn't compile** (`bad-escape`). `"\033[0m"`, the terminal's colour reset, is what C, Go and Python writers type; read as `\0` and text it would print a NUL and `33[0m` with no error. The fix is the same byte in hex, `"\x1B[0m"`. `\0` alone, or before anything else, is a NUL; one before an octal digit is written `\x00`.
- **A conversion between number types is written `T(x)`**, as `f64(count)` and `usize(b - '0')`. Nothing converts by itself, not even a `u8` to a `u64`. A value the new type can't hold fails a check, and a float converted to an integer drops its fraction. This is the one place a type is called: a struct is made by a literal or by a function on its type. A conversion to the type the value already has compiles, as it must where a C typedef is a `u32` on one target and a `u64` on another.
- **A `bool` converts to any integer type: `T(b)` is 1 for `true` and 0 for `false`**, as Rust's `b as usize` and Zig's `@intFromBool(b)`. Branchless code adds a comparison's result: `std`'s sort partitions by `first +%= usize(before)`, and the `if` form compiled to a branch that doubled the time to sort random items (847 ms against 408). A `bool` converts to nothing else (`f64(u8(b))` for a float), takes part in arithmetic only converted, and a number becomes a `bool` by a comparison, `n != 0`.
- **A `T` is accepted where a `?T` or a `T!E` is expected.** `return x`, `return null` and `return ParseError.UnexpectedEnd` need no wrapper, and a `u32` can be passed for a `?u32` parameter. A `T` or `null` is accepted where a `?T!E` is expected.

Operators, tightest first:

| Level | Operators | Notes |
|---|---|---|
| Postfix | `f(x)`, `xs[i]`, `.`, `->` | |
| Prefix | `-x`, `~x`, `!x`, `try` | `try` takes the call that follows it, so `try tree.eval() == 5` compares the unwrapped value. `!a == b` is `(!a) == b` |
| Multiply | `*`, `/`, `%`, `*%` | |
| Add | `+`, `-`, `+%`, `-%` | |
| Compare | `==`, `!=`, `<`, `<=`, `>`, `>=` | They don't chain: `a < b < c` doesn't compile |
| And | `&&` | |
| Or | `\|\|` | |
| Default | `??` | In parentheses beside any other operator: `(a ?? 0) + 1` |

- **Float arithmetic is IEEE under the [default floating-point controls](c-abi.md#floating-point-controls) and has no checks**, where integer arithmetic panics. `/` by zero gives an infinity or NaN and an overflow an infinity, as in every language the writer knows; a check on every float operation would cost [goal 4](README.md#goals). `%` on a float is the exact remainder with the sign of its left side, C's `fmod`: one meaning of `%` for every number, as in Rust, JavaScript, Java and C#. A float literal rounds to the nearest value of its type (`1e-400` is 0) and doesn't compile only where it rounds to an infinity; an `f64` converted to an `f32` fails its check only there too. A float prints as the shortest decimal that reads back, with a `.` or an exponent: `5.0`, `1e300`, `-0.0`, `nan`. A `match` and a range don't take floats.
- **Floats are in `std::Order` and `std::Equality`, by IEEE `<` and `==`**: NaN is ordered with nothing, and `NaN != NaN`. So `math::max` takes two `f64`s and a sort takes floats; a comparator that isn't a strict weak order still leaves every item once ([Sorting](collections.md#sorting)). Rust's floats, only partly ordered, would need a second name for each float version, as named functions can't be overloaded. A float has no `std::Hash`: NaN couldn't find itself as a key.
- **The NaN test has one spelling, `math::is_nan(x)`.** A float compared with itself (`x != x`, `x == x`, `x <= x`, `x >= x`) and a comparison with `f64.NAN` don't compile, and their errors name `math::is_nan`. A NaN result's payload bits and sign are unspecified and may differ between builds and backends, as in Rust and WebAssembly: fixing them would cost every float operation, and x86 and arm64 already pick differently. For `f32` and `f64`, `x * 1.0` and `1.0 * x` may give `x` unchanged. If `x` is a signalling NaN, the result may stay signalling in one build and be quiet in another.
- **A value that isn't finite has one spelling, its name.** A constant expression whose result is an infinity or NaN, as `1.0 / 0.0` or `0.0 / 0.0`, doesn't compile, and the fix writes `f64.INF`, `-f64.INF` or `f64.NAN`; so does a constant conversion that fails its check. The compiler checks these expressions even in builds that do not fold them. With a nonconstant `x`, `x / 0.0` compiles.
- **Numeric `-x` needs a signed integer or a float.** On an unsigned value it would be wrong for every value but zero, so it doesn't compile; on a numeric type parameter it needs `std::Signed` ([Numeric constraints](#numeric-constraints)).
- **There is no `++`, `--` or `**`.** Each doesn't compile, and the error names `x += 1`, `x -= 1` or `math::pow(x, y)` ([`std::math`](#stdmath)). In C, `--x` is a decrement; here it would silently give `x` back, so a negation of a negation is written `-(-x)`.
- **The boolean operators are `&&`, `||` and `!x`**, as in C, Rust and Go; `and`, `or` and `not` don't compile. `&&` and `||` evaluate their right side only when the left doesn't settle the result. A `&&` beside a `||` needs parentheses, which C, Rust and Go don't ask for: the reader gains.
- **`!` before an expression is "not"; `!` between two types is an error union.** The two never meet, because one is in an expression and the other in a type.
- **The bitwise operators are `&`, `|`, `^`, `~`, `<<` and `>>`, on integers only, and have no precedence level: beside a different binary operator they need parentheses**, as `(cp >> 6) & 0x3F`; a run of one, `a | b | c`, needs none. In C, `a & b == c` is `a & (b == c)`. On two `bool`s, `&` and `|` don't compile and the error names `&&` and `||`. A shift by the type's width or more, or by a negative amount, fails a check; bits shifted out are dropped, and `>>` on a signed integer keeps the sign.
- **The amount of a shift has the type of the value shifted**, as both sides of built-in numeric operators have one type: `h << u64(n)`, and a literal amount takes the type, `cp >> 6`. It is the strictest reading, so loosening it to any integer type, as Rust and Go take, breaks no program; the dry run wrote it this way unprompted.
- **Integer `/` drops the fraction, and `%` takes the sign of its left side**, as in C. `+%`, `-%` and `*%` wrap where the plain operator would fail the overflow check (Rust's `a.wrapping_add(b)` is `a +% b`); they take integers only.
- **Arithmetic on input the program doesn't trust uses the checked forms:** `math::checked_add(a, b)`, `checked_sub`, `checked_mul` and `checked_div`, generic over `std::Integer`, return a `?T` that is `null` where the operator would fail its check, and `T.checked(x)` does the same for a conversion, `u8.checked(n)`. `T.checked` is on the integer types and `f32` (null where a finite `f64` rounds to an infinity), so a decoder turns an out-of-range value into its own error; there is no `f64.checked`, as `f64(x)` never fails. The checked functions don't compile on floats, whose arithmetic has no check to fail, and `T.checked` doesn't compile on a literal, whose value is known.
- **A number type's constants are in capitals, as every constant is** ([Names](modules.md#names-calls-and-modules)): every integer type has `T.MIN` and `T.MAX`; `f32` and `f64` have `INF`, `NAN`, `MAX` (the largest finite value) and `EPSILON` (the gap above 1.0); negative infinity is `-f64.INF`. `INF`, not `INFINITY`, as `${x}` writes `inf`. There is no `f64.MIN` ([Alternatives considered](#alternatives-considered)). Only `f64.NAN`'s bits are fixed, `0x7FF8000000000000`, so a test asks `math::is_nan(x)`. Other languages' spellings (`u64::MAX`, `INFINITY`, `math.Inf(1)`) get the constant as their fix.
- **`T.wrap(x)` converts an integer to the integer type `T` and keeps its low bits**, as Go's `uint8(n)` and a C cast: `u64.wrap(n)` of an `i64` `-1` is `u64.MAX`. So a conversion has three ways with a value `T` can't hold: `T(x)` fails a check, `T.checked(x)` gives `null`, `T.wrap(x)` wraps. It takes an integer only, and not a literal (the error gives the value), except a number from C, whose value differs by target ([C ABI](c-abi.md)). Why: hex and binary formatting take an unsigned integer only ([Strings and slicing](strings.md)), and a signed one's bits had no other way out.
- **`f64.to_bits(x)` gives the `u64` with `x`'s bits, and `f64.from_bits(n)` the `f64` with `n`'s**; `f32` pairs with `u32`. Both are on the float's type and the name says the direction, as `List<T>.from`: `T.from…` makes a `T`, `T.to_…` takes one apart. Bit work needs them (a sign, a sort key, a bit-exact test, a float's hash). A literal argument compiles: `f64.from_bits(0x7FF8000000000001)` is the one way to write a NaN with a payload.
- **Fixed-width byte order is on the number type:** `T.from_little_endian(b)` and `T.from_big_endian(b)` read exactly `T`'s size from a `[]u8` or `[N]u8` (a wrong length panics, or doesn't compile where it is known), and `T.to_little_endian(n)` and `T.to_big_endian(n)` give `[N]u8`, for `u16`, `u32`, `u64`, `i16`, `i32`, `i64`, `f32` and `f64`, bits preserved (two's complement, IEEE 754). A write goes directly into a run, `buf[at..<at + 4] = u32.to_big_endian(n)`. No `usize`, `isize`, `u8` or `i8`, and no `u24`: a 24-bit field is three bytes of `u32.to_big_endian(n)`.
- **Text becomes a number through `T.parse(text)`, which returns a `?T`, for every number type.** It takes `-?digits`, and for a float `-?(digits(.digits?)?|.digits)([eE][+-]?digits)?`: no whitespace, `_`, hex, `inf` or `nan`. A decimal point needs a digit on at least one side. Data files hold both `.5` and `5.`, and Python, JavaScript, C, Go, Rust and Zig read both. Source literals and JSON require `0.5` and `5.0`. Accepting a leading `+` would mean accepting it for integers too, but programs use integer parsers for digits-only fields such as `Content-Length`. It is `null` for any other text and for a value the type doesn't hold (`u8.parse("256")`), or that rounds to an infinity. Null and not an error: one way to fail, which `??` or a test handles, and a caller that wants a position knows where its text began. The dry run read digits in loops and forgot the overflow. A float is correctly rounded from the text, as a literal is; `f32.parse` rounds once from the text, never through an `f64`, which would round twice. Other languages' spellings (`atoi(s)`, `s.parse::<u32>()`, `parseInt(s)`) get an error naming `T.parse`.
- **Unsigned integers also have `T.parse_hex(text)` and `T.parse_octal(text)`**, returning `?T`, with no prefix, sign or `_` (strip a prefix with `s.trim_prefix("0x")`). The name, not a base argument, says which digits are read. There is no `parse_binary`.
- **Every built-in binary arithmetic and bitwise operator has an assignment form**, such as `x += 1`, `h ^= b` and `h *%= prime`.
- **`==` and `!=` work on the types with literal syntax:** the numbers, `bool`, `String` (byte by byte), and a `?T` against `null` or against a `T` that compares; `null` equals only `null`. A function value has none ([Function values](generics.md#function-values-and-callbacks)), though a `?fn(…)` is compared with `null`.
- **A declared type opts into `==` on its type line with `implements std::Equality`, whether it declares the operator or the compiler writes it from the fields.** The compiler-written operator compares the same variant and equal fields; a type that needs another meaning, such as a map, declares `fn (a: T) == (b: T) bool` for its own type `T`. A [conditional conformance](generics.md#interfaces-and-generics) names the instances that compare: a `Pair<A, B>` needs its fields to compare, but an `Id<T>` that holds only an index doesn't need `T` to compare.
- **`<` on two `String`s compares bytes:** the first byte that differs decides, and a prefix comes first. Over UTF-8 that is code-point order, so `"Zebra" < "apple"`: a stable order for sorting and keys, not an alphabetical one, which is library work.
- **A declared type opts into order with `implements std::Order` and declares `fn (a: T) < (b: T) bool` for its own type `T`.** `<` asks the boolean question “does `a` come before `b`?”, not a three-way comparison; `std::Order` doesn't grant `==`. Numbers and `String` have built-in order.
- **On a public type, `implements std::Order` or `implements std::Equality` makes the comparison public.** The operator needs no `pub`. A reader can tell from `pub enum Level implements std::Order` alone that any module can compare two levels with `<` or pass them to `math::max`.
- **A comparison whose answer is known from types and constants is an error**, which states the answer: `u < 0` for an unsigned `u` and `x < f64.NAN` are always false. A test that cannot change its answer misleads the reader about what the program checks. Only a value compared with a bound of its type or a NaN counts: two constants compared, `if BUF_SIZE > 4096`, compile, as a program switches on its configuration by them (Go allows it; C's `#if`).
- **Declared comparisons read two values of the same type and return `bool`.** They can read owners as well as plain data. A value uses its type's `==` even as a field or inside an optional, so comparing a larger value doesn't change what equality means for its parts.
- **`!=`, `<=`, `>` and `>=` derive from `==` and `<`, and can't be declared separately.** For a declared comparison, `a != b` negates `a == b`; `a <= b`, `a > b` and `a >= b` use `!(b < a)`, `b < a` and `!(a < b)` on the evaluated operands. A declaration of a derived form gets an error naming the base operator, so the two can't disagree.
- **A comparison operator is used by its symbol, never by a method name or as a function value.** The declaration and use have one spelling, including in [generic code](generics.md#interfaces-and-generics). Comparison-shaped methods such as `a.equals(b)` get a fix naming the operator ([Names](modules.md#names-calls-and-modules)); `hash`, `format` and `clone` remain named functions.
- **A comparison body can't apply its own operator to its own parameters.** That call would recur without progress; a derived form that calls the same operator is subject to the same check. Compare fields instead: `a.next == b.next` on `indirect` fields can end.
- **`x.hash()` gives a `u64` equal for equal values, and hashing requires equality.** A `Map` or `Set` key needs `std::Hash & std::Equality`; integers, `bool`, `String` and arrays of them qualify. A declared type opts in on its line: when the compiler writes both `hash` and `==`, they use the same fields, and a type that opts into hashing and declares `==` must also write `hash`.
- **Operands and arguments are evaluated left to right**, and the value a function is called on comes first: in `f(xs->pop(), xs.len())` the `pop` runs before the `len`. So do assignments: `xs[i] = x` works out `i`, then `x`, then finds the item and checks `i` against the length `x` left behind; a range, `xs[a..<b] = ys`, works out its bounds first in the same way. `+=` reads the old item, so it also checks the index before `x` runs. Where the left of an assignment is a place a call hands out ([Memory](memory.md#names-for-places)), the right side runs first, then that call, then the place's indices: in `tree->at(a).n += tree->bump()` the place is found in the tree as `bump` left it. How a call borrows its arguments: [Borrows and parameter modes](memory.md#borrows-and-parameter-modes).

## Declared arithmetic operators

- **A module can declare binary `+`, `-`, `*`, `/` and unary `-` in the shape of their use.** `fn (a: L) + (b: R) Out` reads as `a + b`, as an attached function reads as its call; `fn -(a: T) T` reads as `-a`. An operator is used by its symbol, not as a method or as a function value. Declarations add no symbols or precedence levels, and numbers and [SIMD vectors](#simd-vectors) keep their built-in operators.

  ```kova
  pub fn (d: Duration) * (n: i64) Duration { return Duration{ nanos: d.nanos * n } }
  pub fn (a: Duration) / (b: Duration) i64 { return a.nanos / b.nanos }
  ```

- **An assignment operator `op=` is derived only when `L op R` returns `L`, and can't be declared separately.** `d *= 2` uses the same multiplication as `d * 2`, so the two can't disagree. `d / 1ms` gives an `i64`, so that division has no assignment form.
- **Declared arithmetic reads plain data and returns plain data, never an optional, an error union or a view.** The operands have no mode word: the operator can't mutate or take what the caller holds, take an I/O capability or let an allocation escape, though it may allocate internally. Overflow or division by zero may panic as on numbers; a failure that depends on the data, such as adding amounts in different currencies, belongs in a named function. `String + String` can't be declared.
- **An operator body can't call `c::` or `ptr::` directly.** Unchecked work doesn't belong on an unmarked operator line; this is a check on the body, not a purity check on its callees.
- **A sum returns one of its operand types, and unary negation returns its operand type.** These operations don't change the kind of value. Binary `-`, `*` and `/` may return another plain-data type: subtracting two instants gives a span, and dividing two spans gives a count.
- **A number operand only scales: it is the right operand of a declared `*` or `/`, which returns the left type.** At most one number type is allowed per operator and left type, so `v * 2.0` on a `Vector3<f32>` types `2.0` as `f32`. Scalar multiplication alone also admits `k * v`, with `k` still evaluated first; `d + 5`, `v + 1.0` and `5 / d` can't be declared.
- **Operators alone can be overloaded, with one declaration per symbol and pair of bare operand types.** The right operand's type picks the operation, as in `Duration / i64` beside `Duration / Duration`; type arguments don't distinguish declarations. A generic operand may use its type's own parameters with added constraints on either operand, as in `fn -(a: Vector3<T: std::Signed>) Vector3<T>`, or name one concrete instance of another module's generic type. There are no operator-specific type parameters, specialisations, overload ranking or implicit conversions.
- **An operator lives in a module that declares one of its operand types.** Acyclic imports give the pair a unique home. Lookup uses the operands' defining modules without an import at the use site; imports don't add or change candidates.
- **An operator body can't apply its own operator to its own parameters.** That call would recur without progress, even with the operands exchanged. Compute with the operands' fields instead.
- **A declared operator is an ordinary function in traces and documentation.** A panic identifies a frame such as `Duration + Duration`, and `kova doc` lists its signature and any commuted or assignment forms. A development build may inline a small operator while keeping its line information.

Declaring arithmetic grants [no generic constraint](generics.md#interfaces-and-generics). See [Clocks](effects.md#clocks) for the time types and the limit on arithmetic in constants.

## `std::math`

- **A number's type holds its constants, the ways into it (`T(x)`, `T.checked`, `T.wrap`, `T.parse`), and its conversions to and from a representation (`to_bits`, `from_big_endian`). Every other function on numbers is a free function of the `std` module for its domain:** `math::sqrt(x)`, `ascii::is_digit(b)`. A reduction belongs to its collection: `xs.sum()`, `xs.max()`, a SIMD vector's `v.sum()`. Why: numeric code is checked against the math it implements, written in prefix notation everywhere but Rust (`math::exp(-(x - mu) * (x - mu) / (2.0 * s * s))`, where a method reads inside out); C's argument orders carry over (`atan2(y, x)`, `pow(base, exponent)`); one generic `max` serves every `std::Order` type, which a method can't, as an interface has no default bodies; and a program's own number helpers are free functions, as there are no extension methods, so `math::sqrt(x)` sits beside `lerp(a, b, t)` in one shape.
- **The exact functions take either float; the library's take an `f64`.** `sqrt`, `floor`, `ceil`, `round`, `round_even`, `trunc`, `copysign`, `fma`, `is_nan`, `is_inf` and `is_finite` are generic over `std::Float`, `abs` over `std::Signed`, the `checked_*`, bit counts and rotations over `std::Integer`, and `min`, `max` and `clamp` over `std::Order`: `math::sqrt` of an `f32` is `f32`'s own square root, one instruction. The library's, `sin` … `pow`, keep plain `f64` signatures, as Go's `math`: an `f32` version would be the `f64` code rounded, as musl's `sinf` computes in `double`, so the conversion is written at the call, `f32(math::sin(f64(x)))`, where the line says what runs. So `math::cos` is a `fn(f64) f64` value.
- **What it holds** (and `pub const PI: f64`):

  ```
  pub fn min<T: std::Order>(a: own T, b: own T) T
  pub fn max<T: std::Order>(a: own T, b: own T) T
  pub fn clamp<T: std::Order>(x: own T, lo: own T, hi: own T) T
  pub fn abs<T: std::Signed>(x: T) T            // abs(i64.MIN) panics, as -i64.MIN does
  pub fn sqrt<T: std::Float>(x: T) T            // floor ceil round round_even trunc: the same signature
  pub fn is_nan<T: std::Float>(x: T) bool       // is_inf is_finite: the same
  pub fn copysign<T: std::Float>(x: T, sign: T) T   // `x`'s magnitude, `sign`'s sign
  pub fn fma<T: std::Float>(a: T, b: T, c: T) T     // a * b + c, one rounding
  pub fn checked_add<T: std::Integer>(a: T, b: T) ?T  // checked_sub checked_mul checked_div: the same
  pub fn widening_mul(a: u64, b: u64) Product        // low and high: u64
  pub fn leading_zeros<T: std::Integer>(x: T) usize   // trailing_zeros and count_ones: the same
  pub fn rotate_left<T: std::Integer>(x: T, n: T) T   // rotate_right: the same; `n` modulo the width
  pub fn sin(x: f64) f64                        // cos tan asin acos atan sinh cosh tanh asinh acosh atanh
                                                // exp exp2 expm1 log log2 log10 log1p cbrt: the same
  pub fn atan2(y: f64, x: f64) f64
  pub fn hypot(x: f64, y: f64) f64              // no overflow past ~1e154, as `sqrt(x * x + y * y)` has
  pub fn pow(base: f64, exponent: f64) f64
  ```

  The set is what most numeric programs reach for, judged from Go's `math` and C's `<math.h>`, each family whole: a missing one sends a writer to a hand-written formula that is wrong (`hypot` by `sqrt` overflows; `log1p` and `expm1` by `log` and `exp` lose every digit near 0).
- **`min`, `max` and `clamp` are plain generic Kova that pass a NaN on.** They take any `std::Order` type (`math::max(deadline, now)`, a `Version`). On a tie `min` gives `a` and `max` gives `b`, as Rust's `std::cmp`, so `min(a, b)` and `max(a, b)` together give back both values, which matters for a struct ordered by a key. `clamp` panics when `hi` comes before `lo` or a bound is a NaN, and doesn't compile where the compiler can see it; Go has no `clamp`, but `min(max(x, lo), hi)` is easy to nest backwards.
- **The tests are `math::is_nan(x)`, `math::is_inf(x)` (either sign) and `math::is_finite(x)`**, the canonical names (C, Go, Python, Zig), each replacing a form easy to get wrong: `x != x`, `x == f64.INF` missing `-f64.INF`, `x - x != 0.0`.
- **Names and edge rules follow C and IEEE:** `math::log` is base e, beside `log2` and `log10`; `math::round` rounds half away from zero, as C, Go, Rust and Zig (Python's and JavaScript's differ), and `math::round_even` half to even, for money and statistics; rounding returns the float type, converted by `usize(math::ceil(x))`. Domain errors are IEEE's, as float arithmetic's: `sqrt(-1.0)` is NaN, `log(0.0)` is `-f64.INF`.
- **`math::widening_mul(a, b)` gives the whole product of two `u64`s.** A hash mixes the two halves and arithmetic on many words carries the upper half into the next step. Go's `bits.Mul64` gives the high word first, Rust's `widening_mul` the low word first. `math::Product` names them `low` and `high`, both `u64`, so callers need not remember an order.
- **A bit rotation is `math::rotate_left(x, n)` and `math::rotate_right(x, n)`, generic over `std::Integer`; `n` has `x`'s type and is taken modulo the width, so no amount panics.** A hash's mix needs one (`math::rotate_left(h, 31)`), and the hand-written `(x << n) | (x >> (64 - n))` shifts by the width at `n == 0`, which fails a shift's check. A rotation isn't one of a number's constants, ways into it or representations, so it is a free function of `std::math`, as every other function on numbers is; in full words, as `checked_add`. The amount follows the shift rule, the value's type, so a literal takes it. Modulo the width is what Go, Rust, Zig, C++ and Java do and what x86-64's `rol`/`ror` and arm64's `ror` compute, so a rotate by a variable is one instruction and a constant amount folds; a negative amount of a signed type rotates the other way, as Go's `bits.RotateLeft`. Signed types are included, as Rust's, Java's and Kotlin's are (Go's, Zig's and C++'s are unsigned only): an `std::Unsigned` constraint would exist for this function alone, and a signed rotation is the same bits.
- **`math::leading_zeros(x)`, `math::trailing_zeros(x)` and `math::count_ones(x)` count bits in `x`'s own width, as Rust does.** A signed integer contributes its two's complement bits, including the sign. Both zero counts of zero give the width; `count_ones` of zero gives zero. The result is a `usize`, ready to index a table or a lane, as a mask's `count()` is.
- **`math::pow(x, 2.0)` doesn't compile; the fix writes `x * x`**, the correctly rounded square, which `pow` misses by an ulp on about 1 input in 1,000.
- **`math::PI` is the one constant.** `e` is `math::exp(1.0)`: a constant `E` would read as a type name ([Names](modules.md)).
- **The library's functions are musl's libm, vendored and built so that they give the same `f64` on every machine, in every build and from every C compiler.** They are compiled with contraction and `fma` paths off and under names of their own, so no C compiler replaces a call by its own answer ([Shipped C support](compiler/build.md#shipped-c-support)): gcc and clang at every optimisation level gave identical bits on 48M inputs. They are not correctly rounded: `exp`, `log` and `pow` are within ~0.56 ulp, most within 1, the hyperbolic ones up to 2.25, and the trigonometric ones miss the correctly rounded value on 3–18% of inputs. No mainstream language ships correctly rounded `f64` math: Java's `StrictMath` is fdlibm, which musl's matches for several functions bit for bit; Zig's is a port of musl's; Rust, C, Python and .NET call the platform's, whose answers differ by C library, version and CPU. The dry run's programs compare floats within a tolerance.
- **Other languages' spellings get an error that names the `math::` form**, chosen from the argument types: a method on a number (`x.sqrt()`, `a.max(b)`), a function on its type (`f64.sqrt(x)`), another module's name (`Math.sqrt`, `std::cmp::max`, `fabs`, `fmod`), a constant (`M_PI`, `HUGE_VAL`), a function not built (`fract`, `signum`, `round(x, 2)`) with its recipe, and a float function on an integer with the conversion. A rotation in any spelling (`x.rotate_left(n)`, `rotl`, `bits.RotateLeft64`, `Long.rotateLeft`, and `math::rotate_left(x, k)` itself given an amount of another type or a literal past `x`'s) gets the `math::` call with its amount converted to `x`'s type so that it rotates as there: `T.wrap(k)` of Go's `int`, and a negative literal the other way.

### Geometry vectors

- **`std::math` provides the plain-data structs `Vector2<T>`, `Vector3<T>` and `Vector4<T>` for `T: std::Number`.** Their public fields are `x`, `y`, `z` and `w` through the dimension in use; named fields let geometry and colour code say which component it reads. Equality compares the fields (IEEE `==` for floats), and the type implements `std::Hash` when `T` does, so `Map<math::Vector2<i32>, Tile>` can use tile coordinates as keys.
- **Geometry vectors add, subtract and multiply component by component, and numbers scale them.** Vector operands have the same type, unary `-` needs `T: std::Signed`, and `v * k` and `k * v` take a scalar `k: T`. Scalar and component-wise division both need `T: std::Float`, so integer division can't silently truncate. Component-wise multiplication serves jobs like colour filtering; the dot product has its own name.

  ```kova
  import std::math

  type Vec3 = math::Vector3<f64>
  const UP: Vec3 = Vec3{ x: 0.0, y: 1.0, z: 0.0 }

  fn (r: Ray).at(t: f64) Vec3 {
      return r.origin + r.direction * t
  }
  ```

- **Geometry operations that aren't arithmetic operators are attached functions.** `Vector3<T>.filled(k)` repeats a component, `.dot(b)` and `.length_squared()` work for every component type, and `.cross(b)` is three-dimensional only. Floats add `.length()`, `.normalized()`, `.lerp(b, t)`, `.floor()`, `.ceil()` and `.round()`; `normalized()` scales by the reciprocal of the length, so a zero vector gives NaN in every component. `.abs()` needs signed components, and `.min_each(b)`, `.max_each(b)` and `.clamp_each(lo, hi)` say they act on each component, not that they reduce a collection.
- **Reflection and refraction are attached operations on two- and three-dimensional float vectors only.** `v.reflect(n)` reflects about a unit normal; `v.refract(n, eta_ratio)` bends a unit incident direction through the surface and returns null on total internal reflection. The unit normal faces the incident ray and `eta_ratio` is the incident index divided by the transmitted index. As in GLSL, these operations name what the formula is computing.
- **Conversion between vector instances is a literal with explicit component conversions.** `math::Vector2<i32>{ x: i32(v.x), y: i32(v.y) }` shows each conversion; a generic `.from` couldn't write `T(x)` under `std::Number`.
- **The geometry API rejects habit spellings with a fix naming the canonical form.** `len` counts items, so `len` and `magnitude` for a vector's magnitude point to `length`; `normalize` and `unit()` point to `normalized`. `math::dot(a, b)` points to `a.dot(b)`, `Vec3.new(x, y, z)` to a literal with named fields, and `ZERO` or `zero()` to `Vec3.filled(0.0)` for a float vector.
- **Geometry vectors have the layout of C structs, not SIMD registers.** A three-component vertex has no spare lane in a buffer; [C ABI](c-abi.md#c-structs-unions-and-function-pointers) gives the layout promise. [SIMD vectors](#simd-vectors) remain a separate family with no scalar broadcast.

## Numeric constraints

- **Four constraints, met by the built-in number types only:**

  | type | `std::Number` | `std::Integer` | `std::Float` | `std::Signed` |
  |---|---|---|---|---|
  | `u8` … `u64`, `usize` | yes | yes | | |
  | `i8` … `i64`, `isize` | yes | yes | | yes |
  | `f32`, `f64` | yes | | yes | yes |

  - `std::Number` grants `+`, `-`, `*` and their assignment forms, and extends `std::Order` and `std::Equality`.
  - `std::Integer` extends `std::Number` and adds `/`, `%`, the bitwise operators and shifts, `+%`, `-%`, `*%`, `T.MIN`, `T.MAX`, `T(x)`, `T.checked(x)`, `T.wrap(x)`, `std::Hash` and the `math::checked_*`.
  - `std::Signed` extends `std::Number` and adds unary `-` and `math::abs`; a signed integer is `<T: std::Integer & std::Signed>`.
  - `std::Float` extends `std::Signed` and adds `/`, `%`, `T(x)`, `T.INF`, `T.NAN`, `T.MAX`, `T.EPSILON` and `std::math`'s exact functions.

  Each operator does in the body what it does on the type argument: an integer's `+` panics on overflow, a float's is IEEE. `implements std::Number` doesn't compile: a program's types aren't built-in numbers.
- **A constraint grants what every type it admits does with one meaning**, Go's rule for an operator on a type parameter. A constraint that withheld such an operation would ask for a second word that tells the reader nothing:
  - Every `std::Signed` type is a number, so it extends `std::Number`: alone it would grant `-x` and no `<` to test a sign with.
  - Every `std::Float` type is signed, so it extends `std::Signed`: `-T.INF` and `math::abs(x)` compile under `<T: std::Float>`.
  - **A value of a `T` under `std::Integer` or `std::Float` converts to any number type**, `f64(x)` or `usize(x)`, each instance's own conversion, and so do `U.checked(x)` and, under `std::Integer`, `U.wrap(x)`. A generic integer body could otherwise neither take a mean, `f64(sum) / f64(n)`, nor index with its value. Under `std::Number` or `std::Signed` alone it doesn't compile: `u8(x)` would drop a fraction for one caller and none for another.
  - **A range may be bounded by a `T` under `std::Integer`, and counts in `T`** ([Control flow and forms](control-flow.md)), where the body would otherwise fall back to a manual loop. Go refuses `range n` here.
- **`/`, `T(x)` and `T.MAX` aren't `std::Number`'s.** `total / T(n)` would truncate for one caller, give an infinity for another and panic for a third: a line that means two things by its caller, which the reader can't see. A body that divides says which kind of number with `std::Integer` or `std::Float`, as Swift's `Numeric` has no `/` and its `BinaryInteger` and `FloatingPoint` do. `T.MAX` invites `var lo = T.MAX` as a running minimum, wrong for a float, whose start is `T.INF`.
- **`std::Signed` splits the integers and holds every float**, because `math::abs` needs one signature that takes an `i64` and an `f64` and not a `u32`, and named functions can't be overloaded. So `math::abs(a - b)` under `std::Number` doesn't compile: given a `u32`, the body would panic on the subtraction, which no error at the call could see. There is no `std::Unsigned`: it would grant nothing `std::Integer` doesn't.
- **A numeric constraint is not an interface, and its type parameter is plain data.** Every type that meets one is a built-in number, so a value under it copies as a number does: no `own` and no `.clone()`. It is never a parameter's type: `x: std::Float` doesn't compile, and the fix is `<T: std::Float>`.

  ```
  fn mid<T: std::Float>(a: T, b: T) T {
      return a + (b - a) / 2.0
  }
  ```
- **A literal in a generic body takes `T` where every type the constraint admits holds it**, as Go's constants do in a type set: 0 to 127 under `std::Integer` or `std::Number`, -128 to 127 under `std::Signed`, any float literal under `std::Float`. Past that the fix is `T(n)` of a typed value. The literal rules hold for every instance, so `x + (100 + 100)` and `x << 8` under `std::Integer` don't compile, as an `i8` or `u8` instance would fail its check.
- **A call whose type parameter only literals fix is typed wherever a bare literal would be.** With an `f32` `x`, `x * math::sqrt(2.0)` is an `f32`, as `x + 1.5` is; `let r = math::sqrt(2.0)` is an `f64`, as `let r = 2.0` is; `math::max(1, 2)` needs a type, as `let x = 1` does. It is the literal rule, with no list of places of its own, and it holds for every generic function.
- **Go names the same split:** `cmp.Ordered`, and `Integer`, `Float`, `Signed` and `Unsigned` in `golang.org/x/exp/constraints`, each a union of types. Here each is a name the compiler knows: a program never needs another set of numbers.

## SIMD vectors

A release build can [run some integer loops in lanes](compiler/optimiser.md#unrolled-checked-loops) without changing which item panics. Explicit vectors let a program choose the operations and lane count itself. A vector load pays one bounds check, not one per item. `std` uses vectors for `s.index_of`, the `Map`'s groups, UTF-8 and hex.

- **A fixed list of built-in types, named lane type × count:** `f32x4`, `f32x8`, `f64x2`, `f64x4`, `i8x16`, `i8x32`, `u8x16`, `u8x32`, `i16x8`, `i16x16`, `u16x8`, `u16x16`, `i32x4`, `i32x8`, `u32x4`, `u32x8`, `i64x2`, `i64x4`, `u64x2`, `u64x4`: 128 and 256 bits, the spelling of Rust's portable SIMD and Go's `simd/archsimd`.
- **The lane count is written, never chosen per target.** A type means the same in every build; `min_cpu` ([Builds](build.md#build-modes-and-checks)) only changes how many registers an `f32x8` takes.
- **Operators work lane by lane; a comparison gives a mask, one `bool` per lane.** `if a < b` on vectors doesn't compile; the error names `(a < b).any()` and `(a < b).all()`. Masks combine with `&`, `|` and `~` (not `&&`, `||`, `!`); `mask.select(a, b)` picks per lane, `mask.count()` counts true lanes.
- **`m.to_bits()` gives one bit per lane, bit `i` set where lane `i` is true.** The smallest unsigned type that holds the lanes (`u8`, `u16` or `u32`) leaves any spare high bits zero. A scan can visit every hit without testing every lane: `math::trailing_zeros(hits)` gives the next true index while `hits != 0`, and `hits &= hits -% 1` clears it.
- **`m.first()`, the first true lane, is a `?usize`**, as `s.index_of` and a list's `pop` give where there may be nothing. A scan that forgets the test doesn't compile; a panic would leave `m.any()` as a guard to remember at each copy of a scan's body, and a copy without it would fail only on input with no hit there.
- **A mask's type is named by its lane's width and count: `mask8x16` … `mask64x4`.** `f32x8`, `i32x8` and `u32x8` share `mask32x8`, so a comparison of floats selects integers of the same shape, and eight names cover twenty types, as Rust's and Go's do. A name per vector type would need associated types.
- **`+`, `-` and `*` on integer vectors don't compile; the error names `+%` and `simd::saturating_add`.** Integer SIMD (hashes, pixels, parsing bytes) wants wrapping or saturation, and a check per lane would cost what SIMD is for. Allowing `+` later breaks nothing.
- **Data moves in and out through slices:** `f32x8.filled(x)`; `f32x8.load(xs[i..<i + 8])` of exactly 8 items; `v.store(mut ys[i..<i + 8])`. The last run needs no loop of its own: `f32x8.load_padded(xs[whole..], fill)` fills the lanes past its end, `v.store_partial(mut ys[whole..])` stores the lanes it has room for, and `mask32x8.lanes_below(n)` masks the first `n` lanes. A slice of the wrong length panics, a longer one too for `load_padded` and `store_partial`: taking the first items of a miscounted run would drop the rest unseen. A `String` loads as its bytes. The names are the CPU's (`load`, `store`) and the language's own (`filled`, as `[N]T.filled`); Rust's `splat` and `from_slice` get errors naming them.
- **Both sides of a lane operator have one type:** `v * 2.0` doesn't compile, and the fix writes `v * f32x8.filled(2.0)`. A shift's amount is a vector too, checked in every lane. A float vector has `+ - * /` and `-x`; an integer vector `+% -% *%`, `& | ^ ~` and the shifts, and no `/` or `%`, as no instruction divides lanes.
- **Vectors are plain data**, copied as numbers are. They have no lane index, no `for`, no literal and no constant (lanes go through an array, `f32x4.load([1.0, 2.0, 3.0, 4.0])`), and they don't cross to C.
- **A vector's reductions are its own, as a slice's are:** `v.sum()`, `v.min()`, `v.max()`. `v.sum()` adds by halving, the tree a float slice's `xs.sum()` uses ([Arrays and slices](memory.md#arrays-and-slices)), so the loop below gives `xs.sum()`'s bits. `v.min()` and `v.max()` go down the same tree with `math::min` and `math::max`, so the result is the same bits everywhere.
- **An integer vector's `v.sum()` is a `u64`, or an `i64` for signed lanes.** A lane type is chosen to hold an item, not a total: a `u8x32`'s sum in a `u8` would panic on most inputs. The wide total is exact for lanes of 32 bits or fewer, and the line says what is wanted: `u8(v.sum())` checked, `u32.wrap(v.sum())` wrapping. NumPy widens a sum of small integers the same way.
- **Lane-by-lane functions are `simd::`'s, the exact ones only:** `sqrt`, `abs`, `floor`, `ceil`, `round`, `trunc`, `fma`, `copysign`, `min`, `max`, `saturating_add`, `saturating_sub`. Each follows its `math::` counterpart per lane (NaN, ties, sign of zero), so a vector's answer is the same on every machine and isn't whatever `maxps` gives; `simd::abs` of a `T.MIN` lane panics, as `math::abs` does. There is no `simd::sin`: the transcendental functions run per lane as a loop of `math::sin`, so no formula has a second copy that can drift. They are generic over constraints only `std` names, `std::Vector`, `std::FloatVector`, `std::SignedVector` and `std::IntegerVector`: overloading among built-in types, said plainly.
- **`u16x16(x)` widens a `u8x16`: the same lane count, each lane twice as wide, where every value fits.** That is `u8x16` to `u16x16` or `i16x16`, `i8x16` to `i16x16`, and the same pairs from 16 to 32 and from 32 to 64 bits. It is spelled as the scalar conversion `u16(b)` is, and since it can't fail it needs no check per lane. Checksums, pixels and audio all load narrow items and compute in wider ones. The result is the whole widened vector, so no lanes are out of order or left over, as with the CPU's widening of a low or a high half. Narrowing, a change of sign and floats don't convert: each needs a word on what happens to a value that doesn't fit.
- **Vectors meet none of the numeric constraints.** Those extend `std::Order` and `std::Equality`, whose `<` and `==` give one `bool`, and grant literals, `T.INF`, `T(x)` of any number and `math::is_nan`, none of which means one thing per lane. So a formula on vectors is written apart from the same formula on scalars (Costs accepted).

```
fn sum(xs: []f32) f32 {                          // the bits of xs.sum()
    var lanes = f32x8.filled(0.0)
    let whole = xs.len() - xs.len() % 8
    for part in xs[0..<whole].chunks(8) {
        lanes += f32x8.load(part)
    }
    lanes += f32x8.load_padded(xs[whole..], 0.0)
    return lanes.sum()
}

let bytes = u8x32.load(s[i..<i + 32])
let hits = (bytes == u8x32.filled('"')) | (bytes == u8x32.filled('\\'))
let hit = hits.first()
if hit != null {
    return i + hit
}
```

## Costs accepted

- **Every number conversion is written**, widening included: `u64(n)`, `usize(size)`. `u32(x)` compiles when `x` is already a `u32`, where it tells of a change that doesn't happen.
- **An integer literal with nothing to give it a type is an error**, where Go and Rust pick a default. A float literal defaults to `f64`, so `let scale = 0.5` used with an `f32` fails at that use, not at the `let`.
- **A NUL before a digit has a spelling of its own**, `\x001` where `\09` compiles, so a tool that writes literals looks at the next byte.
- **Bitwise expressions carry parentheses that C doesn't need**, and so does a `&&` beside a `||`.
- **`!` has three uses:** "not" before an expression, "or an error" between two types, and half of `!=`.
- **Arithmetic on declared types runs a function from an operand's module.** To see what `a + b` computes, a reader may need that declaration. Declared comparisons carry the same cost; a struct that holds a NaN doesn't equal itself under field-wise equality.
- **A declared type that compares names `std::Equality` on its line.** Forgetting costs one compile error that names the fix; dropping the requirement later breaks nothing, where adding it would break every program that compares a struct.
- **A private field's change can change a generic type's line**, and break its uses in other modules: a `List<T>` field added to a type that held no `T` makes its `==` need `T`'s.
- **An operator can still recur through locals or rebuilt operands.** Catching that case needs tracking where values came from; the direct check can't prevent the resulting stack overflow.
- **The right operand's type can change an operator's result type.** `d / 2` is a span and `d / 1ms` is an `i64`. A ratio of spans truncates: `done / total` can silently give 0 when used for progress.
- **Each vector-like type declares its operators by hand.** Even six one-line bodies give six places for a component typo.
- **A number-like type such as `Fixed` or `Rational` doesn't take `x + 1` or `math::abs(x)`.** Built-in numbers can only scale declared types, and the numeric constraints don't admit them.
- **Geometry formulas mix symbols and attached calls.** A dot product is `a.dot(b)`, and `v.length()` sits beside `math::sqrt(x)`.
- **Geometry and SIMD use separate vector families.** `Vector4<f32>` has named fields and C layout; `f32x4` has lanes and masks.
- **`import std::math` and `math::` on every call** of a function on numbers, and a program's own `Money` writes `m.abs()` where a number has `math::abs(x)`.
- **`std::math`'s library functions take an `f64` only:** an `f32` converts at each call, and a variable changed from `f64` to `f32` changes those calls.
- **The transcendental functions aren't correctly rounded:** the trigonometric ones miss the last bit on 3–18% of inputs, where glibc misses on ~0.1%.
- **`math::max`'s zero sign follows argument order** (`max(-0.0, 0.0)` is `0.0`, `max(0.0, -0.0)` is `-0.0`, where IEEE 754-2019's `maximum` and Go give `0.0` both ways), and it isn't vectorised: an item-by-item `max` over two arrays is 2–4× a bare `<`.
- **Four numeric constraints to learn, and `std::Number` has no `/`:** code that divides picks `std::Integer` or `std::Float`, and code for both is two functions.
- **A formula on vectors is written apart from the same formula on scalars**, `simd::sqrt(v)` beside `math::sqrt(x)`, and no function is generic over both, or over the lane count.
- **`+`, `-` and `*` don't compile on integer vectors**, where they do on integers.
- **A float `xs.sum()` differs in its last bits from a left-to-right loop**, so no fix rewrites such a loop into `.sum()`.
- **An integer vector's `v.sum()` is a `u64` or an `i64` where a slice's is a `T`**: `let total: u32 = v.sum()` doesn't compile. A sum of 64-bit lanes that wrap has no one call.
- **A scan binds `m.first()` and tests it**, a line more than a guard would take.
- **Expressions, blocks and types nest at most 1024 levels deep**, counting each operand inside another, each block and each type inside another (`nesting`, whose fix names the inner parts with `let`, a function or a `type` alias). The compiler recurses once a level in each pass, and a limit makes that stack bounded, so a file nested deeper is an error that names the place, never a crash; 1024 levels take about half the compiler's stack. Written code nests a few dozen levels. A long run of one operator or of calls, `a + b + c + …` or `b.add(1).add(2)…`, is not nesting and has no limit. A file nested to within a level or two of the limit, where the parentheses the formatter adds around a broken value would pass it, stays as written.

## Alternatives considered

| Idea | Why not |
|---|---|
| The words `and`, `or` and `not`, as in Zig and Python | C, Rust, Go and TypeScript write the symbols, and four of six dry-run writers wrote them first. `!(a && b)` is shorter than `not (a and b)`, and `!x` can't be confused with `T!E`, which appears only in a type |
| C's precedence for `&`, `\|`, `^`, `<<` and `>>` | In C, `a & b == c` is `a & (b == c)`. Go and Zig moved the operators, and a reader still has to remember where |
| Octal escapes, `\033`, as in C, Go and Python | A second spelling of `\x1B`, one to three digits long in C and Python, so the text after it can change the byte |
| Implicit widening of numbers, as in C and Zig | A conversion the reader can't see. Signed to unsigned and integer to float aren't always exact, so the rule would need exceptions |
| A default type for an integer literal, as Go's `int` and Rust's `i32` | Nothing widens by itself and integer uses split (an index is a `usize`, a byte a `u8`, a difference an `i64`), so any default fails at a later use; the languages disagree. Neither dry run wrote an untyped integer binding |
| An integer literal's type from its first use, as Rust infers it | The reader can't see the type at the `let` |
| A type suffix on a literal, `5u32`, as in Rust | A second spelling of a type; `u32(5)` is the one |
| A conversion written after the value, `n.as(u8)`, as Rust's `as` | Rust's `as` truncates (`300 as u8` is `44`) where a conversion here is checked, so a Rust reader gets the opposite. `u8(n)` is Go's `uint8(n)` and Swift's `UInt8(n)`, which traps as this does |
| Evaluation order left to the compiler, as in C | `f(xs->pop(), xs.len())` would differ between backends |
| `==` defined by the compiler alone for every type, as in Go | A list or a map needs its own, and a field-by-field meaning is silently wrong for some types |
| `==` on built-in types only, with a named method for declared types, as Java's `equals` | Two spellings chosen by the type. A string's `==` costs its length anyway |
| The names `std::Eq` and `std::Ord`, or `std::Equatable` and `std::Comparable` | Abbreviations and adjectives, where `std`'s other interfaces are `std::Error`, `std::Hash`, `std::Format` |
| Require `pub` on `<` and `==` as well as on the type | The operator would read like any other public function, but `pub` would repeat the promise generic code already relies on. |
| `std::Order` extending `std::Equality`, as Rust's `Ord: Eq` | Saves `& std::Equality` in sorted containers, but reversing it later breaks every body that uses `==` under `std::Order` alone; the other way round only leaves redundant bounds. The dry run's tree map ordered its key and never used `==` |
| Compiler-written `==` on a generic type only when its type arguments compare, as with Rust's `derive` | `Id<Node>` would need `Node` to compare even if it holds only an index. Derive from the actual fields so an ID type needn't write `==` and `hash` by hand |
| Arithmetic through interfaces like Rust's `Add` and `Div` | `Duration / i64` and `Duration / Duration` need different right operands and results, so a single method in an interface would need `Div<Rhs, Output>` and an arithmetic constraint model |
| Named operator hooks, as Kotlin's `operator fun plus` or Python's `__add__` | Distinct right operands would need separate hooks, and a call by name gives the operator a second spelling |
| A keyword or symbol in the function name, as C++'s `operator+` or Swift's `func +` | It puts the operation apart from its operands, where the declaration can instead read as its use |
| A closed compiler table, as in Go and Zig, or operators on `std` types only | Geometry formulas read inside out as calls, and each quantity type needs a compiler or standard-library change |
| Operators on any type, as in C++ or Rust | `String + String` could allocate storage the caller must own and drop. Plain-data signatures put a limit on what a reader has to look up |
| Derived field-wise arithmetic through an interface | Derivation hides conditions such as signed-only negation or truncating division, and a generic arithmetic interface needs associated types to express results |
| Every arithmetic operator returning an operand type | It rules out point differences that give spans, unit arithmetic and multiplying a non-square matrix by a vector |
| A purity mark such as D's `pure` | Checking only an operator's body can't make this promise. The check must follow calls, including through function values, and account for `lock mut`, seeded hashing, drops and allocation failures |
| Frameless operators | A panic in a declared operator needs a frame that names the operation and its panicking line |
| Scalar addition by broadcast, or broadcast on SIMD vectors | Adding a bare number to a quantity loses the unit; implicit SIMD broadcast blurs scalar and lane operands |
| Unicode operators or a separate call convention for math types | Unicode symbols are harder to enter, and a math exception to attachment would make the caller look up which spelling to use |
| Floats out of `std::Order`, as Rust's `PartialOrd` | `math::max` of two `f64`s wouldn't compile, and a float version would need a second name because named functions can't be overloaded; sorting Rust's `f64` takes `partial_cmp().unwrap()` |
| Functions on numbers as methods, `x.sqrt()`, `a.max(b)`, as Rust | A formula reads inside out; a generic `max` can't be a method, so `a.max(b)` would sit beside a free `max` for every other ordered type; a program's own helpers are free functions, so there would be two shapes decided by who wrote them |
| A `cmp` module for `min`, `max` and `clamp`, as Rust's `std::cmp` | It would hold nothing else, and cost numeric code a second import |
| The library's functions (`sin` … `pow`) generic over `std::Float` | An `f32` version would be the `f64` code rounded: the generic signature hides the conversion `f32(math::sin(f64(x)))` shows, and costs `math::cos` as a function value |
| Reductions as free functions, `math::sum(xs)`, as Python, Julia and Go's `slices.Max` | Go's are free because Go can't attach a function to its built-in slices; a slice's functions here are its own (`join`, `sort`); `min` and `max` need only `std::Order`, so a `String` slice has them, which isn't `math`'s |
| The optimiser splitting a sum loop into lanes, wrapping, or checked behind a per-block guard that reruns a failing block in written order | Measured: four scalar lanes take a `+%` `i64` sum from 3.5× to 1.9× C, and C's speed needs vector lanes in both back ends. Across `std`, the benchmark programs and a ported compiler front end, no loop had the shape but two benchmark loops; the loops that do have it are mostly `xs.sum()`'s job, which can be made fast in the runtime at no compile cost |
| Float `xs.sum()` left to right, as Rust and Python | Never vectorised: 8 partial sums ran 7–8× faster in C at `-O2` with no fast-math, and are more accurate |
| `f64.MIN` | The smallest positive in C, Python and Zig and the most negative in Rust: either meaning surprises half its writers. Its error gives both values, and `-f64.INF` for a running maximum's start |
| `signum`, `fract`, degrees and radians, integer `pow`, `gcd`, `div_ceil`, `e` and other constants, as Rust has | Go's `math` has none of `signum`, `fract` or degrees, and each is a line of what is built, which its error gives: `x - math::trunc(x)` for `fract`, `x * (math::PI / 180.0)`, an `if` for `signum` |
| Integers of any width, `u7` to `u65535`, as in Zig | Odd widths raise questions of layout, conversion and C types at every use, and a width as a type argument needs generics over a number. Four wide types cover money, ids, token amounts and the words of cryptography |
| `u256` as a library type, as Go's `uint256` and Rust's `ruint` | It would need literals, `%`, shifts, and bitwise and wrapping operators on declared types: a larger change to the language than two more widths, which the compiler splits into 64-bit words as it does a `u128` |
| A widening product generic over integer widths | Two `u32`s or smaller already multiply exactly after conversion to `u64`; only the full word lacks a wider type |
| Just the high word, as Java's `Math.unsignedMultiplyHigh` | A caller that needs both would have to multiply again and rely on the compiler to join the operations on x86-64. A caller that needs only the high word can read `.high` |
| A rotation as a method, `x.rotate_left(n)`, as Rust and Kotlin | A number's type holds its constants, the ways into it and its representations; a rotation is none, and as a method it would be the one function on numbers called inside out. The method spelling's error gives the `math::` call |
| Rotations and bit counts in a module of bit functions, as Go's `math/bits` and C++'s `<bit>` | A second import in a hash and a second place to look for functions on integers; both belong beside the checked arithmetic in `math` |
| Go's one function, `bits.RotateLeft(x, k)`, a negative `k` rotating right | A right rotation by a variable needs a negation at the call, and an unsigned amount has no negative; Rust, Zig, C++, Java and C# name both directions |
| An `std::Unsigned` constraint for the rotations, as Go's are on unsigned types alone | A constraint for two functions; the bits of a signed rotation are the unsigned one's, as Rust and Java give it |
| Rust's `checked_rem`, `checked_neg`, `checked_pow`, and the `saturating_` and `overflowing_` forms | Go has none of them, and each is a line of what is built, which its error names: `overflowing_add` is `a +% b` and `math::checked_add(a, b) == null` |
| `T.parse` returning an error with a reason or position, as Go's `strconv.Atoi` and Rust's `parse` | An error type for two cases, not a number and out of range; a caller that wants the reason has the text and knows where it began |
| Correctly rounded math everywhere: CORE-MATH | Every function calls `fma`, so x86-64 needs two builds picked at the first call, or a software `fma` (`sin` 33 ns against musl's 5, `pow` 314 against 10), plus 273 KB a build. All for last bits that programs compare within a tolerance and no mainstream language gives |
| Another library: the platform's libm, LLVM libc, glibc's, SLEEF, Go's, Zig's or Rust's `libm` | The platform's answer differs by C library, version and CPU; LLVM libc is C++; Zig's and Rust's are musl's code; Go's and SLEEF's are less accurate |
| Vectors meeting the numeric constraints, as Zig's `@sqrt` and `@max` take a vector | `<` and `==` give a mask on a vector and a `bool` on a number, so `math::max`, `math::is_nan`, a sort and every literal and `T.INF` would split into two meanings, and a mask type per number type needs associated types |
| Any lane count, as Zig's `@Vector(8, f32)` and Odin's `#simd[8]f32`, or one chosen per target, as Zig's `suggestVectorLength` | Any count needs generics over a number, which the language doesn't have; a count per target makes a type, and a float sum's bits, depend on the build |
| `m.first()` giving the lane count where no lane is true | A value that reads as a position and isn't one, as Go's -1 from `IndexByte` |
| `simd::abs` giving `T.MIN` on a minimum lane, as `pabsd` does | A negative magnitude would disagree with scalar `math::abs` |
| Geometry arithmetic on arrays, as Odin's `[3]f32` or `distinct [3]f32` | An array has positions, not named axes. A distinct array adds a type name without adding fields |
| Go's unions as constraints, `~int \| ~float64` | Syntax for sets of numbers no program needs; four names cover them |

### Not yet

- **A `#pure` effect promise** waits for a rule that covers callees, including through function values, rather than a mark on operators alone.
- **Derived field-wise arithmetic and generic arithmetic constraints** wait for a way to express each operator's bounds and result, including associated types for a generic constraint.
- **`Matrix2<T>`, `Matrix3<T>` and `Matrix4<T>` in column-major order, `Quaternion<T>`, swizzles and access by axis** are outside the geometry vector API.
- **`%`, bitwise and wrapping operators on declared types, operators across instances such as `Quantity<U> * Quantity<V>`, and units of measure** are outside the declared arithmetic rules.
- **Typed vector conversions and `Vector4<f32>` ↔ `f32x4` conversions** wait for a need beyond explicit field conversions and SIMD loads and stores. Passing geometry vectors in an `export c fn` is a separate [C ABI question](c-abi.md#open-questions).
- **Other conversions between lane types, and general shuffles** (`i32x8` to `f32x8`, `u16x16` narrowed to `u8x16`, the halves of a `u8x32`) wait for a program that needs them. For a processor's byte shuffle and other instructions behind a run-time test, see [Optional CPU instructions](cpu-instructions.md).
- **A fast copy of a checked loop behind one guard (loop versioning)**, for checked loops other than sums (sums: Alternatives considered). A separate decision.
- **Correctly rounded math.** What would bring it: a common kind of program that compares trigonometric digits exactly with an outside source; a correctly rounded library fast without FMA; or glibc moving `sin`, `exp`, `log` and `pow` to correctly rounded code. A move changes last bits only, no source.
- **`std::math`'s transcendental functions written in Kova**, checked bit for bit against musl's C. Not needed for the same digits everywhere.
- **A shift amount of any integer type**, as Rust and Go take, if programs ask: loosening breaks nothing.
- **`_` as an inner array length, `[_][_]u8`**, once it is settled which inner literal's length counts.

## Open questions

### Deferred until a program needs it

100. **`f16` and `f128`.** Few programs need either, and adding them later changes nothing else.

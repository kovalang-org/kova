---
id: c-abi
title: C Interop and Raw Pointers
section: language
summary: Calling C through c.h, C structs and handles, raw pointers with std::ptr, #c marks, exporting a C library, and linking C
aliases: [c, ffi, abi, extern, cgo, bindings, pointer, ptr, unsafe, export, callback, cstring, handle, link, libs, sources, header, malloc, free]
section_aliases:
  raw-pointers: ["unsafe"]
---

# C Interop and Raw Pointers

- [Calling C](#calling-c): Declare C names in `c.h` and write `import c`.
- [C Types and Handles](#c-types-and-handles): Pass C scalar types and opaque handles with their C types.
- [C Fields and Unions](#c-fields-and-unions): Read packed fields and union members through their C spelling.
- [Raw Pointers](#raw-pointers): Use `std::ptr` for raw addresses and C strings.
- [C Call Marks](#c-call-marks): Mark restricted C calls in `c.h`.
- [Exports](#exports): Write `export c fn` for a function C calls by name; the build emits its header.
- [Callbacks](#callbacks): Write `c fn` for a function C calls through a pointer.
- [Exports with io](#exports-with-io): Take `io: std::Io` last; C's call gives the real one, a test a simulated one.
- [Linking](#linking): Set `[c]` in `kova.toml` to link sources and libraries.

C is declared once, in C: a `c.h` header that the compiler reads. There is no `extern`, no binding file and no `unsafe` block. C calls and raw pointer operations are visible on the line; only C calls need a [C call mark](#c-call-marks).

The compiler doesn't check what happens inside C or behind a raw pointer. On Linux and macOS, use `kova test --sanitize` for memory errors or `--sanitize=thread` for data races (`kova doc cli#flags`).

## Calling C

- Put a header named `c.h` beside `kova.toml` and `import c` in each file that uses it. Programs in `cmd/` share their package's `c.h` and `[c]` configuration. Use `kova init` if a standalone file needs C. It is an ordinary header: include the library's headers or declare functions by hand. A function or variable that it defines, not `static` or `inline`, is part of the program, for C sources too, and comes before a library's definition of the same name.
- `c::name` keeps C's spelling (`c::sqlite3_open`, `c::SQLITE_OK`); casing rules stop after `c::`.
- A numeric `#define` or enum constant is an untyped number that takes the type of its place: `let x = c::EINVAL` is `untyped-literal`, `let x: i32 = c::EINVAL` compiles. A string `#define` is a string literal.
- Function-like macros, `errno` and C globals aren't reachable (`c-macro`, `c-global`): wrap each in a `static inline` function in `c.h`.
- A C call takes no `io`, so no deadline or cancellation reaches inside it.

For the size of a C type, use `sizeof` in `c.h`. A macro with a cast can go behind a `static inline` function too:

```c c.h
#include <stdint.h>
#include <stddef.h>
#define NO_INDEX ((size_t)-1)
static inline size_t word_size(void) { return sizeof(uint32_t); }
static inline size_t no_index(void) { return NO_INDEX; }
```

```kova
import c
import std::testing

#c(never_blocks)
test "C sizes and constants" {
    testing::expect(c::word_size() == 4)
    testing::expect(c::no_index() == usize.MAX)
}
```

| C type | Kova type |
|---|---|
| `int`, `long`, `int64_t`, ... | fixed-width integer of that size and sign (`i32`, `i64`) |
| `unsigned __int128` (`kova_u128`), `__int128` (`kova_i128`) | `u128`, `i128` |
| `struct kova_u256`, `struct kova_i256` | `u256`, `i256` |
| `size_t` / `char` | `usize` / `u8` |
| `float`, `double`, `bool` | `f32`, `f64`, `bool` |
| `T*`, `const T*` (result or field) | `?Ptr<T>` |
| `void*` | `?AnyPtr` |
| typedef | alias under C's name: `c::uInt(n)` converts with the usual check |

| C parameter | You pass | C gets |
|---|---|---|
| struct by value | the struct, as in `c::ClearBackground(c::GetColor(0x122342ff))` | a copy, without `mut` |
| `const T*` | `x` | address of `x` for the call |
| `T*` | `mut x` | address of `x`, writable, for the call |
| pointer to items | `xs` or `mut xs` (array, slice, `List`) | address of the first item, non-null even for an empty run; pass the length yourself |
| `const char*` | a NUL-free literal or string `const`, a null-checked `ptr::CString`, or a byte buffer | the bytes; a buffer must hold its own NUL |
| any pointer | a `Ptr<T>` / `?Ptr<T>` you hold, or `null` | the pointer as is |

- Test an optional buffer first: `if pixels != null { c::show(mut pixels) }`. C can write the items, not replace the buffer.
- Any other `String` for a `const char*` is `c-string`: convert with `ptr::CString.from(own s) ?ptr::CString`, null when `s` holds a NUL byte. It doesn't copy.
- Variadic arguments (`c::printf`) take typed numbers of at most 64 bits, C strings, pointers and `null`. A bare integer literal or `c::` constant needs its C type written: `c::fcntl(fd, c::F_SETFD, i32(c::FD_CLOEXEC))` (else `untyped-literal`). A float literal passes as a `double`.
- `c::` types stay inside the package: a `pub` signature or field in a module other packages import can't name one (`c-in-pub`). A `pub const` may take its value from a `c::` number.

## C Types and Handles

Use the generated header for the [128- and 256-bit integers](#calling-c). All four types have 16-byte alignment. Without `__int128` support, C can pass pointers to the 128-bit types but can't read them or pass or return them by value.

On x86-64 Linux and Android, C compilers disagree on how to pass some `u128` and `i128` arguments. One example is a `u128` after five `int` arguments. If Kova reports `c-by-value`, pass each such argument by address: `mut` in Kova and a pointer in C.

The two 256-bit structs each hold `uint64_t words[4]`, least significant word first. The signed type uses two's complement. Don't cast a plain array's address: it may not be aligned.
- A C struct or union is named by its typedef when it has one (`c::div_t`, `c::z_stream`). A tagged one with no typedef is `c::struct_timespec`, `c::union_sigval`.
- C structs have no literal (`c-literal`): make one with `c::T.zero()`, then assign fields with `.`. A `char name[N]` field is `[N]u8`. A C struct is plain data, copied by `=`.
- A C struct that C keeps a pointer to must not move: hold it in an `indirect` field (`strm: indirect c::z_stream`).
- A pointer typedef (`c::gzFile`) already includes null; `?c::gzFile` is `optional-pointer`.

A struct or enum of yours with a raw pointer field, or a field whose type names a `c::` type, is a **handle**:

- It moves and has no automatic clone (`no-clone`).
- Its pointer field is used where it lies: compared, assigned, or passed to a `c::` or `ptr::` call. Pass a C struct field that holds pointers directly too, as in `c::IsAudioStreamProcessed(p.stream)`. Copying it into a local, literal, return or helper is `handle-pointer`. To take it out, `mem::replace(mut h.raw, null)`.
- Passing the pointer to a C parameter without `const`, or to `ptr::write`, changes the handle: the function takes it `mut` and is called with `->` (`c-changes`).
- If it owns a C resource, implement `std::Cleanup` and free it there (`kova doc ownership#cleanup`).
- It stays in the task that made it. Add `std::AnyThread` only if the C library allows the object on other threads, one at a time. Without it, a `spawn` that takes it, or a `#c(blocks)` function that takes or returns it, is `thread-bound`.

```c c.h
#include <stdlib.h>
```

```kova
import c
import std
import std::ptr

// `len` zeroed bytes from C's heap, freed when the value is dropped.
pub struct HeapBytes implements std::Cleanup {
    raw: Ptr<u8>,
    len: usize,
}

#c(never_blocks)
pub fn HeapBytes.zeroed(len: usize) ?HeapBytes {
    let raw: ?Ptr<u8> = ptr::cast(c::calloc(len, 1))
    if raw == null {
        return null
    }
    return HeapBytes{ raw: raw, len: len }
}

#c(never_blocks)
fn (b: mut HeapBytes)->cleanup() {
    c::free(b.raw)
}
```

## C Fields and Unions

Read a union member with `u.field`, with no extra mark. All members are one place for borrow checking. `c::union_name.zero()` initializes its storage to all zeroes. You must know which member C wrote before interpreting it.

After `.` on a C value, C field names include keywords, fields promoted from anonymous members, and object-like macros that expand to a field path. For an indexed or computed macro, put a `static inline` accessor in `c.h`.

Read or assign a packed field normally. An argument that only reads an off-alignment field, or a slice of it, is an aligned copy. A `mut` argument for an off-alignment field uses a temporary copy and writes it back; taking its address with `ptr::of` is `off-alignment`. Bit-fields and fields without a Kova type can be carried in a whole C value, but need a C accessor to read or change them individually. A struct or union with an unnamed bit-field that GCC and Clang pass differently on the target, as `union { float value; unsigned : 0; }` on Linux, can't cross by value to or from C (`c-by-value`): pass its address, `mut` in Kova and a pointer in C.

A bit-field declared with `__int128` or `unsigned __int128` is an exception: Kova can't hold the whole struct or union (`not-built`). Keep it in C and pass a pointer to it instead.

On x86-64 Linux, GCC and Clang can disagree on how to pass a packed struct or union (`c-by-value`). A byte followed by a struct of `unsigned` bit-fields puts that struct off alignment. In an array of five-byte packed structs starting with a four-byte integer, the second integer is off alignment. In both cases pass the whole value by address. This restriction doesn't apply to plain packed structs of integers or to values larger than 16 bytes.

On x86-64 Android, a union where another field shares the last 8 bytes of a `long double`, as `union { long double x; double parts[2]; }`, can't cross by value (`c-by-value`): Clang doesn't follow the platform's calling convention for it. Pass its address. If the other field's first 8 bytes hold an integer, as in `union { long double x; uint64_t words[2]; }`, it can cross.

A C struct or union that holds an array with no items (`[]` or `[0]`), even inside another struct, union or array, can't cross by value (`c-by-value`). You can hold, copy and borrow it. Pass its address instead: `mut` in Kova and a pointer in C. A one-item array (`[1]`) is an ordinary array.

## Raw Pointers

A raw pointer is `Ptr<T>`, and C's `void*` is `AnyPtr`; both are built in, and no module declares either name (`builtin-name`). `*` writes no type: C's, Zig's and Rust's `*T` is `star-type`, whose fix writes `Ptr<T>`, and `*void` `AnyPtr`. There is no `void` (`void-type`). `Ptr<T>` is never null, `?Ptr<T>` may be. There is no `*p`, `&x`, `p[i]` or `p + i`, and `unsafe { }` is `unsafe`. Everything goes through `import std::ptr`. A pointee is a number, `bool`, raw pointer, `c struct` or `c::` type; `Ptr<String>` and other Kova owners are `pointer-type`.

| Call | Does |
|---|---|
| `ptr::read(p) T`, `ptr::write(p, x)` | copy a value out or in |
| `ptr::add(p, i) Ptr<T>` | advance `i` items, unchecked |
| `ptr::read_string(p) ?String` | copy a NUL-terminated string; null for a null `p` |
| `ptr::read_bytes(p, n) List<u8>` | copy `n` bytes from a `Ptr<u8>` or an `AnyPtr`; a null pointer gives an empty list for `n == 0`, panics otherwise |
| `ptr::copy(mut buf, p)`, `ptr::copy(p, items)` | copy a run of items between a slice and C's memory, the destination first, into a buffer you already hold; the slice gives the count |
| `ptr::cast(p)` | retype a pointer, only as the value of a typed `let`/`var`: `let q: ?Ptr<u8> = ptr::cast(vp)` |
| `ptr::of(x)`, `ptr::of(mut x)` | address of `x` for C to keep past the call |
| `ptr::call(f, args...)` | call a C function pointer, a `c fn(...)` value included |

- A `?Ptr<T>` is null-tested before `ptr::read`, `ptr::write` or `ptr::call` (`optional-use`). `read`, `write` and `add` take a `Ptr<T>`, and an `AnyPtr` isn't one (`type-mismatch`): cast first. `Ptr<T>` widens to `AnyPtr` without a cast, like `T *` to `void *` in C.
- `ptr::cast` anywhere else is `pointer-cast-place`. The type you cast to is your claim; nothing checks it.
- After `ptr::of`, keep the place alive and at one address while C holds it. Only returning a local's address is caught (`return-address`).
- A read view of a record made only of numbers, `bool`s, `String`s and such records is a snapshot held as a copy, so `ptr::of` of a part of it would be the copy's address and is `borrow-copy`: take the address through a writable view, as `ptr::of(mut name.id)` in `for name in mut names`, or copy the part into a local first (`.clone()` for a part that owns).

`ptr::read(p).field` reads only that field, not the whole C record.

To read part of a mapped file or a C buffer, fill a buffer the program holds; cut it to copy fewer items. The copy allocates nothing:

```kova
import std::ptr

// Fills `buf` from a mapped region, `base` as `mmap` returned it, from byte `off` on.
pub fn read_at(base: Ptr<u8>, off: usize, buf: mut []u8) {
    ptr::copy(mut buf, ptr::add(base, off))
}

// The first `n` bytes there into `buf`, which holds at least `n`.
pub fn read_some(base: Ptr<u8>, off: usize, buf: mut []u8, n: usize) {
    ptr::copy(mut buf[0..<n], ptr::add(base, off))
}

// And back, from a slice of the program's to C's memory.
pub fn write_at(base: Ptr<u8>, off: usize, bytes: []u8) {
    ptr::copy(ptr::add(base, off), bytes)
}
```

- `ptr::copy` takes a `Ptr<T>` or `?Ptr<T>` of the slice's items, which are plain data. A `[]u8` also takes an `AnyPtr` or `?AnyPtr`. The two may overlap. A null pointer copies nothing for an empty slice and panics for any other.
- The slice written carries `mut`, so swapped arguments don't compile (`copy-order`), and neither does a count (`ptr::copy(dst, src, n)`). Two slices copy with `dst[..] = src`.
- `c::memcpy` or `c::memmove` given a slice, a list, an array or a string is `c-memcpy`: nothing checks its count against the buffer. Its fix is `ptr::copy`. Between two raw pointers, `c::memcpy` is allowed.

## C Call Marks

Every named function, method, `export c fn`, `c fn`, `cleanup` or `test` whose own body calls `c::...` or `ptr::call` carries one mark on the line above. A missing mark, or a mark on a function that can't reach C at all, is `c-call-mark`. Other `ptr::` operations, such as `ptr::of`, `ptr::read` and `ptr::write`, don't need a mark. Callers of a marked wrapper need none. Anonymous functions and iterators can't call C directly.

| Mark | Use when the C work | Effect |
|---|---|---|
| `#c(never_blocks)` | is quick and bounded, never waits | runs in place; unchecked promise |
| `#c(blocks)` | may wait or run long, and is safe on another thread | on the epoll runtime the task parks while the wrapper runs on a pool thread |
| `#c(thread_bound)` | may wait or run long, and must stay on this thread | runs in place; the whole executable uses one thread per I/O task |

- Under `#c(blocks)` the receiver, parameters and result cross threads, so each needs `std::AnyThread` (`thread-bound`), and the signature can't take `std::Io` (`blocks-io`).
- When unsure, `#c(thread_bound)` is always correct. In a Kova executable, `note[threaded-io]` explains that a reachable mark selected the threaded I/O runtime; it isn't an error. On a C library export, the mark means the call runs on the host thread that entered it. The C caller doesn't have to start a Kova thread or select a runtime.

## Exports

`c` before a declaration says that C meets it, and `export` that it is part of the package's C API, in its header:

| | C meets it inside the package | In the C API |
|---|---|---|
| Function | `c fn on_row(...)`: C calls it through a pointer ([Callbacks](#callbacks)) | `export c fn tally_new(...)`: C calls it by name |
| Struct | `c struct Vertex { ... }`: has C's layout | `export c struct Point { ... }`: its fields are in the header |
| Constant | | `export c const TALLY_OK: i32 = 0` |

`export` never stands alone: JavaScript's is `export js fn` (`kova doc javascript`). `export c` works from any module: `public` in `kova.toml` says only what other Kova packages import. `pub` is independent too, and comes first: `pub export c fn`, `pub c struct`. `c` isn't reserved: `let c: u32 = 1` is legal.

`export c fn` adds a C entry point to an ordinary function, which Kova code and tests still call normally. It is a free function (the `attach` rule doesn't apply), and its written name is the C symbol. Prefix it yourself with the package's `name` from `kova.toml` and an underscore to avoid collisions, as in `tally_new` for `name = "tally"`. A reserved C library name such as `write` is `export-name`.

| Kova parameter or result | C header | Meaning |
|---|---|---|
| `n: u32`, `p: Point` (`export c struct`) | `uint32_t n`, `Point p` | by value |
| `x: T` (your struct or enum) | `const T *x` | borrowed; C sees an opaque struct |
| `x: mut T`, `out: mut u64` | `T *x`, `uint64_t *out` | borrowed, writable |
| `x: own T` | `T *x` | C gives it up; it is dropped unless the body moves it on |
| returns `T` | `T *` | a new object that C owns and later passes to an `own` parameter |
| `x: ?T`, `x: own ?T`, returns `?T` (opaque handles) | same pointer | NULL is `null`; `mut ?T` is rejected |
| `s: String`, `xs: []u64`, `buf: mut []u8` | pointer plus `s_len`, `xs_len`, `buf_len` | slices of numbers or `bool` |
| `buf: ?Ptr<u8>`, `len: usize` | `uint8_t *buf`, `size_t len` | nullable buffer; the pointer type does not express `const` |
| `ctx: ?AnyPtr`, `f: c fn(?AnyPtr, []u8)` | `void *ctx`, `void (*f)(void *, const uint8_t *, size_t)` | raw pointer, C function pointer |
| `io: std::Io`, last | nothing | C's call gives the real `io` ([Exports with io](#exports-with-io)) |

- `src: []u8` gives C `const uint8_t *src, size_t src_len`. For strings and slices, `(NULL, 0)` means empty. NULL with a nonzero length or for a required pointer panics at entry. To distinguish absent from empty, use `?Ptr<u8>` and a length, not `?[]u8`. Check for `null` before reading.
- An `export c fn` can't return `T!E`, `String` or a slice (`export-type`): return a status and write results through `mut` parameters or a caller's `mut []u8`. A number, `bool` or `export c struct` is returned as a copy, also when written `in` a parameter; no other result can be `in` one. To give C a new object or NULL, as a constructor that may fail does, return `?T`: `return null` gives NULL.
- A type C holds only as an opaque pointer has no mark: the header declares it from the signatures that name it. `c struct` and `export c struct` have C layout and are copied: fields are numbers, `bool` or other `c struct`s, at least one. An exported signature or an `export c struct`'s field that names a plain `c struct` is `export-type`: C's callers need its fields, so write `export c struct`.
- `export c const TALLY_OK: i32 = 0` becomes `#define TALLY_OK INT32_C(0)`. The name starts with the package name in capitals (`export-name`). Only fixed-width integers through 64 bits can be exported as constants. Return a wider value from an `export c fn` instead.
- To call a function pointer C hands you, declare the parameter or field as `c fn(...)` (`?c fn(...)` if NULL is allowed) and use `ptr::call` in a marked function (`tally_visit` below). Pass a slice as one argument in Kova; C gets its address and length as two arguments. A `ctx` that C passes back must stay valid while C holds it.
- An `export c fn` that itself calls `c::...` or `ptr::call` has its [C call mark](#c-call-marks) on the line above, as `tally_visit` does; one that only calls Kova has none.

A package with no `main` and an `export c fn` builds as a C library (`kova doc cli#build-outputs`). A `.test.kova` file exports nothing (`export-place`):

```kova
import std::ptr

struct Tally {
    values: List<u8>,
}

export c fn tally_new(values: []u8) Tally {
    return Tally{ values: values.clone() }
}

// The callback borrows the bytes for the duration of the call.
#c(thread_bound)
export c fn tally_visit(t: Tally, f: c fn(?AnyPtr, []u8), ctx: ?AnyPtr) {
    ptr::call(f, ctx, t.values)
}

// Returns -1 when there is no first byte.
export c fn tally_first(buf: ?Ptr<u8>, len: usize) i32 {
    if buf == null || len == 0 {
        return -1
    }
    return i32(ptr::read(buf))
}

export c fn tally_free(t: own ?Tally) {}
```

`tally.h` then declares (guards, includes and doc comments left out):

```text
typedef struct Tally Tally;
Tally *tally_new(const uint8_t *values, size_t values_len);
void tally_visit(const Tally *t, void (*f)(void *, const uint8_t *, size_t), void *ctx); /* ctx may be NULL */
int32_t tally_first(uint8_t *buf, size_t len); /* buf may be NULL */
void tally_free(Tally *t); /* t may be NULL */
```

Include the generated header by its quoted path. With `-Ikova-out/dev`, a package named `time` can hide the system `<time.h>`. If that package defines `export c fn tick() u32 { return 1 }`, put `host.c` beside `kova.toml`:

```text
#include <time.h>
#include "kova-out/dev/time.h"

int main(void) {
    return tick() != 1 || time(NULL) == (time_t)-1;
}
```

On Linux, run `kova build` then `cc host.c kova-out/dev/libtime.a -o host && ./host`.

An `export c const` appears in the generated C header as a typed macro. Its name starts with the uppercased package name and `_`, and cannot collide with a standard C or POSIX macro (`export-name`).

The header reserves `kova_u128` and `kova_i128` for its own types. Don't use them as exported parameter or field names (`export-name`).

An `export c fn` name cannot be `main`, a C or C++ keyword, end in `_t`, collide with a standard header macro, take a reserved library symbol or begin with `posix_` or `pthread_`. A `c fn`, whose name C never sees, only can't be `main`.

Two `c fn(...)` types match only if their signatures match, including nullability and parameter modes, even if C would spell them alike. A matching C callback typedef and `c fn(...)` type can pass across the boundary without a cast, but are distinct as type arguments. Test a nullable function pointer against `null`; don't compare two function pointers for identity.

C can call a library export first from any host thread, including concurrent calls. Runtime threads started by the outermost export call are joined before it returns.

The runtime reuses thread-local state across calls on the same host thread. If each call starts tasks, grouping the work into fewer calls can save thread starts and joins.

A panic in a library, including a NULL where an export requires a pointer, writes its message and source location to standard error and ends the host process (`SIGABRT` on Linux, macOS, Android and iOS, `TerminateProcess` with code `0xC0000409` on Windows). There is no status to catch it by. A library installs no fault handler. A bad memory access or a stack overflow is the host's to handle.

On Windows, only the package's `export c fn` declarations publish DLL functions. Leave `__declspec(dllexport)` and linker export directives out of the C code and static libraries you link into the DLL.

Call exports only outside the Windows loader lock, never from `DllMain` or a thread-detach callback. Each DLL has its own runtime. Give a handle back to the DLL that made it, never to `free`, another DLL or a Kova program's runtime. Before unloading, stop new calls, wait for all calls to return, release the handles and retire all pointers into the DLL, including callbacks. The calling threads can live on. You can also leave the DLL loaded until the process ends.

After the last `FreeLibrary` unloads the DLL, loading it again starts it afresh. On Linux with glibc and on macOS a shared library can stay loaded after `dlclose`, keeping its state. On Android, Kova links the `.so` with `-Wl,-z,nodelete` so it stays loaded for cleanup when the calling threads exit. Keep that flag when linking the `.a` into your own shared library.

## Callbacks

Where C takes a function pointer, pass a `c fn` by name; an `export c fn` with no `io` works too:

```c c.h
#include <stdlib.h>
```

```kova
import c
import std::ptr

// `qsort` declares both parameters `const void *`: each is a pointer to an item.
c fn compare_i32(a: Ptr<i32>, b: Ptr<i32>) i32 {
    let x: i32 = ptr::read(a)
    let y: i32 = ptr::read(b)
    if x < y {
        return -1
    }
    return i32(x > y)
}

#c(never_blocks)
pub fn sort(xs: mut []i32) {
    c::qsort(mut xs, xs.len(), 4, compare_i32)
}
```

- **C's `void *`**: declare the type it really points to, and check that the caller passes that type. A context you passed as `mut count` is `count: mut u64`, or `state: mut Counter` for a struct of yours; one C may pass as NULL is `?Ptr<u64>`; one you only hand on is `?AnyPtr`.
- **C's `const void *`**: `state: Counter`, without `mut`, reads a struct of yours. Of a number it is `a: Ptr<i32>`, as above: `a: i32` would be C's `int`, passed by value.
- **Pass the context the callback expects.** For `state: mut Counter` pass `mut counter`, not `mut counter.hits`. For numbers, `bool`s and `c struct`s, Kova compares the `void *` arguments with the `void *` parameters of all callbacks passed by name. For a list, array or slice, the item's type counts. If an argument fits none of those parameters and a parameter fits none of those arguments, you get `c-context`. A buffer is allowed beside a match: C might read the buffer itself.
- **Check which address C actually passes back**, and whether the callback may write to it. Kova can't tell which arguments go together. A match elsewhere can hide a mistake. This check doesn't reject raw pointers or cover callbacks in variables or variadic extras. A `null` or untyped `void *` argument, or an `AnyPtr` or `?AnyPtr` callback parameter, stops this check for the whole call.
- Any other parameter has the type `c.h` gives it by the table in [Calling C](#calling-c): `const char *` is `?Ptr<u8>`, `int` is `i32`. A mismatch is `type-mismatch`, whose fix gives the declaration to write.
- A `c fn` needs a [C call mark](#c-call-marks) only if its own body calls `c::...` or `ptr::call`.
- It takes no `io` (`export-io`). A callback that needs I/O records what it needs into its context, and its caller does the I/O after C returns.
- A `c fn` that its module never passes to C is `c-callback`: write `export c fn` if C calls it by name, or remove `c`. A direct call, or a use in a test, doesn't count. A `pub c fn` isn't checked, since another module may pass it.
- A `c fn` in a `.test.kova` file is a test's callback.

## Exports with io

An `export c fn` that reaches files, the network, clocks or processes takes `io: std::Io` last, as `main` does. The header leaves it out: C's call gives the function the real `io`, which has no time limit and no stop. A Kova caller, a test included, calls the same function as any other and passes its own `io`, so a test runs the library's own body on a simulated world (`kova doc tests#simulated-worlds`). A store that C programs share, one file a key:

```kova
import std
import std::fs

struct Stash {
    dir: String,
}

fn (s: Stash).put(key: String, value: []u8, io: std::Io) !std::IoError {
    var draft = try fs::Draft.open("${s.dir}/${key}", io)
    try draft->write(value, io)
    try (own draft).finish(io)
}

export c fn stash_open(dir: String) Stash {
    return Stash{ dir: dir.clone() }
}

export c fn stash_close(s: own Stash) {}

// 0, or -1 when the value can't be stored.
export c fn stash_put(s: Stash, key: String, value: []u8, io: std::Io) i32 {
    let done: !std::IoError = s.put(key, value, io)
    if done.error != null {
        return -1
    }
    return 0
}
```

C calls `stash_put(s, key, key_len, value, value_len)`, and the store's test, its module's test file, calls it with a simulated disk:

```kova test
import std
import std::fs
import std::testing

test "put replaces the value whole" (sim: testing::World) {
    let io: std::Io = sim.io()
    try fs::mkdir("/stash", io)
    let s: Stash = stash_open("/stash")
    testing::expect(stash_put(s, "a", "one", io) == 0)
    testing::expect(stash_put(s, "a", "two", io) == 0)
    testing::expect(stash_put(s, "no/dir", "x", io) == -1)
    var from = try fs::FileReader.open("/stash/a", io)
    testing::expect(try from->read_all(64, io) == "two")
    stash_close(own s)
}
```

- Only C's call by name gives the `io`, so Kova code can't hand C a way back to the real one: such a function is no function pointer, ours or C's, and Kova neither calls `c::stash_put` nor passes its address (`c-callback`), and a [`c fn`](#callbacks) takes no `io` (`export-io`).
- No other capability: derive `let cpu = io.cpu()` in the body. Tasks spawned on `io` or `cpu` end with their `taskgroup`, and the threads they ran on are joined before the outermost export call returns, so nothing runs in the host between calls.
- The `io` costs at most about 1 ns more at the entry (7 instructions on x86-64), two words set to zero on the stack; nothing is set up per call.

## Linking

```toml
targets = ["linux-x86_64", "linux-arm64", "windows-x86_64"]

[c]
libs    = ["z"]                # linked as -lz
sources = ["vendor/fold.c"]    # .c or .S files of the package

[c.windows]
sources = ["win/console.c"]
libs = ["user32"]

[c.linux]
sources = ["term/console.c"]

[c.linux-arm64]
sources = ["term/scan.S"]
```

- `[c]` applies everywhere. To add C for some targets, list the package's [targets](platforms.md#what-a-package-is-for) above every table. The build takes `sources` and `libs` from `[c]`, then the OS table, then the exact target table, whatever their order in the file. Give each table once. The same source can appear in tables that never apply together, but not twice for one target.

- `libs` are bare `-l` names: `"z"`, not `"-lz"` or `"libz.so"` (`manifest-value`). Libraries and headers outside the default paths are found through `LIBRARY_PATH` and `CPATH`; there is no pkg-config.
- Only `[c.macos]` and exact Mac tables such as `[c.macos-arm64]` take `frameworks = ["CoreFoundation"]`. Give bare names, not paths or `CoreFoundation.framework`. Kova links `-framework CoreFoundation` after the `-l` libraries. As with `libs`, it takes names from the package and its dependencies, keeping each once at its last position. Give each name only once per list. `kova check` does not link, and development tests can run in memory. Use `kova build` for a program or `kova test --release` for tests to check the link.
- `sources` are paths from `kova.toml`'s directory, with `/`, never `\` or `:`, and no name in them ends with `.` or a space. Assembly is `.S`; `.s` is rejected. `c.h` can include a source's header by path (`#include "vendor/fold.h"`).
- A fetch keeps `c.h`, the files in `src/` (except `testdata/`) and the top-level directories of sources listed in any C table, even for a different target. It skips symbolic links. A source at the package root brings no other files with it. Even without `[c]`, you can put a header at `src/platform/gl.h` and write `#include "src/platform/gl.h"` in `c.h`. Keep external SDKs outside the package and put their header directories on the C include path instead.
- No compiler or linker flags in the manifest (`manifest-key`). If an imported header needs a macro, put the `#define` before its `#include` in `c.h`: for PCRE2's 8-bit API, `#define PCRE2_CODE_UNIT_WIDTH 8` before `#include <pcre2.h>`, then call the actual 8-bit symbol (for example, `c::pcre2_config_8`). A separately compiled `.c` file that includes the library header needs the same definition, either in its own source or by including `c.h`.
- For `windows-x86_64` or `windows-arm64`, unpack [llvm-mingw](https://github.com/mstorsjo/llvm-mingw/releases/tag/20261215) (the `ucrt` archive for the machine you build on) and add its `bin` to `PATH`, or set `CC` to its `clang.exe` on Windows. This also works from Linux and macOS with their own llvm-mingw. Kova cannot build with `cl` or `--sanitize` on Windows.
- Use MinGW-w64 libraries built for the UCRT. For `libs = ["foo"]`, supply `libfoo.a` or `libfoo.dll.a` on `LIBRARY_PATH`; for the latter put the DLL beside the executable too. Kova doesn't copy DLLs. For C++, build the library separately and expose a C interface. When cross-compiling, give extra header directories as `-I` arguments in `CC`, not through the host's `CPATH`.
- On Windows, C `long` has 32 bits, including the result of `strtol`. C text streams write `\n` as CRLF; Kova writes LF. Flush buffered C output before writing to the same handle from Kova.
- On Linux and macOS, C is compiled and linked with `$CC`; when unset, `clang` if found (dev) or `cc` (`--release`). Kova's runtime comes prebuilt with `kova` (on Linux for glibc 2.34 or later), so `$CC` and its flags don't reach it; only `--sanitize` and a build for another Linux compile it, with Clang.
- For `macos-arm64`, Kova assumes the M1 and macOS 15.0 in `c.h`, matching package C with Apple Clang. A different `$CC` or `-mcpu` flag can change which `#if` branch C takes without changing Kova's choice. Keep CPU-dependent code in `.c` sources behind a stable declaration.
- For [Android (preview)](platforms.md#android), Kova uses the NDK's Clang, even for a library written entirely in Kova. A package named `tally` gives you `tally.h`, `libtally.so` and `libtally.a`. Package the `.so` with your app or link the `.a` into your own shared library with the command in `tally.h`. Use just one of them.
- For [iOS (preview)](platforms.md#ios), the framework's module name is `Kova_` followed by the package name. In C, write `#include <Kova_tally/Kova_tally.h>`. With modules enabled, Swift and C link Security, CoreFoundation and the package's `libs` automatically. With C modules off, add the `-framework` and `-l` flags from the header. Set search paths in Xcode for libraries outside the SDK.
- For a Windows library named `tally`, include `tally.h`, link `tally.lib` (for example, `cl host.c tally.lib`) and put `tally.dll` beside the executable. The `.lib` is an import library, not a static copy. MSVC, Clang and MinGW can all link it. Or load `tally.dll` with `LoadLibraryW` and look up each `export c fn` by its written name with `GetProcAddress`. No separate Kova runtime is needed.
- A host links a built `.a` with the flags at the top of its header, including `-lm`, the package's `libs` and any macOS frameworks. On Linux the library needs glibc 2.34 or later, where threads are in the C library itself and need no `-pthread`, as on macOS.
- Kova's runtime names its C functions and variables `kova_…`. A program whose exports or C define or use one of them, or whose `c.h` links a function or variable by one, is `error[c-name]`: rename yours. A macro, type or constant spelled so is fine. In a built library only the exports are public, so the rule concerns only the package's own C and exports: a host that links the library may use those names.
- On Linux the program is a position-independent executable on every distribution, so a static library in `libs` must be compiled position-independent (`-fPIC` or `-fPIE`), as distributions build theirs; the link refuses one that isn't.
- Memory is freed by the side that allocated it: free C's with C's function, and Kova's through an `own` export.

# C ABI and low-level control

Part of the [design brief](README.md). Related: [Memory](memory.md) (raw pointers, `ptr::`, parameter modes), [Names, modules and packages](modules.md) (packages, platform suffixes), [Builds](compiler/build.md#implementation) (native compilation and the C front end).

- **No GC, no separate runtime to install and no host initialisation call.** An executable's start-up installs the panic and stack-overflow handlers. A C host keeps control of its signals.
- **Pure programs use [shipped C support](compiler/build.md#shipped-c-support) without a C toolchain.**
- **Low-level control is fixed-width integers, explicit wrapping arithmetic (`a +% b`), first-class SIMD vectors ([Expressions](expressions.md#simd-vectors)) and byte-order reads and writes (`u32.from_little_endian(b)`).** A declared layout with its byte order (question 306), alignment control (question 307), struct-of-arrays layout and checked reinterpretation of bytes wait until a program needs them. A C struct of `c.h`, packed or over-aligned, is laid out as C lays it out.

Two ideas carry the boundary with C:

- **A C declaration is written once, in C.** A package's `c.h` is an ordinary header, and the build reads it. Nothing describes a C function a second time, so nothing can go stale.
- **A pointer that crosses the boundary is a parameter mode.** `const T*` is read-only and `T*` is `mut`, in both directions. Most code at the boundary holds no raw pointer and calls nothing of `ptr::`.

## Calling C

- **A package that uses C has a `c.h` beside its manifest.** It includes the library's headers, and may declare a function or a struct by hand. Its programs in `cmd/` share it; a standalone file has none, and its `import c` is an error that names `kova init`. The language has no `extern` declarations and no binding files.
- **`import c` binds it, and `c::name` is C's `name`, spelled as C spells it:** `c::sqlite3_open`, `c::SQLITE_OK`, `c::FILE`. The capitalisation rules stop at `c::`. C's `struct stat` is `c::struct_stat`, `enum color` is `c::enum_color`, `union sigval` is `c::union_sigval`. The name is the one in the library's documentation, and the one an agent already knows. `import c` takes no alias.
- **A `c::` call is unchecked, and `c::` is its mark.** It takes no `unsafe` block, which would sit on every such line and tell the reader nothing more; a package has none ([Memory](memory.md), Raw pointers). Asked what is unchecked, the compiler lists `c::` calls, `ptr::` calls and the functions with a raw `Ptr<T>` in their signature.
- **C's types become types that already exist here** (first table below). A typedef keeps its name as an alias, so `c::uLong(n)` converts with the usual check and is right on every target, whatever `unsigned long` is there. `size_t` is `usize` by that name only; `ssize_t`, `ptrdiff_t` and the rest are the integer of their width.
- **A C function borrows the argument for a pointer parameter for the call** (second table): `x` read-only and `mut x` with `mut`, as any call here does. Of a slice, a `List` or an array it borrows the first element; the length is a separate argument, because only C's signature says where it goes. An empty one passes an address with nothing behind it, never NULL (C's `memcpy(dst, NULL, 0)` is undefined); `null` is how a call passes NULL. A `String` is no buffer for C to write: the buffer is a `List<u8>` or an array. An address C keeps past the call is `ptr::of(x)` ([Memory](memory.md)), as zlib's `next_in` or a callback's context registered now and used later.
- **C's `void*` is `?AnyPtr`:** a pointer to something the program can't name. It is held, compared and passed, and never followed: `ptr::read`, `ptr::write` and `ptr::add` take a `Ptr<T>`, and an `AnyPtr` isn't one. Anything a pointer parameter takes, a `void*` parameter takes, and any `Ptr<T>` is accepted where an `AnyPtr` is expected, in our own code too. It matches one level deep: `mut p` for a `void **` takes a `p: ?AnyPtr`.
- **A raw pointer becomes another pointer type only by `ptr::cast(p)`, as the value of a `let` or a `var` that writes the type:** `let item: ?Ptr<c::struct_item> = ptr::cast(node.data)`, `let in4: ?Ptr<c::struct_sockaddr_in> = ptr::cast(ai.ai_addr)`, `let buf: ?Ptr<u8> = ptr::cast(c::malloc(n))`. Nothing gives a pointer a type silently, and the type claimed stands on the line. Null is carried. The target is a pointer to a type C can read; no cast gives a pointer to one of ours ([Memory](memory.md)), an integer or a function pointer. A cast the line doesn't need doesn't compile, and a handle's pointer can't be cast ([A C handle](#a-c-handle)). The type is the writer's claim, checked by nothing. Go writes `(*T)(unsafe.Pointer(p))`, Rust `p.cast::<T>()`.
- **A C string is a literal, a named string constant, or a `ptr::CString`.** Any other text may hold a NUL byte, which C would read as its end: `"a.txt\0../../x"` from a request opens `a.txt`. `ptr::CString.from(own s)` takes an owned `String` and gives a `?ptr::CString`, null where `s` holds a NUL, with no copy (an owned `String` already has a NUL after its bytes). It passes where C takes a `const char*`, read-only, for the call. A literal with `\0` inside, given as a C string, doesn't compile. Never a panic: text from a client mustn't stop the process. Where C takes the length too, pass `s.bytes()` and its length, and no NUL matters.

```rust
let c_path = ptr::CString.from(path.clone())
if c_path == null {
    return DbError.BadPath
}
let code = c::sqlite3_open(c_path, mut raw)
```

- **A C pointer is `?Ptr<T>`, because C can't promise it isn't null.** A result is tested for null before it is used. A `Ptr<T>` can be a local or a field, compared, and passed back to C. Reading through one is `ptr::read(p)`, item `i` of a C array `ptr::read(ptr::add(p, i))`, a C string `ptr::read_string(p)`, `n` bytes `ptr::read_bytes(p, n)` (a null `p` with `n` 0 is empty; with `n > 0` it panics), and into a buffer the program holds `ptr::copy(mut buf, p)`, which `ptr::copy(p, bytes)` reverses. Each copies, and each is the mark of its line ([Memory](memory.md)). There is no view of C's memory: nothing says how long C keeps it, and a function given one may call the C that frees it.
- **A struct parameter takes a value, not a place.** `c::ClearBackground(c::GetColor(0x122342ff))` needs no local. C gets the same copy for a field, `c::IsAudioStreamProcessed(p.stream)`. That direct use doesn't give the caller another way to the pointers in the field ([A C handle](#a-c-handle)). An `indirect` field can't supply the copy.
- **A C struct is created zeroed and then assigned to:** `var st = c::struct_stat.zero()`. It has no literal. C structs gain fields between platforms and versions, and a literal that names every field would break on each.
- **A C struct that must stay at one address is an `indirect` field.** Its bytes live on the heap, and only the owner moves ([Memory](memory.md): how long the address holds). It isn't read whole: a copy at a new address is what the word is there to prevent. Unions and function pointers: [C structs, unions and function pointers](#c-structs-unions-and-function-pointers), below.
- **A handle from C is owned by a struct that implements `std::Cleanup`**, whose `cleanup` calls the library's free function. Memory is freed by the side that allocated it.
- **That struct is an owner, a C call that may change the object needs it `mut`, and it stays on the task that made it unless its type says `std::AnyThread`** ([A C handle](#a-c-handle), below).
- **A number from C is that number, as if written where its name stands:** a `#define` that folds to a number (a cast or a `sizeof` in it included) and an enum constant alike. It has no type of its own: it takes the type its place asks and must fit it, and alone, as `let x = c::FOO`, it needs one, as `let x = 5` does; the error gives C's. Its value is C's, worked out in C's type, so `((size_t)-1)` is 18446744073709551615. A `#define` of a string is a string literal. Two names of one value can't be two arms of one `match`.
- **A `#define` that expands to the name of a typedef, function or variable is that type, function or variable**, however many macros, `##` and parentheses it takes to get there: `#define z_off_t off_t` when `off_t` is a typedef, `#define deflate z_deflate`, or pcre2's `pcre2_compile`, which is `pcre2_compile_8` when `c.h` asks for 8-bit code units. `c::z_off_t` names the type both in declarations and in conversions. The library's documentation writes the macro's name, not the name it expands to. For a macro that spells out a type instead, as `#define Word unsigned long`, give it a typedef in `c.h`: `typedef Word MyWord;`, then write `c::MyWord`.
- **Any other value or call macro, a C global, and a type with no form here are reached through a typed `static inline` function written in `c.h`.** That covers a function-like macro, `errno`, `stderr`, `optind`, `long double`, `_Complex`, vectors, `va_list` and a function declared without a prototype; the error gives the function to write. `stderr` is a variable in one C library and a macro in another, and `errno` a macro in all, so the function is the one spelling right everywhere, and a bare name would read as a constant. An inline function is called like any other.
- **A variadic function such as `c::printf` can be called.** The extra arguments are numbers of at most 64 bits and pointers. To pass a wider integer, write a `static inline` wrapper in `c.h` with a fixed parameter. A number with no type of its own there, a literal or a `c::` number, is written with one, `c::fcntl(fd, c::F_SETFD, i32(c::FD_CLOEXEC))`: no parameter gives it a type, and C reads the width its documentation says, which nothing checks. `null` there is a null pointer.
- **A C name that is a reserved word here is still spelled as C spells it.** After `c::`, and after the `.` that follows a C struct value, a reserved word or a type's name is read as a name: `c::lock(…)`, `ev.in`, `ev.data.u32`.
- **`c::` names stay inside the package.** A signature that another package can see can't mention one. A package's public API is then the same on every target, and two packages never have to agree on a C declaration. A `pub` constant may take its value from a `c::` number, `pub const BUSY: i32 = c::SQLITE_BUSY`: a value is no declaration. Nor does a `c::` name stand in what a C header shows, the signature of an `export c fn` or an `export c struct`: the header can't include `c.h` (`c-in-export`). A `c fn` may name `c::` types.
- **A wrapper takes no `io` for C's sake.** C can't be handed one, so its limit, its stop and its world wouldn't hold for the call: `db.exec(sql, io.within(2s))` would read as bounded and not be. A `c::` call takes no capability, so it runs to its end, as a computation does ([Concurrency](concurrency.md)). A limit for a C call is a value the library takes, as `c::sqlite3_busy_timeout(db.raw, …)` or a `std::Stop` its callback asks; a loop over C calls asks `io.cancelled()` where the loop is written.

| In C | Here |
|---|---|
| `int`, `unsigned long`, `int64_t` | The fixed-width integer of that size and sign on the target, such as `i32` |
| `unsigned __int128`, `__int128` | `u128`, `i128` where the C compiler supports them |
| `struct kova_u256`, `struct kova_i256` | `u256`, `i256` with the [layout below](#wide-integers) |
| An `enum` | The integer the target's C compiler gives it, written by its name, `c::CURLcode`: C doesn't hold it to its named values |
| `size_t` | `usize` |
| `char` | `u8`, signed or not |
| `float`, `double`, `bool` | `f32`, `f64`, `bool` |
| `T*`, `const T*` | `?Ptr<T>` |
| `void*`, `const void*` | `?AnyPtr` |
| A `struct`, or a typedef of one | A type with C's layout: `c::struct_stat`, `c::sqlite3` |
| A `union` | The same: `c::union_sigval`; its fields are read and assigned as a struct's ([below](#c-structs-unions-and-function-pointers)) |
| A function pointer | Its own type, under its typedef's name; it takes a named callback, a matching pointer value or `null` ([below](#c-structs-unions-and-function-pointers)) |
| An enum constant, or a `#define` of a number or string | The number or string itself, typed by where it stands: `c::SQLITE_OK` |

| C parameter | You write | C receives |
|---|---|---|
| `const T*` | `x` | The address of `x`, to read during the call |
| `T*` | `mut x` | The address of `x`, to read and write during the call |
| `const char*` | `"text"`, a named string constant, or a checked `ptr::CString` | The bytes, ending in NUL |
| Any pointer | A `Ptr<T>` you hold, or `null` | The pointer as it is |
| A pointer C keeps after the call | `ptr::of(x)`, or `ptr::of(mut x)` where C writes | The address of `x`, good while `x` stays where it is |
| `void*`, beside a callback that declares `x`'s type | `x`, `mut x` of one of our structs or enums | Its address, for that callback to get back ([below](#c-structs-unions-and-function-pointers)) |

```c
// c.h, beside the manifest. Ordinary C.
#include <sqlite3.h>

// SQLITE_TRANSIENT is a cast, not a number, so it gets a typed function. c::sqlite_transient() calls it.
static inline sqlite3_destructor_type sqlite_transient(void) { return SQLITE_TRANSIENT; }
```

```rust
// src/db/db.kova
import std
import c

pub enum DbError implements std::Error {
    Open {
        code: i32,
    },
    Query {
        code: i32,
    },
}

pub struct Db implements std::Cleanup, std::AnyThread {  // SQLite allows a connection on any thread, one at a time
    raw: Ptr<c::sqlite3>,  // C owns what this points to
}

#c(blocks)  // sqlite3_open reads the file.
pub fn Db.open(path: String) Db!DbError {  // no io: C can't be handed one
    var raw: ?Ptr<c::sqlite3> = null
    let code = c::sqlite3_open(path.clone(), mut raw)  // a clone ends in NUL; C writes the handle into raw
    if raw == null {
        return DbError.Open{ code: code }
    }
    let db = Db{ raw: raw }  // from here, drop closes it on every path
    if code != c::SQLITE_OK {
        return DbError.Open{ code: code }
    }
    return db
}

#c(blocks)  // sqlite3_close may finish a write.
fn (db: mut Db)->cleanup() {
    c::sqlite3_close(db.raw)
}

// C calls this once per row. `count` is the void* that sqlite3_exec was given.
c fn count_row(count: mut u64, _: i32, _: ?Ptr<?Ptr<u8>>, _: ?Ptr<?Ptr<u8>>) i32 {
    count.* += 1
    return 0
}

#c(blocks)  // sqlite3_exec may wait on disk or on a lock.
pub fn (db: mut Db)->count(sql: String) u64!DbError {  // `mut`: sqlite3_exec takes `sqlite3 *`, with no const
    var rows: u64 = 0
    let code = c::sqlite3_exec(db.raw, sql.clone(), count_row, mut rows, null)
    if code != c::SQLITE_OK {
        return DbError.Query{ code: code }
    }
    return rows
}
```

### Wide integers

`u128` and `i128` use `unsigned __int128` and `__int128`. The generated header names them `kova_u128` and `kova_i128`. Where `__SIZEOF_INT128__` isn't 16 or isn't defined, as in MSVC, these names and any struct containing them are incomplete types. You can still include the header, use the rest of the API and pass pointers through, but cannot read these values or pass or return them by value. Use Clang or GCC for those calls. A pair of `uint64_t` fields isn't a substitute: even when a pair uses the same registers, it needn't have the same alignment.

On x86-64 Linux and Android, C compilers disagree on how to pass some `u128` and `i128` arguments. Kova refuses a plain 128-bit integer when only one integer register remains or it needs padding on the stack. If Kova reports `c-by-value`, pass each such argument by address: `mut` in Kova and a pointer in C.

`u256` and `i256` use two distinct C tags, `struct kova_u256` and `struct kova_i256`, so C checks the sign at a call. Both contain just `uint64_t words[4]`, aligned to **16 bytes**. `words[0]` is the least significant word. Signed values use two's complement. The struct is 32 bytes. In C11:

```c
struct kova_u256 { _Alignas(16) uint64_t words[4]; };
struct kova_i256 { _Alignas(16) uint64_t words[4]; };
```

Use the generated header. It defines both tags under one guard, so two libraries can share them, and checks size, alignment and field offsets at compile time. When `c.h` includes that header, Kova reads these types back as `u256` and `i256`. Other structs with the same fields remain structs. A parameter, return value, field, array item and pointer target all use the same type. An array on its own would become a pointer in a parameter and can't be returned by value.

A library's own `uint64_t[4]` is normally only 8-byte aligned. Don't cast its address. Copy the four words, reversing them first if the library stores the most significant word first:

```c
static inline struct kova_u256 from_words(const uint64_t *p) {
    return (struct kova_u256){{p[0], p[1], p[2], p[3]}};
}
```

`export c const` needs a macro usable in C's `#if`. None of these four types qualifies, even when the value is small. Return the constant from an `export c fn` instead.

### A C handle

Two facts about a C object are apart, and each has its own rule: two tasks must not be inside it at once, which the compiler reads off the C header and `mut` already expresses; and it may be tied to the thread that made it, which only the library's documentation says, so the wrapper's author says it, once, on the type.

- **A struct that holds a raw pointer is an owner.** A struct or an enum a package declares with a `Ptr<T>`, `?Ptr<T>` or `[N]Ptr<T>` field, directly or inside a `c::` struct or a `c struct` it holds, moves, and has `clone` only if it implements `std::Cleanup` and writes one. One C object then has one name here, so `mut` on that name means something. A bare pointer, a `c::` struct and a `c struct` stay plain data, as C copies them; so does a struct of numbers; `std`'s own types are exempt.
- **Its pointer field is used where it lies:** in a comparison, on the left of `=`, or as an argument of a `c::` or `ptr::` call (`ptr::add(h.p, i)` counts as `h.p`). It isn't bound to a `let`, put in a literal, returned, passed to a function of ours, or reached by `ptr::of`: a copy would be a second way into the C object, which `mut` and `lock` can't see (`handle-pointer`). `let raw = db.raw` is an error whose fix uses it in the call, `c::sqlite3_errmsg(db.raw)`, or declares the helper on the handle, `fn (db: mut Db)->last_message()`. It leaves the handle only through `mem::replace(mut h.p, null)`, which leaves `null` behind. A C struct holding a pointer, as a handle's field, follows the same rule: it isn't copied whole or borrowed by a function of ours. A `?Ptr<T>` field is tested where it lies, and tested again after its holder was borrowed with `mut` or `->`, as any narrowed field is ([Errors](errors.md)).
- **A C parameter with no `const` is a change.** A handle's pointer given to a `c::` parameter whose pointee isn't `const`, or among a variadic call's extra arguments, changes the handle: the function is declared on `mut Db` and called with `->`, and the call is the change that `unchanged-mut`, a `var` that never changes and `lock mut` look for ([Tooling](tooling.md)). A `const` pointee is a read, and a function that holds the handle `own` needs no `mut`. `fn (db: Db).exec` over `sqlite3_exec(sqlite3 *, …)` is an error that gives `fn (db: mut Db)->exec`. So `.`, a read-only parameter and a bare `lock` mean that no C call was told it may change the object, `->` stands where the header has no `const`, and two tasks are never inside one such call: one task borrows the handle with `mut`, or it sits in a `std::Mutex` and is reached with `lock mut` ([Concurrency](concurrency.md)).
- **A handle stays on the task that made it unless its type says `std::AnyThread`:** `pub struct Db implements std::Cleanup, std::AnyThread`. The word has no functions. It is the author's, who has read the library's thread rules, and nothing checks it: the C object may be used and dropped on a thread other than the one that made it. One at a time is the `mut` rule's work, not the word's. Unsaid, a value that holds a raw pointer goes on no `spawn` line ([Concurrency](concurrency.md)), which is the right answer for a library tied to its thread, as GTK or an OpenGL context, and the safe one for a library whose author never asked.
- **The word speaks for that type's own pointers.** Every other field, and each type argument of a generic type that says it, must have it too, so a wrapper can't answer for another package's handle; on a type that holds no raw pointer it is an error. It takes no `unsafe` before it: it stands only where it is a promise.
- **A struct that holds a `c::` type is an owner on every target.** That is a struct or an enum of a package whose field's written type names a `c::` struct, union or typedef anywhere (`?c::T`, `List<c::T>`), and an instance of a package's generic type with a C struct as a type argument. It moves, has `clone` as the first rule's owner has, and has `std::AnyThread` only if its author writes the word. Why: the first rule is read off the target's headers, and they differ. `struct Worker { id: c::pthread_t }` holds a number on glibc and a pointer on musl and macOS, so `=` would copy on one target and move on the next. A bare `c::` value stays plain data.
- **A raw pointer is no type argument of a package's generic struct or enum** (`pointer-argument`), nor is a C struct that holds one: `Bx<Ptr<u8>>`, `Pair<u32, [2]Ptr<u8>>`. A generic function is checked once for any `T` ([Generics](generics.md)), so `fn (b: Bx<T>).get() T in b` would hand out a copy of what, for `Bx<Ptr<u8>>`, is the handle's pointer. The fix writes the pointer in the field, `p: Ptr<T>` with `Bx<u8>`, where this section's rules hold. Any other `c::` type is no type argument either (`c-argument`): `Pair<c::time_t>` would be `Pair<i64>` on one target and `pointer-argument` on another; the fix holds it in a struct of the package. `std`'s types are exempt: `List<Ptr<u8>>` stays.
- **A C handle is refused where a generic copy needs `std::Clone`**, as a cleanup type without a `clone` is: `List<Ring>.filled(2, ring)` can't make a second owner of the C object. A meaningful copy is the C library's to make; a handle with its own `clone` states `std::Clone` on its line ([Memory](memory.md)).

```rust
struct App {
    db: std::Mutex<db::Db>,  // one connection for every handler
}

lock mut app.db {  // a bare `lock` is an error here: `count` changes the connection
    rows = app.db->count("SELECT 1 FROM items")
}
```

Why: only a rule on `mut` makes `->` and `lock mut` true of what C does; without it, an INSERT under a mutex is written as a read, `lock app.db`, because no field changed. With it a read-only handle changes nothing in C, so sharing one needs no second word, where Rust has `Sync` beside `Send` because a shared reference can still change what it points to. The thread a call runs on is no matter of `mut`, and the default is to refuse: a word left out can't show in a diff, a word written can; an agent that wraps a library tied to its thread is asked nothing under the other default; and allowing later breaks no program, where refusing later breaks every program that moved a handle. Go and Zig check neither fact. In the dry run all three drafts wrote `std::Mutex<db::Db>` and two of three wrote `->step` on a statement before a rule asked for it; two readers given only such code traced what keeps two requests out of one connection. `tests/cases/http/http_shared_db` shares one `Db` among an HTTP server's handlers this way, clean under ThreadSanitizer.

### C wrapper marks

**Every named function whose own body makes a C call carries exactly one `#c(…)` mark, with one of three words.** A C call is a `c::` call or a `ptr::call` of a C ABI pointer. The mark goes on its own line above a `fn`, a method, an `export c fn`, a `c fn`, a `cleanup` or a `test`.

```rust
#c(blocks)  // sqlite3_exec may wait on disk or on a lock.
pub fn (db: mut Db)->count(sql: String) u64!DbError {
```

| The C work | may run on any thread | must stay on the caller's thread |
|---|---|---|
| quick, bounded, never waits | `#c(never_blocks)` | `#c(never_blocks)` |
| may wait, take long or grow with input | `#c(blocks)` | `#c(thread_bound)` |

Two facts about the C decide where it can run: whether it can hold a thread for long, and whether its state is tied to the thread that calls it. A quick call needs no second answer: in a program with C of its own a task always resumes on its own worker, and a handle without `std::AnyThread` stays in its task, so a quick thread-bound call already runs on its thread. The three are mutually exclusive and cover every case. The words state what the C does, not where it runs: on threads, on `cpu`, in simulated I/O and on native helpers every answer runs in place.

- **No mark is an error (`c-call-mark`).** Its fix is words, not an edit: the three answers, each with when it applies, and `#c(thread_bound)` when unsure, which is always right and costs only the epoll runtime. A C call in an anonymous function or an iterator, which can't carry a mark, moves into a named `fn` that carries one; a mark on the enclosing function doesn't cover it. A function that reaches C only through other functions needs no mark.
- **The mark's word is a closed set.** `#c`, `#c()`, `#c(slow)` and two marks on one function are errors that list the three. The mark goes on functions and tests only, not types, interfaces or iterators, and is not part of a function type. On a function marked `#also_mut` it is its writable twin's too ([Collections](collections.md#the-standard-library)).
- **`#c(blocks)` means the C work may wait (on files, the network, locks or child processes), take long or grow with input.** In the epoll runtime the calling task parks while the whole wrapper runs on one pool thread, cleanup and the `c fn`s C calls back synchronously included. The single hop keeps `errno` and other per-thread C state together within one call, not across calls. A stop doesn't interrupt the call or end a borrow early: the caller sees it at its next wait. The C entry of an `export c fn` always starts its body on the invoking thread; an ordinary Kova call to the same function follows its mark.
- **`#c(never_blocks)` promises quick, bounded work that never waits**, and the wrapper runs in place. A C callback that waits, or any C call that blocks or computes for long, breaks the promise. The compiler doesn't check it; the [epoll watchdog](concurrency.md#costs-accepted) can report the stalled task in development and trace builds.
- **`#c(thread_bound)` means the C work may wait or take long and must stay on the thread that calls it** (a library whose handle is tied to its thread, or C that keeps per-thread state across calls). It runs in place, and a reached one keeps the whole executable on threads (below). Quick thread-bound work is `#c(never_blocks)`. To share a thread-bound handle, create and use it in one task and send it work from other tasks on a `std::Channel`.
- **A `#c(blocks)` signature follows `spawn`'s `std::AnyThread` rules.** The receiver, every input, whether borrowed or given with `own`, and both arms of the result must be usable on the pool thread: a bare pointer or a handle tied to its thread can't cross, even nested, and such a wrapper is `#c(thread_bound)`. A generic parameter needs the same constraint as for `spawn`. Such a signature can't take `std::Io` (`blocks-io`): keep that I/O in the caller.
- **A Kova callback crossing `#c(blocks)` is given `own`:** `check: own fn() bool`, not `check: fn() bool`, since a borrowed callback could capture a handle tied to the caller's thread. See [Function values and callbacks](generics.md#function-values-and-callbacks).
- **A mark on a function that reaches no C call is an error.** Reach counts helpers, function values, generic instances and an implicit `cleanup`; a C type, constant or function address alone isn't a call. Reach is conservative: `#c(never_blocks)` on `fn invoke(f: fn()) { f() }` or on `fn discard<T>(_: own T) {}` stands, since some `f` or some `T`'s `cleanup` may call C.
- **The executable chooses one backend.** With [automatic selection](compiler/build.md#real-io-backend), a reached `#c(thread_bound)` function keeps the whole executable on threads, even where a `#c(blocks)` caller could have run it on a pool thread: a C library doesn't choose a scheduler. A note, in release too, lists such functions (up to eight) with their packages and says no change is needed. `kova doc` shows the mark above a public function's signature. The compiler checks call sites in Kova, not what linked C does on its own (in a constructor, say). Marks are not scheduler settings. `std` marks its own C wrappers.

### C structs, unions and function pointers

- **Geometry vectors in `std::math` have the layout of C structs with the same fields and the alignment of their component type.** `math::Vector3<f32>` is laid out as `struct { float x, y, z; }`, without SIMD padding. This makes the stride predictable for vertex buffers and C libraries; it doesn't settle how [geometry vectors cross an `export c fn` boundary](#open-questions).
- **A union's fields are read and assigned as a struct's, with no mark:** `ev.data.fd = fd`. The marks `c::` and `ptr::` mean one thing, that memory safety on this line is the writer's, and reading a union's field does nothing unchecked until a `ptr::` or a `c::` line uses the value. Whether a documented name is a union's field is also a detail of the C library (`info.si_pid` is one on glibc and a plain field on macOS), so a marked line would compile on one target and not on the next. A union is created with `.zero()` and has no literal.
- **A union is one place** for borrows and narrowing: two of its fields one call borrows are `same-place`, and assigning any part of one ends what was known of the others. That holds however deep the paths go: while `let p = mut u.ps[i]` is in use, writing or reading `u.q.z` is `borrowed`, as writing or reading `u.ps[i]` is, and a call can't take both with one of them `mut`. A number passed by value is copied when its turn comes, so `mix(mut u.ps[1], u.q.z)` compiles, as with two places of a struct; with `mix(mut p, u.q.z)` it is a read while `p` is in use. Two fields inside one member (`mut u.q.z`, `mut u.q.w`) stay two places, as in a struct. Why: which bytes two members share depends on the C library's layout, and a view that another name changes under it is what the borrow rules prevent.
- **A `bool` that C wrote reads as "not zero"**: a `bool` field anywhere in a `c::` type, and `ptr::read` of a `Ptr<bool>`. C can leave any byte there.
- **`.zero()` zeroes every byte**, padding and each field of a union included. Every `c::` type with a size has it, a typedef of a number or of a pointer too: it is the one first value that is right on every target.
- **A field C put off its alignment is read and assigned as any** (a field of a struct C packs, as `epoll_event.data` on x86-64, or one whose typedef lowers its alignment). Whoever borrows it to read, a slice of it too, gets an aligned copy: C given the address may rely on its type's alignment. Borrowed with `mut` by a call it is copied out and written back; `ptr::of` of it is an error (`off-alignment`), whose fix copies it into a `var`.
- **After the `.` of a C struct or union value a name is found as C finds it.** First a `#define` of `c.h` with no parameters whose text is one name or names joined by `.` (`#define st_mtime st_mtim.tv_sec`); then a field; then a field of a member with no name (C11's anonymous struct or union). So `st.st_mtime`, `addr.s6_addr`, `info.si_pid` and `ifr.ifr_name` are written as their documentation writes them. The fields behind those names are private to the C library and differ between glibc, musl and macOS, so an error that taught `st.st_mtim.tv_sec` would teach a line that is wrong on the next target, and a `static inline` per field would move the line into `c.h`, where a reviewer of the Kova doesn't see it. Any other macro there, as `#define h_addr h_addr_list[0]`, takes a `static inline`.
- **A field whose C type has no form here isn't reachable, and the rest of its struct is**: a bit-field, `long double`, `_Complex`, a vector, an `_Atomic` or `volatile` field. The error gives the `static inline` getter or setter. The struct is still held, zeroed, copied whole, borrowed, and passed to or returned from a `c::` function by value. A flexible array member isn't a field. A bit-field of `__int128` or `unsigned __int128` still rules out holding the whole record (`not-built`); pass a pointer instead.
- **A struct crosses by value as the target's C compiler passes it:** in registers, on the stack or by its address, by the target's calling convention (x86-64 System V on Linux, AAPCS64 on arm64 Linux, Apple's variant of it on arm64 macOS, Emscripten's in a browser), read off the same layout C uses. The rest of C's data model is the target's too: plain `char` is signed on x86-64 Linux and unsigned on arm64 Linux, and a `long double` member is x87's 80 bits in 16 bytes on x86-64 Linux, IEEE quad precision on arm64 Linux and both Android targets, and a `double` on arm64 macOS. A struct holding just one quad travels in one vector register when one is available (one whole XMM register on x86-64 Android). On arm64, up to four quads together can travel one per vector register.
- **C on Windows is MinGW's (`x86_64-w64-mingw32` or `aarch64-w64-mingw32`), as Clang 23 compiles it:** `long` and `wchar_t` take 4 and 2 bytes, `long double` 16 on x86-64 and 8 on arm64, and bit-fields are laid out by Microsoft's rules. `__cdecl`, `__stdcall` and `__fastcall` name the target's default convention and change nothing; a function of another (`sysv_abi`, `vectorcall`) can't be called. `gcc_struct` and `#pragma ms_struct off`, which ask for Linux's bit-fields, are errors. Clang before 23 ignores `packed` on such bit-fields, and MinGW's GCC lays some records with `packed` or `aligned` out in its own way. With those a record whose size, alignment or fields differ is an error of the build. One where only bit-fields lie elsewhere works: only C reads those, and moving the bits within the record doesn't change how it is passed. On x86-64 size alone decides that. On arm64 the fields matter too: for example, a pair of `double`s can go in floating-point registers where a pair of integers goes in general-purpose registers. On x86-64 Microsoft's own compiler has a `long double` of 8 bytes, so its C needs a target of its own.
- **`<windows.h>` reads on every machine that has a MinGW-style Clang,** for x86-64 and arm64: its functions, structs and constants are called and named as any library's. `#define WIN32_LEAN_AND_MEAN` above it leaves out what few programs use, and saves about half of the 0.3 s that reading it adds to a command.
- **A processor's intrinsics are called in a `static inline` function of `c.h`**, whose own types are numbers and pointers: `c::` has none of them, not even `_mm_pause`. Why: they are the C compiler's own, new ones with each version; most take vectors, which have no form here; and Clang gives several no address, so that the check of `c.h` against the C compiler can't name them.
- **C in a browser is Emscripten's (`wasm32-unknown-emscripten`), of 32 bits:** a pointer, `size_t` and `long` take 4 bytes, `long long` 8, `long double` 16 (IEEE quad precision, aligned to 8), and plain `char` is signed. So `c::size_t` is a `usize`, C's `long` an `i32`, and `unsigned int` a `u32`. `size_t` is an `unsigned long`, which behind a pointer is another type than `unsigned int`, though of the same size.
- **On `browser-wasm` a struct that holds a `long double` doesn't cross by value** (`c-type` at a `c::` call, `export-type` for a `c fn`): it is held, copied and borrowed as elsewhere, and C takes or sets it by its address. Why: Emscripten passes such a struct in a way of its own, for a type numeric code in a browser hardly uses, and an error with the function to write costs less than a wrong call. Allowing it later breaks nothing.
- **A C struct or union that holds an array with no items never crosses by value (`c-by-value`).** This includes `[]` and `[0]` at any depth, even inside an array of records, on every target and at any record size. The array contributes no items to the value, yet C compilers can disagree on how to pass it. Hold, copy and borrow the record as usual; pass its address (`mut` in Kova, a pointer in C) for a call or result, including callbacks and calls through a function pointer.
- **On x86-64 Linux, a packed layout can rule out passing the whole record by value (`c-by-value`).** Count offsets from the start of the whole value. GCC checks the alignment of scalar fields, looking only at the first element of each array. Clang also checks nested records and later elements. If only those extra checks find a field off alignment, GCC can use registers where Clang uses memory: pass the value by address. Examples: a byte followed by a struct of `unsigned` bit-fields, or two five-byte array elements that each start with a four-byte integer. A scalar off alignment outside an array or in its first element, or a size over 16 bytes, already puts the value in memory for both.
- **On x86-64 Android, a union can't cross by value (`c-by-value`) when another field shares the last 8 bytes of a `long double` and its first 8 bytes hold no integer**, as `union { long double x; double d[2]; }`. System V passes it in two XMM registers, and GCC does. Clang counts it as such but moves its first half through an integer register, so once registers run low it splits this value, or a record after it, between a register and the stack. Copying that would tie Kova to a compiler's mistake; an error costs only passing the address. With an integer in the first 8 bytes, or no other field in the last 8, both agree and it crosses.
- **A record the target's C compilers pass differently is refused by value (`c-by-value`).** GCC counts an unnamed bit-field as an integer member and Clang ignores it. So on x86-64 a record whose unnamed bit-field shares its eight bytes with no other integer, and on x86-64 and arm64 Linux a union whose zero-width bit-field changes its register class or whether it is a homogeneous float aggregate, travels in one register to GCC's code and in another to Clang's. A C library may be built by either, and nothing in the program says which, so no way of passing it is right; this is no limit a later compiler lifts. The error, at the call or the function that passes it, names the record and the fix: pass it by its address (`mut` in Kova, a pointer in C), or change the C type. On arm64 macOS, whose C is Clang's alone, it crosses as Clang passes it. On x86-64 Linux the two also place some bit-fields differently, those with an `aligned` of their own or in their type, and so may pass a record of up to 16 bytes with one in different registers. Such a record isn't built at all (`not-built`), and is reached through a pointer.
- **A C struct or union has no `==`, and formats as its type's name**, as a function value does. Its padding, and the bytes of a union no field covers, are whatever C left there.
- **A typedef of a pointer, to data or to a function, is C's pointer under its name, null included**: `raw: c::gzFile`, `on_full: c::ring_on_full_fn`, tested against null as any C pointer. `?` before a typedef's name is an error. Some typedefs are a pointer in one C library and a number in the next (`pthread_t`), and `?` would mean "may be null" on one and "an optional number" on the other.
- **A function pointer's type is C's own where `c.h` declares it, and a `c fn(…)` type where a package does.** C's is named by its typedef; with no typedef it has no name here and is the type of that field or parameter only. It carries whatever C wrote, `const`, `...` and a calling convention included. A package's is a **`c fn(…)` type**, a `c fn`'s declaration with the names removed, as any function type is ([Generics](generics.md#function-values-and-callbacks)), read by the table under [Being called from C](#being-called-from-c): `c fn(?AnyPtr, []u8)` is C's `void (*)(void *, const uint8_t *, size_t)`, and `c fn(mut Ring, ?AnyPtr)` is `void (*)(Ring *, void *)`, which no `c.h` could declare. It is how a library says the type of a callback it takes, `on_full: ?c fn(?AnyPtr, []u8)`, and its header writes the C type out. `?` says the host may pass NULL. No type parameter stands in one, and `std::Io` is no parameter of one. A function pointer is plain data and a primitive, as a function value is; a `c fn(…)` type is no raw pointer for the rules of [A C handle](#a-c-handle): it makes no owner and has `std::AnyThread`.
- **Two function-pointer types are one type when both are `c fn(…)` types with identical signatures, or both are C's and C says so.** One C signature is not enough for two `c fn(…)` types: `c fn(own Sink)` and `c fn(mut Sink)` are both `void (*)(Sink *)`, and a value of the first called as the second would free the caller's `Sink`. A `c fn(…)` type and one of C's with exactly the same C signature (integer rank and sign included, so `char` is no `uint8_t`) are accepted for each other with no word: a library takes its host's `?c fn(?AnyPtr)` and passes it on to `c::sqlite3_bind_text`. As type arguments they are two types.
- **Where a function pointer is expected goes the name of a `c fn`** declared at the top level (there is no anonymous one), or of an `export c fn` without `io`; the name of a `c::` function, `c::free`; `null`; or a value of that type, as `c::sqlite_transient()` gives. Where C's type is expected, the named function's C signature must match, except that C's `void*` accepts any pointer the function declares, so a callback declares the type its context really has; `own T` never matches `void*`, as the entry would free whatever address C passes. Among a variadic call's extra arguments it is written with its type, `c::curl_write_callback(on_write)`. It is tested against `null` and not otherwise compared. A plain function, an anonymous one or a function value there is an error that gives the `c fn` to declare.
- **Calling one is `ptr::call(f, args…)`**, so the line is marked as every unchecked line is: it jumps to an address C chose. It must be tested against `null` first. For a `c fn(…)` type the arguments are those of a call of the function it describes, `ptr::call(r.on_full, r.ctx, chunk)`; for one of C's they are those of a `c::` call of that signature. `f(args)` and `r.on_full(args)` are errors whose fix is the `ptr::call` line. It is a C call for every rule about one: no `const` is a change ([A C handle](#a-c-handle)), it may block, do I/O with no `io` or re-enter, and a reviewer's search finds it.
- **A context is borrowed like any argument.** A `void *` can borrow a number, a `bool` or a `c struct`, or the first item of a list, array or slice of them. Beside a `c fn` passed by name, lending a field instead of the whole struct can let the callback write past the field, with no `ptr::` in the program. So the checker compares the types lent to `void *` with the types all the named callbacks take through `void *` (including `const void *` on either side). It reports `c-context` if an argument has a type no callback takes and a callback takes a type no argument lends, with the buffer exception below. Values passed by value don't count.
- **Not every `void *` beside a callback is a context.** In `qsort(mut xs, …, by_value)` the comparator takes the type of an item of `xs`. In `decode(bytes, n, visit, mut state)` C can read the bytes itself and pass its own decoded item beside `state`. So a buffer of another type is allowed if any argument fits. A single value still counts: in `qsort_r(mut xs, …, compare, mut state.count)` the items fit, but nothing lends the `State` that `compare` takes.
- **An ordinary Kova struct or enum has no C layout.** C may hand it back, not interpret its fields. A `void *` borrows it only beside a named callback that takes that type in that mode (`mut x` never to a `const void *`); anywhere else it is `c-context`, as in `c::write(fd, cache, 64)`. A context C keeps past the call needs a raw pointer, `ptr::of(mut x)`.

```rust
var ev = c::struct_epoll_event.zero()
ev.events = c::EPOLLIN
ev.data.fd = conn.fd  // a union's field; off its alignment on x86-64, and assigned as any
c::epoll_ctl(ep, c::EPOLL_CTL_ADD, conn.fd, mut ev)

var st = c::struct_stat.zero()
if c::stat(path.clone(), mut st) != 0 {
    return FileError.Missing
}
let modified = st.st_mtime  // POSIX's name: a macro over st_mtim.tv_sec on glibc
```

```rust
// A library for C whose host registers a callback. In the header:
//     void ring_set_callback(Ring *r, void (*on_full)(void *, const uint8_t *, size_t), void *ctx);
struct Ring {
    data: List<u8>,
    on_full: ?c fn(?AnyPtr, []u8),
    ctx: ?AnyPtr,
}

export c fn ring_set_callback(r: mut Ring, on_full: ?c fn(?AnyPtr, []u8), ctx: ?AnyPtr) {
    r.on_full = on_full
    r.ctx = ctx
}

#c(thread_bound)  // the host's callback: this library knows nothing of what it does
fn (r: mut Ring)->deliver() {
    if r.on_full != null {
        ptr::call(r.on_full, r.ctx, r.data[0..<r.data.len()])
    }
    r.data->clear()
}
```

Why a type of our own for a function pointer, where Go's cgo has none: a library that takes a callback is ordinary C API. A callback that receives the library's own object can't be declared in `c.h`, where a `struct Ring` would be `c::Ring`, another type. And a library with no C of its own would need a `c.h` to name its own type, in a signature its header must then restate without `c.h`. It follows the table under [Being called from C](#being-called-from-c), and not C's parameters one for one, because a raw pointer can't say read-only: only `[]u8` or a borrow puts `const` in the header. Why `ptr::call` and not a bare call: two of three first drafts in the dry run wrote `on_full(r.ctx, r.buf, r.cap)`, which reads as a checked call of ours, and a reviewer's search for `c::` and `ptr::` would miss it.

## Being called from C

**`c` names the other side of the boundary. `export` publishes to it.** Without `export`, `c` marks the two things C can meet privately: a function it calls through a pointer, and a struct with its layout.

| | Inside the package | In its C API |
|---|---|---|
| A function | `c fn count_row(…)`, which C calls through a pointer | `export c fn cache_new(…)`, which C calls by name |
| A struct | `c struct Vertex { … }`, with C's layout | `export c struct Point { … }`, its fields in the header |
| A constant | | `export c const RING_NO_BUFFER: i32 = -1` |

`export` without `c` is an error (`export-habit`) that asks how C reaches the declaration, or whether it is for other Kova modules, as another language's `export` is; those take `pub`. It has an edit where the declaration answers: an integer constant is `export c`; a function whose signature names a `c::` type, or that stands in a test file, is `c`, as no header shows either. A function that takes `io` is never a `c fn`, as only C's call by name gives one, and the error leaves that choice out.

Why: a reviewer reads one line of a diff. In a trial with two models, readers who knew nothing of Kova saw single hunks and said who can call each function. Those who read `c fn` saw in 8 answers of 8 that C reaches a callback only through a pointer, those who read a plain `export fn` in 1 of 8, and those who read a plain `fn` in 4 of 8, the other four sure that no C was involved. All four readers of a plain `export struct` took an internal struct for part of the API. Twelve writers, given one page, spelled 251 exports and 48 callbacks with no mistake.

- **An `export c fn`, as a `c fn`, is an ordinary function with a second entry point for C**, which the compiler generates. Code here, tests included, calls it like any other function.
- **Its parameter modes say what C passes** (table below). C sees one of our types only as a pointer to an opaque struct. A borrow is `const T*`, and `mut` is `T*`. `own` is a `T*` that C gives up: the value is dropped when the function returns, unless the body moves it on.
- **Returning one of our types hands C a new handle.** The value moves to the heap and C gets the pointer, which it gives back later through an `own` parameter.
- **A `String` or slice parameter is a pointer and a length in C.** The length is named after the parameter, with `_len` added.
- **NULL where a value is required panics at entry.** For a string or slice, `(NULL, 0)` means empty, not absent. To distinguish the two, take `src: ?Ptr<u8>, src_len: usize`, not `?[]u8`. Raw pointers have no read-only qualifier: C sees `uint8_t *` instead of `const uint8_t *`.
- **`c struct` gives a struct C's layout, and `export c struct` writes its fields into the header too.** Its fields are numbers, `bool` and other `c struct`s, at least one; it crosses by value, so it has no type parameters and no `std::Cleanup`. An exported signature, or a field of an `export c struct`, that names a `c struct` without `export` is an error (`export-type`): C's callers would not have its fields. A type C holds only as a handle has no mark; the header declares it from the signatures that name it.
- **An `export c fn` can't return `T!E`.** It turns the error into what its C API promises, such as a status code with the result in a `mut` parameter.
- **An `export c fn` doesn't return a `String` or a slice.** It fills the caller's buffer, `out: mut []u8`, and returns the length needed, which leaves no pointer into our memory in C's hands.
- **`in` on a result that crosses by value has no effect at an `export c fn`**: in `export c fn first(s: []u8) u8 in s`, C and code here get a copy, which lies in nothing, so C passes what it would without `in`, and `s` isn't borrowed past the call. Any other result written `in` a parameter, a place `mut u32` included, is an error (`export-type`).
- **An `export c fn` declares the `io` it uses, last, as `main` does, and its entry point for C gives it**: `export c fn cache_save(cache: Cache, path: String, io: std::Io) i32`. The header has no such parameter. C's call gets the real `io`; code here that calls the function passes its own, so a test runs it on a simulated one ([Effects](effects.md#effects)). Only C's call by name gives one: such a function is no function-pointer value, nor is it called back through `c::`, and a `c fn` takes no `io` (`export-io`). Why: were it a callback, any function could get a real `io` by handing it to C, in a simulated test too. A callback that needs I/O records into its context, and its caller does the I/O after the `c::` call returns.
- **In a library, every runtime thread belongs to the outermost `export c fn` call on its host thread and is joined before that call returns.** A library keeps no persistent thread pool and no global thread state, so concurrent calls from C hosts are independent and `fork()` and `dlclose()` stay safe between calls. It sizes `cpu` slots from the calling thread's usable CPUs. It installs no alternate signal stack on its host's threads or its own, as it handles no fault: a host whose handler has to run on an overflowed stack gives its threads one.
- **A library has no start-up.** C calls any function first, from any thread, two at once too. It sets no signal handler. A panic in a library prints its line and aborts, as in a program.
- **An `export c fn` or a `c fn` is always a free function**: the first's name is the C symbol, and the second goes where C takes a pointer, by its bare name. The rule that attaches a function to the value its first parameter holds doesn't apply to them.
- **Where C expects a function pointer, write the name of a `c fn`** whose C signature matches. Because `void*` matches any pointer, a callback declares the type its context really has, as `count_row` does above. What else goes there: [C structs, unions and function pointers](#c-structs-unions-and-function-pointers).
- **A `c fn` that its module never passes to C is an error** (`c-callback`), whose fix is `export c fn` or no `c`. It catches an `export` left out. A direct call is no such use, nor is any use in a test, but for a `c fn` of a test file: a library's tests call its exports, so the warning for an unused function would stay quiet. A `pub c fn` isn't checked, since another module may pass it.
- **`export c` puts a declaration in the header, from any module, and nothing else does.** `public` in the manifest says only what other Kova packages may import: a library with nothing for them to import would list its C module there for no reader, and an `export` left out of the header for want of it would be left out in silence.
- **`export` and `pub` are independent**, and `pub export c fn`, in that order, is both. `pub` shows a name to other modules and packages. A type an `export c fn` names needs no `pub` for C's sake and may be declared in any module of the package: the header declares each type its functions name, opaque or, for an `export c struct`, with its fields. `pub struct Cache` in a library whose API is C alone would tell a reader that other Kova packages may use `Cache`, which is false. Another Kova package calls an `export c fn` only as `pub` allows.
- **There is no `c const`, and no `c fn` without a body** (`export-place`): C reads a constant only in the header, and a function of C's is declared in `c.h`.
- **`c` isn't reserved.** `fn`, `struct` or `const` after it, where a declaration or a type begins, decides; `let c = …` stays legal.
- **`export c const` writes an integer constant into the header.** `export c const RING_NO_BUFFER: i32 = -1` is `#define RING_NO_BUFFER (-INT32_C(1))`: the name is unchanged ([constant names](modules.md#names-calls-and-modules)), and the value is typed and usable in `#if` and in C++. Its name starts with the package's name in capitals and `_`, and is no macro that C's or POSIX's headers define (`export-name`): a macro has no scope, so `TIME_UTC` in package `time` would collide with `<time.h>`. Only fixed-width integers are allowed, not `usize` or `isize`, and never a value from `c::`, which differs by target where the header is one file. In the dry run four programs of four gave C their status numbers in a comment, and each of the three C hosts compared with a bare `0`.
- **A test file exports nothing** (`export-place`). A test of a library that takes a callback declares a `c fn` there, as three dry-run writers of three did, and only its module's tests see it.
- **The header lists the package's `export c fn`s, and only those are global symbols.** A dependency's are its own library's, not the library of a package that uses it: never global symbols, and named apart from the package's own.
- **One C name space:** two `export c fn`s of one name in a package are an error, whatever their modules, and so are two types the header would give one name, as `api::Cache` and `store::Cache`.
- **A name the header can't hold is an error:** one C or C++ reserves (`int`, `delete`), one ending in `_t`, the header's typedefs `kova_u128` and `kova_i128`, a macro of C's standard headers (`errno`), a parameter that clashes with a generated `_len`, and `main`. An `export c fn` can't take a POSIX or C23 library function's name, or the prefix `posix_` or `pthread_` (`export-name`): an exported symbol can replace the C library's in the host and the runtime.
- **A handle is a struct or an enum the package declares, with no type parameters.** `std`'s types and a generic type's instances are errors, whose fix holds the value in a struct of the package.
- **`own` on a handle at an `export c fn` is allowed whether or not the type is plain data**: C gives up the allocation, which the entry frees. `own` on anything else there is an error. `mut ?T` is an error: C keeps the pointer the function borrows, so the body can't make it null.
- **A raw `Ptr<T>` parameter is still allowed**, for what the modes can't describe: a pointer the function keeps, or a context it only hands back, `ctx: ?AnyPtr`. Nothing is checked on what it points to; one that isn't optional panics on NULL at the entry point. Code here that calls the function gives it `ptr::of(x)`: a borrow, `x` or `mut x`, is an error, since a borrow ends with the call ([Memory](memory.md), Raw pointers).
- **A package with no `main` and an `export c fn` builds a C library:** `kova build` writes `lib<name>.a`, `lib<name>.so` (`lib<name>.dylib` on macOS) and `<name>.h`, named after the package, where it writes a program's executable. On Windows it writes `<name>.lib`, `<name>.dll` and `<name>.h` there. On iOS the output is a [static XCFramework](#building-and-linking) instead. No key in the manifest says so and no flag picks one of the two: the `export c fn`s say it, and a key could only disagree with them.

| In an `export c fn` | In the header | Meaning |
|---|---|---|
| `n: u32`, `p: Point` (an `export c struct`) | `uint32_t n`, `Point p` | Passed by value |
| `x: T` | `const T *x` | The function borrows the handle read-only |
| `x: mut T` | `T *x` | The function borrows it with `mut`. `out: mut f64` is `double *out` |
| `x: own T` | `T *x` | C gives the handle up |
| `s: String`, `xs: mut []u8` | `const char *s, size_t s_len`, `uint8_t *xs, size_t xs_len` | A pointer and a length |
| Returns `T` | Returns `T *` | A new handle, which C owns |
| `x: ?T`, `x: own ?T`, returns `?T` (handles) | The corresponding handle pointer | NULL is `null` |
| `ctx: ?AnyPtr` | `void *ctx` | A pointer the library only keeps and hands back |
| `f: ?c fn(?AnyPtr, []u8)` | `void (*f)(void *, const uint8_t *, size_t)` | A function of the host's, or NULL |
| `io: std::Io` | Nothing | The entry point gives the real one |

```rust
// src/api/cache.kova. No raw pointer, and nothing of `ptr::`.

export c fn cache_new(cap: usize) ?Cache {
    if cap == 0 {
        return null
    }
    return Cache.new(cap)
}

export c fn cache_put(cache: mut Cache, key: String, val: String) i32 {
    let stored = cache->put(key, val)
    if stored.error != null {
        return stored.error.status()
    }
    return 0
}

export c fn cache_size(cache: Cache) usize {
    return cache.len()
}

export c fn cache_free(cache: own ?Cache) {}  // dropped here; NULL is accepted, as free(NULL) is
```

```c
// The header the compiler emits, between its include guards and `extern "C"`.
typedef struct Cache Cache;

Cache *cache_new(size_t cap); /* NULL if there is none */

int32_t cache_put(Cache *cache, const char *key, size_t key_len, const char *val, size_t val_len);

size_t cache_size(const Cache *cache);

void cache_free(Cache *cache); /* cache may be NULL */
```

## Floating-point controls

- **The floating-point controls must be at their defaults whenever C calls or returns into Kova.** This applies at an `export c fn`, at a callback, and on threads started by C. Use round-to-nearest, ties-to-even; mask floating-point exceptions; and leave denormals-are-zero (DAZ) and flush-to-zero (FTZ) off. Kova assumes these settings and does not check them. Breaking the rule can change floating-point results or cause a trap, but does not compromise memory safety.

  Floating-point status flags after Kova code are unspecified. The compiler can compute float results at compile time or move operations before a loop, where they can set flags even if the loop never enters its body.

  For example, `export c fn add64(x: f64, y: f64) f64 { return x + y }` called from C with `(1, 0x1p-53)` returns `0x1p+0` under the defaults. On x86-64, if C sets round-up and flush-to-zero with `_mm_setcsr((_mm_getcsr() & ~_MM_ROUND_MASK) | _MM_ROUND_UP | _MM_FLUSH_ZERO_ON)`, that call can return `0x1.0000000000001p+0` instead. The change in rounding is what affects this sum.

## Building and linking

- **Reading `c.h` uses the [embedded C front end](compiler/build.md#implementation), not the system C compiler.** The build reads it once per target and caches the declarations; a pure native program uses [Kova's own loader or linker](compiler/build.md#run-paths), with the runtime's and `std`'s C shipped precompiled.
- **A program with package C sources, libraries or frameworks, or with a package that imports `c`, hands the final link to the system `cc` driver**, in development runs and tests too. Calling a libc function declared in `c.h` needs no `[c] sources` or `libs`, but still takes this link. The system link handles libc start-up, compiler support libraries, symbol versions and thread-local models; the built-in linker takes no arbitrary foreign objects. On Linux this link uses the host's glibc for its own target. For a different Linux target, Clang and LLD link a static executable with the same musl, Zig C routines and compiler-rt as a pure Kova program ([third-party notices](../THIRD_PARTY_NOTICES.md)). For macOS, a program with C needs a Mac and its Command Line Tools: Apple's `cc` links Kova's Mach-O object with the runtime's and `std`'s C archives Kova ships and `libSystem`, through Apple's `ld`, which dead-strips and signs the executable. A pure Kova program for macOS is written by Kova's own linker, on a Mac or on Linux, and uses `libSystem` too. For a browser the user's `emcc` compiles the C and links the program, whatever `$CC` names ([WebAssembly](compiler/wasm.md#a-program-with-c)). `$CC` selects the driver and may include arguments; unset, development uses `clang` if found and `cc` otherwise, release `cc`. Kova bundles no C compiler. The runtime the link takes is the install's, built with Kova by Zig's Clang, on Linux (for glibc 2.34 and later) as on macOS, so neither the host's compiler nor `$CC`'s flags reach it; only a [sanitized build](build.md#sanitizers-and-the-checking-heap) or one for another Linux compiles it, with Clang. So a program can't have a C name of the runtime's: an export, a definition or use in its C, or a `c.h` function or variable linked by a `kova_` name the runtime defines is `error[c-name]`, which says to rename it (every runtime name starts with `kova_`); a macro, type or constant so spelled is no clash.
- **Android builds a library for an app, not an executable.** The package has `export c fn` and no `main`. The NDK's Clang targets API 29 and compiles the package's C as position-independent code with dynamic thread-local storage, so an app can load the library after starting its threads. The build writes `libNAME.so`, `libNAME.a` and `NAME.h`. Only the exports are global. To link the archive into the app's own shared library, use the NDK link line in the header: it names the package's C libraries, aligns segments for both 4 and 16 KiB pages (`-Wl,-z,max-page-size=16384`) and keeps the library loaded across `dlclose` (`-Wl,-z,nodelete`). The archive alone cannot enforce either flag.
- **`kova build --target=ios-arm64` writes `NAME.xcframework` for an app**, from a package with `export c fn` and no `main` or commands. On a Mac with Xcode, the build checks and compiles the package separately for the arm64 device and simulator SDKs, from iOS 17.4. Each slice is a [static framework](https://developer.apple.com/documentation/xcode/creating-a-static-framework); only the exports are global. Add the XCFramework to the app target. Swift uses `import NAME`, C with modules enabled uses `#include <NAME/NAME.h>`. The module map links Security, CoreFoundation and the package's `[c]` libraries. With C modules off, add the `-framework` and `-l` flags listed in the header. Supply search paths for libraries outside the SDK in Xcode. Both embed settings link the code. Prefer Do Not Embed: the generated frameworks have no resources. `NAME` is `Kova_` followed by the package name, e.g. `import Kova_mathkit`. This avoids keywords and system framework collisions (even `foundation` can shadow `Foundation` on a case-insensitive volume). Only the bundle identifier changes `_` to `-`.
- **The author declares file metadata use.** The runtime imports `stat`, `fstat`, `fstatat`, `lstat` and `getattrlist`. Even size and type checks count. The final app link can strip unused calls; the compiler knows neither which calls remain nor whose files they access. Kova supplies no `PrivacyInfo.xcprivacy`. Declare actual use in the app's manifest, in the `NSPrivacyAccessedAPITypes` array. A third-party SDK must declare its own use in its own manifest. Add it to both `.framework` directories in a distribution copy (rebuilding replaces edits in `kova-out`). Choose Embed & Sign to deliver those resources. For `NSPrivacyAccessedAPICategoryFileTimestamp`, use only [applicable reasons](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api), such as `C617.1` for files in the app container, app group container or the app’s CloudKit container and `3B52.1` for files the user specifically granted access to. The SDK wrapper reason `0A2A.1` doesn't cover internal uses. Check every category against [Apple's list](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype). The runtime requests the full path with `getattrlist`, not disk space. The package's own code may require other entries. If no approved reason applies, remove the use.
- **Linux installs can supply the fixed C and assembly of `std` for executable links.** The default system driver (including plain `CC=cc`) can use these objects, built without the user's `HOME`, `PATH` or `CPATH`. Native objects require compatible glibc headers. A cross link uses only objects for the bundled musl target. Native development and release builds compile `std` with the same flags. Both also accept `CC=cc` with only `-fuse-ld=lld` and absolute `-L/…` search paths: these change the link, not the compilation of `std`. As with plain `cc`, user include paths apply to package C, not to installed objects or the system header check. A missing or mismatched object, an explicit alternative driver or other options, a sanitizer or a library build keeps the source route. Package C and the final link still use the selected driver and environment.
- **The manifest lists C libraries to link and, optionally, C source files**, which the system C compiler builds and the shared cache stores. There are no build scripts and no free-form compiler flags: a `#define` goes in a wrapper `.c` source.
- **Assembly is a source too: a `.S` file, called through `c.h` as a C function is.** The C compiler preprocesses it, so its `#include` and `#if` work. Why no inline `asm` in Kova: the reader can't review it beside the code it sits in, the development backend would need an assembler and register constraints, and inline `asm` can be added later, where taking it out would break programs.
- **`c.h` needs headers for the target's C ABI.** A header that writes its declarations out and includes nothing needs no system headers. With C, Kova builds for x86-64 and arm64 Linux, for arm64 macOS on a Mac, for x86-64 and arm64 Windows with llvm-mingw, and for a browser with Emscripten. Android libraries use the Android NDK (r28 or later), iOS libraries Xcode’s device and simulator SDKs.
- **Target differences inside `c.h` are C's own `#if`.** A `c::` name that exists on one target only is used from a file with that target's suffix ([Platform differences](modules.md#platform-differences)).
- **Calling an inline function needs the system C compiler**, in development too. It compiles a small wrapper for each inline function the program calls, and the cache stores it; the same file checks the declarations, layouts and constants used against the system compiler's reading. An inline function with `...` can't be called, as no wrapper can pass on what `...` takes. A function or variable `c.h` defines with a symbol is the program's once. It is linked whether or not Kova code calls an inline function, so C sources that call it by name find it, before a library's of that name; the wrapper of an inline function that no reached code calls is checked, and not linked, so an unused function never changes what a program does.

```toml
[c]
libs    = ["sqlite3"]              # link against an installed library
sources = ["vendor/stb_image.c"]   # or compile these with the system C compiler, cached per machine
```

- **`[c]` takes `libs` and `sources`, and nothing else.** `[c.linux]` or `[c.linux-arm64]` adds either for one OS or target ([Platform differences](modules.md#platform-differences)). A library is the name `-l` takes (`"z"`, not `-lz` or `libz.so`). A source is a `.c` or `.S` file of the package, by its path from `kova.toml`'s directory. A `\` or a `:` in that path, or a `.` or a space at a name's end, is an error on every system, though a name on Linux can hold them: Windows reads another separator, a drive or a second stream of a file there, and can drop the ending, so a path that is harmless where it was written could name a file outside the package on Windows. Each source is compiled in its package's directory with the build's optimisation, sanitizer, `-pthread` and `-fno-common`, the compiler's default C standard, no warnings shown and `-I.`, so `c.h` and a source can share a header by its path.
- **Only `[c.macos]` and exact macOS tables take `frameworks = ["CoreFoundation"]`.** Apple's linker takes `-framework CoreFoundation`, not `-lCoreFoundation`. As with `libs`, each name occurs once in a list. Across tables and dependencies the last occurrence counts, with all frameworks after all `libs` so a library can call into a framework.
- **Kova checks before the link that the program defines each C name once.** It reads the external symbols of the objects the link takes from the package and its dependencies, their `[c] sources` and the files it compiles for `c.h`, of `std`'s C for each module whose C the program calls (its `kova_<module>_*` names and those its own C hides under `kova__<module>_*`), and of the program's own object, and reports each name two of them define as one error naming every definition: at the definition in `c.h` where `c.h` defines it with a symbol, at an export it is the C name of, else at the line of `[c] sources` that lists the source. A weak definition gives way and is no second one; a tentative one, `int x;`, is a definition, as `-fno-common` makes it on every target; a name C reserves for its implementation (`__x`, `_X`) is the compiler's and not checked. Why before the link: linkers differ, as Apple's drops a duplicate nothing uses and merges tentative definitions where GNU ld reports both, so a package would link on one OS or build mode and fail on another; and on macOS, where `std`'s C is an installed archive, Apple's linker takes no member for a name the program already defines, so a program's `kova_math_sin` would replace `std::math`'s without a word, where Linux's link fails. A static library `[c] libs` lists is checked where the link takes its members, and which members a link takes is that linker's answer, read from it, never worked out by kova: GNU ld and LLD refuse a name that a member they take defines and the program, or another member they take, defines too, and kova reports their refusal as the check's error, at the line of `[c] sources` that lists the program's definition, at the export, or between two libraries at the line of `[c] libs`, naming the member as the linker does (`libfoo.a(foo.o)`); on macOS the link runs with `-why_load`, which names each member Apple's linker takes, and kova reads those members after the link and checks their names with the program's, deleting the executable on an error, as Apple's linker, with the dead stripping every macOS build does, only warns, or says nothing where both copies are dropped, and binds the library's own calls to the program's copy. A member no link takes may define one of the program's names: every linker agrees, and replacing a library's function so is an old C practice. A library's weak or tentative definition gives way, as at the link. A shared library is not read: the program's definition interposes the library's, which every linker accepts (see Costs accepted).
- **A dependency's `[c]` is built and linked as the package's own**, with no line of the user's. Its hash holds `c.h` and the C its sources need, and the package's own build rejects C that reads a file a fetch would leave out (`c-left-out`), so what builds as the author's package builds as a dependency.
- **A library outside the linker's directories is found through `LIBRARY_PATH`**, the C compiler's own variable, as a header through `CPATH`; there is no `pkg-config`.
- **On Linux, cacheable `.c` compilations with the system GCC or Clang see a fixed set of environment variables.** Changing a variable for the program shouldn't recompile its C, but a driver configuration can read variables too. So Kova passes the environment it keys to the compiler and its preprocessing checks, even when the cache is unavailable. It passes `PATH`, `HOME`, `XDG_CONFIG_HOME`, `XDG_CONFIG_DIRS`, `CLANG_CONFIG_FILE_USER_DIR`, `CLANG_CONFIG_FILE_SYSTEM_DIR`, `CPATH`, `C_INCLUDE_PATH`, `CPLUS_INCLUDE_PATH`, `OBJC_INCLUDE_PATH`, `OBJCPLUS_INCLUDE_PATH`, `LIBRARY_PATH`, `SOURCE_DATE_EPOCH`, `TZ`, `TZDIR`, `SDKROOT`, `DEVELOPER_DIR` and `MACOSX_DEPLOYMENT_TARGET` when set, and sets `LC_ALL=C` and `PWD=/proc/self/cwd`. The compiler doesn't inherit `TMPDIR`, the caller's locale or `LD_LIBRARY_PATH`. Setting `LD_LIBRARY_PATH` to run a program doesn't prevent reuse of its C objects. Links still inherit it. GNU `ld` searches those directories for libraries that a shared library needs. A wrapper selected as the compiler (for example, `CC="ccache gcc"` for package C) or an override such as `GCC_EXEC_PREFIX`, `COMPILER_PATH`, `CCC_OVERRIDE_OPTIONS` or `LD_PRELOAD` keeps the normal tool environment and bypasses object reuse. Builds that require Clang can select it instead of `CC`. This restriction doesn't apply to assembly sources, linking, making archives or running the program.
- **On macOS the same holds for Apple's own drivers**, `/usr/bin/cc`, `clang` and `gcc`. They get the same variables and `TOOLCHAINS`, which `xcrun` reads, and no `PWD`. Reusing an object still runs the preprocessor each build, as nothing there can trace what a compile looks for. The assembler could read a file the preprocessor doesn't see. Kova therefore compiles sources with inline `asm` every build unless it can restrict the strings to symbol characters or, for basic assembly without operands, plain instructions with no way to spell a directive.
- **A library build keeps only its exports global.** It bundles the package's C objects, its native code and runtime support into `lib<name>.a` and `lib<name>.so` (`.dylib` on macOS), and makes every other symbol local, its C sources' and `std`'s included. On Windows it links the objects straight into a DLL, giving the linker a `.def` file of the package's exported functions and turning off automatic exports. It checks the linker's final list against the package's exports. With foreign objects or libraries it also links first with the same functions as roots but no exports: an explicit C export could redirect a public name and leave the final list unchanged. The import library supplies a stub for each function, so the header needs no `dllimport`: no data is imported. The header's first lines name the link line.
- **The [shipped `std` C](compiler/build.md#shipped-c-support) is separate from a package's `[c]`.** Its names are private to `std` and not in the package's `c::` namespace.

## Decided, not built

- **A program that exports has a header too, and the package's own C includes it,** so the C compiler checks a call of a Kova function by name. Twelve fresh writers of twelve copied such a prototype into their `.c` file by hand, where nothing compares it with the function.

## Costs accepted

- **A name the program and a shared library `[c] libs` lists both define links, and the library's own calls reach a different copy per OS:** on Linux the program's, which interposes it, on macOS the library's, bound in its two-level namespace. Checking it would mean reading every system library's exports, which differ by version and OS, and refusing the interposition C programs do on purpose.
- **Linkers can take different members of static libraries, so a duplicate a member brings can still differ by OS.** Apple's linker searches every archive for every name still undefined, GNU ld an archive once, at its place on the line: where `libtally.a`'s member defines `tally` and `libmore.a`'s defines `more` and `tally`, a program that calls both, linking `tally` first, takes both members on Linux, which then define `tally` twice, an error, and only `libmore.a`'s on macOS, which links. Each OS's error is its own linker's truth, never a guess at another's.
- **No block marks the unchecked lines, in a package or in `std`.** A reviewer searches for `c::` and `ptr::`, and for a `*` in a signature.
- **A borrow that C keeps compiles.** Only C's documentation says which a function does, so "C keeps only what `ptr::of` gave it" is the writer's to hold to; a `static inline` in `c.h` that returns its argument makes a kept pointer of any borrow.
- **A `c::` call can perform I/O with no `io` in sight, and so can every caller of its wrapper:** a call under a `lock` doesn't show as a wait. A wait inside C ends with no `io`, so a task in a C call holds up its block, as one that computes without asking does; and a test on a simulated `Io` that reaches C reaches the real disk.
- **Names after `c::` break the capitalisation rules**, and every module of a package sees every name in its `c.h`.
- **A macro that isn't a plain constant, and a C global, need a line of C** in `c.h`, and a call to an inline function is never inlined.
- **A C struct is filled in one field per statement**, since it has no literal.
- **Checking a target needs that target's headers**, unless `c.h` writes its declarations out. A hand-written declaration can disagree with the library, as in C.
- **Two packages that wrap the same C library can't exchange its handles**, because `c::` types stop at the package boundary.
- **`c fn` can be read at first as "written in C"**, as all four readers of it in the trial said, though none answered so.
- **An `export c fn` that returns one of our types allocates, and nothing in its body shows it.** One slice parameter is two parameters in C.
- **C that changes the [floating-point controls](#floating-point-controls) must restore the defaults before Kova runs again.** C cannot rely on the status flags it reads after Kova runs.
- **A NULL handle from a C caller panics**, which ends the host. So does any panic in a library.
- **A stack overflow in a library is the host's**: a library sets no handler, as it doesn't own the thread, so the host gets what it set, usually a plain segfault with no panic line ([Errors](errors.md#panics)).
- **A library's hash reads a flag first** (one load) to see whether its seed has been read, as it has no start-up to read it before.
- **`MIMALLOC_*` environment variables also configure the private heap in a Kova library.** On Linux, `MIMALLOC_ALLOW_THP=0` stops the private heap from requesting transparent huge pages, and `1` makes it request them even where the system has none free; neither changes the host process's huge-page policy. Without either, the thread that grows the heap opens `/proc/buddyinfo` for a moment, close-on-exec. A host whose system call filter kills on `openat` sets one of them; a filter that returns an error needs nothing.
- **On glibc a shared library with the private heap stays loaded after `dlclose`.** A host thread can still run the heap's cleanup code when it exits. Reopening the library keeps its state: static variables are not initialized again. If you link the `.a` into your own shared library on glibc, link with `-Wl,-z,nodelete` for the same reason. On macOS the loader already keeps a dynamic library with thread-local variables loaded.
- **A library's `.a` is one member**, so a program that calls one export takes the member for all of them. On Linux the Kova bodies share code sections: `-Wl,--gc-sections` can drop unused sections of C and runtime support but not individual Kova functions.
- **A handle given up twice is C's double free**, found by a sanitizer, not by the library.
- **C can pass one address twice** (two `mut`, or `mut` and a borrow of the same value), which the body's rules assume can't happen; the entry doesn't check for the overlap.
- **A Windows DLL uses the UCRT aligned heap**, including for ordinary blocks so that the same function frees both. A private heap would need its own start-up and thread cleanup under the loader lock. The DLL leaves no callback on a host thread, so the last `FreeLibrary` between calls can unload it and loading it again starts fresh. A host calls no export while holding the loader lock: a call can wait for a thread whose start or exit takes the same lock.
- **Windows has an import library instead of a static library.** The COFF linkers don't have the partial link that hides the runtime and `std` names inside a static archive. Shipping those names to the host's linker could make two runtimes collide.
- **A library build on Linux or macOS needs an archiver** beside the C compiler: GNU or LLVM `ar` (or `llvm-ar`) on Linux, or `/usr/bin/libtool` from Apple's developer tools on macOS. The archiver writes fixed timestamps, user and group IDs, and permissions in the static archive's headers.
- **A package's C is compiled with no warning shown**, as its author's; the C compiler's errors are shown whole.
- **A field is written through a raw pointer by reading the struct, changing it and writing it back**, which is wrong for a record shorter than its struct, or by a `static inline`. Reading one, `ptr::read(p).field`, reads that field alone ([Memory](memory.md)).
- **A C struct whose fields a library declares is a value on that library's target only**: glibc's `FILE` has its fields, so `c::FILE` is a value there, where a library that declares it without them keeps it behind a pointer.
- **Nothing on the line says a union's fields share their bytes:** `ev.data.fd = fd` then `ev.data.u32 = gen` compiles and loses the first. A union turns a number into a pointer with no mark, and a handle that holds one can copy its pointer out as a number.
- **A plain field compiles where an `indirect` one was needed.** `strm: c::z_stream` breaks where C kept the struct's address, and only C's documentation says it did. The owner has to be built before C is given the address.
- **A typedef's name hides that a value is a pointer that may be null**, as in C.
- **A struct that holds a `c::` number moves:** `struct Entry { mtime: c::time_t }`, where the fix is a field of `i64`. The rules on a pointer field and on a parameter with no `const` are still read off the target's headers, and so is a bare `c::` value on a `spawn` line. A generic function's type argument inferred from a `c::` value is its number's, so `both(t, t)` with `t: c::pthread_t` copies on glibc and is `pointer-argument` on musl.
- **A `bool` a `void *` borrows can come back as a byte that is neither 0 nor 1**, unchecked, as anything C writes is. Pass a `u8` where C may write one.
- **A C function that only reads through a pointer with no `const` needs `mut` and `->`:** `ferror`, SQLite's `errmsg` and `column_*` take the handle without `const`, so a read of them is written as a change. The header is the only witness the compiler has.
- **A `c fn(…)` type shows C a callback with no parameter names and no typedef**; the doc comment says which is which. A raw pointer in one is never `const`, so a C type with a `const` pointer and no length has no `c fn(…)` type.
- **The caller must check which address C passes back and how long it keeps it.** C's signature doesn't pair arguments with callback parameters. A match anywhere can hide a mistake, and unrelated data and a callback argument supplied by C can look like a mismatch. The comparison above checks types, not read against write. It doesn't reject a raw pointer, inspect a callback in a variable or compare variadic extras. A `null` or untyped `void *` argument may be the context, and an `AnyPtr` or `?AnyPtr` callback parameter can take any address, so either disables this comparison for the call. A callback that leaves through `longjmp` skips our drops and lock releases. Two function pointers aren't compared, so a wrapper can't ask whether one is `c::sqlite_transient()`.
- **The checker doesn't model every distinction between C types**, `volatile` on a pointee among them; a sanitizer or control-flow integrity catches a call through an incompatible signature.
- **A type with no `pub` can be in the public header by name**: renaming it changes the C API.
- **A plug-in's entry point can't be written**: it is a global symbol that names its host's types (`sqlite3_extension_init`), and no `c::` name stands in a header.
- **`errno` is read on the line after its call only where that call's line drops nothing**, as a clone's `free` may change it; otherwise the call and the read share one `static inline`.
- **C may write past a `List`'s length, inside its capacity**, where nothing reads it: the length stays. The length C wrote comes back as a result, as `snprintf`'s, and the program slices by it.
- **A view passed as a C string costs a `.clone()`**: the NUL must be the compiler's to see.
- **A buffer passed for a `const char *` has no NUL the compiler checks**: `c::strlen(buf)` reads to the first zero byte, past the end where there is none.
- **A system-linked program uses libc's start-up.**
- **An ordinary executable built for another Linux architecture uses one bundled mimalloc heap for both the runtime and the program's C**, as a pure static executable does for the runtime and `std`'s C. The static link has no shared libraries whose allocator must stay separate. C gets mimalloc's behavior on heap misuse instead of Zig's release allocator. Neither heap is stock musl's, so its stricter checks for some double frees and overruns are not part of this link. An ordinary build of the same program for a glibc host has two heaps: C uses glibc's allocator and the runtime uses its private heap.
- **A struct passed to or returned from C by value is copied once more than C would copy it**: into a home rounded up to whole words at the call, from which the convention's registers or stack slots are filled, so one placement rule serves every target's convention.
- **A typed pointer from a `void*` is the writer's claim**, checked by nothing.
- **A line with a `c::` number can compile on one target and not on another**, where its value differs or no longer fits. Every number among a variadic call's extra arguments is typed by hand, and nothing checks the type against what C reads. `c::SEP`, C's `':'`, is a number where `':'` here is a `u8`. Two names of one value, as `EAGAIN` and `EWOULDBLOCK` on Linux, take an `if` and not two `match` arms.
- **Every call on a C handle whose header says no `const` is `->`, and a read of a shared one takes `lock mut`.** None of SQLite's functions takes a `const` connection or statement, so inside a wrapper the arrow is on every line; it earns its place where the handle is used.
- **`std::AnyThread` is the author's word, and `const` in a header is read as "safe in several tasks at once".** Nothing checks either, and a cast in `c.h` gets round the second.
- **A child object handed out as a value of its own can be used or dropped outside the `lock` that guards its parent**, as a statement of a connection. A wrapper keeps a child a local of a function on its parent, or its functions take the parent.
- **A pointer a `c::` call returns is bare**: it may point into a handle's object, and nothing ties it to the handle.
- **What no type holds is outside the rule:** a C function that takes no handle (OpenGL's current context, `setlocale`, a library's global state), a handle that is a number, a library that asks for the main thread, C calling one of our functions on a thread of its own.
- **No word says one C function is safe beside other callers.** `sqlite3_interrupt` from another task takes a declaration of it with `const` in `c.h`.
- **A wrong `#c(never_blocks)` is unchecked**, and a whole executable runs on threads for one reached `#c(thread_bound)`.
- **The epoll runtime reserves an 8 MiB demand-paged stack per fiber**, so C called in place has a conventional stack budget, at a cost in address space. `#c(blocks)` work runs on a pool of up to 512 helper threads; opaque C that waits on work needing another slot can still deadlock, and a stop can't make it finish.

## Alternatives considered

| Idea | Why not |
|---|---|
| Binding files generated from a header and checked in, as Rust's `bindgen` | A stale binding is memory corruption with no error, each platform's layout needs its own file, and C names must be renamed. The header is read once per target and cached |
| `extern fn` and `extern struct` declarations in the language | A second syntax for what C already says, in which a layout can be copied wrongly |
| Naming a header in a source file, as Zig's `@cImport` did | The headers a package uses are one C translation unit, read once. Zig removed `@cImport` in 0.17 for a separate translation step |
| Listing headers in the manifest | Defines, include order and wrappers for macros would each need a manifest key; a header says all three in C |
| Renaming C names to fit the capitalisation rules, or dropping a library's prefix | A reader can't search the library's documentation for the name, and an agent has to predict a renaming rule |
| `unsafe` around every C call, as Rust | `c::` already marks the line. In the dry run a whole test ended up inside one `unsafe` block, which hid the calls that mattered |
| Separate C integer types, `c_int` and `c_long`, as in Zig and Rust | A conversion at every call for `int`, which is `i32` on every target. A typedef's name already gives a spelling that is right everywhere |
| An escape syntax for a C name that is a reserved word, as Zig's `@"in"` | After `c::` or a `.`, nothing but a name can follow |
| Inline `asm` in Kova | A `.S` source called through `c.h` does the job; the reader can't review inline assembly, and it can be added later where removing it can't |
| `?Ptr<void>` for C's `void*`, as Rust's `*mut c_void` and Zig's `*anyopaque` | It looks like a `Ptr<T>` and works with none of `ptr::read`, `write`, `add` or a generic `Ptr<T>`, and keeps `void`, a word and a type with no values, for one C spelling. The one rule it keeps, C's `T*` is `?Ptr<T>`, helps only a reader: the compiler reads `c.h`, and this table holds the pair. `AnyPtr` has its own name, as Go's `unsafe.Pointer` |
| `RawPtr`, `UnsafePtr` or `OpaquePtr` for `AnyPtr` | Every `Ptr<T>` is raw and unchecked, and `unsafe` is no word here; C's opaque pointer is to a struct the header doesn't define, `Ptr<c::sqlite3>` |
| `?Ptr<u8>` for C's `void*` | The header would say `uint8_t *`, and every C caller would cast |
| An `AnyPtr` that becomes any `Ptr<T>` where one is expected, as in C | Our own code would follow a pointer nobody typed |
| `ptr::cast(p)` anywhere a pointer type is expected, as Rust's `p.cast()` | As an argument, the type claimed would stand in the callee's signature, off the line |
| A cast to one of our types, to reach a context kept in C's memory (libuv's `handle->data`) | A second owner of our value; the binding's C adapter passes the context to the declared callback |
| A slice of C's memory, as Rust's `slice::from_raw_parts`, even for one call | The function given it may call the C that frees it, which nothing sees; a copy ends the question at the line |
| An owned `String` passed as a C string because it has a trailing NUL | The terminator says nothing about interior NULs |
| A hidden NUL-terminated copy when a view is passed as a C string | An allocation nothing shows |
| A panic where a `String` with a NUL inside reaches C | Text from a client would stop the process |
| C's type for a number from C (`int` is `i32`, `1L` is `i64`), as bindgen gives | `usize(c::BUFSIZ)`, `i16(c::POLLIN)`: conversions that can't fail and say nothing; C's type for `1L` and `sizeof` differs by target and has no name here |
| An enum constant typed `i32`, or as its enum | C makes an enum with no negative value `unsigned` and its constants `int`, so `code != c::CURLE_OK` wouldn't compile; a writer would open the header to learn whether a name is a `#define` |
| A number among a variadic call's extra arguments passed as C types it, `int` for a literal | A wrong default there is silent: `-1` where C reads a `long` arrives as 4294967295 |
| Two `c::` names of one value in two `match` arms | The second arm would be dead on one target and live on another; C and Go reject the same |
| A literal for a C struct | Breaks when a platform or a version adds a field; `c::NAME {` would be ambiguous with a block |
| A mark on reading a union's field, as Rust's `unsafe`, or no field access at all, as cgo's byte arrays | Reading one does nothing unchecked until `ptr::` or `c::` uses it, and whether a name is a union's field differs by C library |
| A second word for a value that stays at one address: `pinned`, `std::Box`, Rust's `Pin` | `indirect` already puts a field on the heap |
| A C function pointer with no type of ours, a typedef in `c.h` called through a `static inline`, as cgo has it | A callback that takes the library's own type can't be declared in `c.h`, a library with no C would need one, and each callback type costs a line of C |
| A `c fn(…)` type that lists C's parameters one for one, `c fn(?AnyPtr, ?Ptr<u8>, usize)` only | No raw pointer says read-only, so every header would lose `const` |
| Calling a C function pointer as `f(args)` | The one unchecked call with no mark on its line |
| A mark on the type as the whole answer, Rust's `unsafe impl Send`, with `std::Mutex` for one at a time | A C call that changes its object would sit behind a read-only handle, so an INSERT is written `lock app.db`, and a function that spawns must ask for a second property, "may be shared" |
| Every handle crosses tasks as an owner does, with no word, as Go and Zig | A wrapper of GTK compiles `spawn set_text(mut label, io)` and nothing asked its author. Refusing later would break every program that moved a handle |
| `std::Send`, Rust's name, or `std::ThreadSafe` | "Send what, where?" "Thread-safe" is C's word for many callers at once, which a SQLite connection isn't; the library's documentation speaks of threads |
| `unsafe` before the word, as Rust's `unsafe impl Send` | The word is legal only on a type that holds a raw pointer, so it is always a promise |
| A raw pointer that moves, as a `String` does | C hands out a second pointer on ordinary lines (`sqlite3_db_handle`, a list's `next`), so the one name it promises isn't one; a `c::` struct would copy on one platform and move on another |
| A pointer C returns from a call on a handle belongs to that handle, and leaves it only with a word | It rejects the `prepare` all three dry-run writers wrote; in C a child made from its parent is the usual constructor, so the word would be written by reflex |
| A child tied to its parent by the view rule, as a Rust lifetime, `fn (db: mut Db)->prepare(sql: String) Stmt in db` | A view is read-only and never dropped; a statement is stepped and finalized. A hold strong enough to keep the parent's lock forbids two statements at once |
| No mark on a function that calls C, read as "keep threads" | It meant both "the author chose threads" and "the author never asked", and a library's omission showed only in someone else's executable |
| A mark named for where the call runs, `#thread(pool)`, `#thread(here)` | Where it runs depends on the runtime; a fact about the C stays true when the runtime changes |
| Run unmarked C in place on an epoll worker | A blocking call could freeze or deadlock other tasks on that worker without a build message |
| Hop to a pool thread for every C call, as Go's cgo | Splits per-thread C state between calls and can't carry thread-bound handles |
| A scheduler setting, a package-wide `#c(never_blocks)`, or a mark per type | The build picks the scheduler; only a per-function mark makes the promise visible and lets cheap calls run in place |
| A wrapper that takes `io` because its C call does I/O, by convention | The body never reads it, and it promises what it can't keep: a limit, a stop and a simulated world reach no C call |
| A word in a signature for "reaches C", checked both ways | On every caller it is an effect system that function types and interfaces must carry, and `strlen` would be marked as `sqlite3_step` is |
| `export(c) fn` in place of `export c fn` and `c fn` | The same for an API, but wrong on a callback and on a pointer's type, which export nothing |
| A mark above the function, `#export(c)` | It can't stand inside a type, so a pointer's type needs a second spelling; `#c(…)` already says the body calls C |
| One word, `export`, for a published function, a callback, a function pointer's type and C's layout | It said four things, and an `export fn` in a module `public` doesn't list was left out of the header in silence |
| `extern` | "Defined elsewhere" in C, Zig and C# |
| `export` for other Kova packages too, in place of `pub` | A `c` left out would be silent, and `pub` also shares a name inside the package and marks fields |
| A callback as a plain `fn`, checked where it is passed | Writers did as well, readers didn't: nothing on its line says C calls it |
| `callback c fn` | One more word for what the error above catches, and the type would no longer be the declaration without its names |
| A file or a block for each audience, in which every name is exported | Moving a function changes the ABI, and a hunk doesn't show the audience |
| A form of its own for a function only the package's C calls by name | Rare: `export c fn` serves, and in a library the function also shows in the header. `fn c::name(…)`, checked against `c.h`, if programs ported from C a function at a time need it |
| Raw pointers and `ptr::` calls in the body of every `export c fn`, as Rust's `extern "C" fn` | The dry run changed state behind a handle by reading the value out and writing it back, and a forgotten write-back is a double free the compiler can't see |
| Save, set and restore the floating-point controls at each entry from C, including callbacks | Every entry would pay for it, even when the controls are already at their defaults. Returns from C into Kova would still need to restore the defaults |
| An `export c fn` that returns an ordinary Kova struct by value | C would need its layout, which the compiler is free to choose |
| A manifest key for a C library, as Cargo's `crate-type` | A second statement of what an `export c fn` already says |
| A flag that asks for a C library, as Go's `-buildmode=c-archive` | A choice per build with nothing to choose: the build writes all the forms for its target |
| A persistent thread pool in a library build | Persistent threads break `fork()` and `dlclose()` in the host |
| `export c const` as a C `enum` constant | An `enum` constant holds only an `int` |
| A raw pointer that says read-only, so a header's raw pointer can be `const` | [Memory](memory.md#alternatives-considered)'s reasons hold, and it would change C's `const T*`, `ptr::of(x)` and every header |
| A C global as a `c::` name, as cgo's `C.var` | A variable in one C library is a macro in another. If it comes, `c::name` of a variable is its address, never a bare value |
| kova finding the members a link takes itself, searching `LIBRARY_PATH` and the C driver's directories as `-l` does | A copy of three linkers' rules that must stay exact: GNU ld searches an archive once at its place on the line and Apple's every archive for every undefined name, and weak references, the runtime's references and each linker's directories change the answer too. A difference is a false error or a missed one, and finding the directories costs a run of the C driver per build. The linker's own report is exact by construction and costs nothing where no library clashes |

### Not yet

- **A runtime per task, or a thread of its own for a task that reaches `#c(thread_bound)`**, in place of one backend per executable: a program that needs both. The mark already says what it needs, so no source changes.
- **A host-owned pool handle for hot C loops in a library**, a longer-lived owner of the call-scoped threads: a host that calls a parallel export in a tight loop.
- **An `export c fn` that returns a `String` or a slice, as a view result, `String in cache`**: a C API that can't take the caller's buffer.
- **`export c enum`**: a need beyond status constants; a C enum's width is the compiler's.
- **A `c struct` with a raw pointer or a `c fn(…)` type as a field**: a C API that passes such a struct.
- **Calling a function pointer whose type has an `own` parameter, a handle result, `...` or another calling convention**; such a pointer is already held and passed.
- **A plug-in's entry point** that names its host's types: a program that writes a plug-in.
- **`indirect` before a typedef of a number or a pointer**, and a `bool` field of a C struct borrowed with `mut`: a program that needs one.

## Open questions

- **Can an `export c fn` take or return geometry vectors?** Their memory layout matches C, but layout alone doesn't choose how a signature passes them or what the header declares.

### Deferred until a program needs it

39. **Where another target's headers and libraries come from, and how a library outside the default paths is found.** A browser's headers are those of the user's Emscripten SDK, which the `emcc` on the `PATH` names, Windows' those of the user's MinGW-style Clang, Android's those of the user's NDK, and iOS's those of Xcode. For other targets a directory each, registered on the machine, is the likely answer to the first. For the second, the C compiler's own `LIBRARY_PATH` and `CPATH` serve, with no `pkg-config` ([Building and linking](#building-and-linking)). But for a browser's and Windows', no command fails when a listed target's headers are missing ([Platform differences](modules.md#platform-differences)).

306. **A declared layout: exact bytes, with their byte order.** What it buys is review, not a capability: a binary format's layout written once, checked against its spec's table by a reader and its widths by the compiler, where each read and each write otherwise repeats an offset, `u32.from_little_endian(b[at + 4..<at + 8])`, a wrong one silent. Everything it does has a form already: byte-order reads and writes, shifts and masks for bit fields (as Linux's `FIELD_GET`), a C struct of `c.h`, packed or not. Its byte order belongs in it: a layout in the host's order, as Zig's `packed struct`, reads a big-endian header wrong on a little-endian machine, which Linux's `__be16` types exist to catch. A candidate: a fixed-layout reader and writer as a codec of `std::serde`, as Go's `encoding/binary.Read`, before a type modifier. Trigger: a program with such a format whose hand-written offsets caused a bug, or bit fields masks can't keep readable. The word `packed` stays reserved. A plain struct's own layout is unspecified ([Memory](memory.md#programs-with-no-os-kept-open)); a declared layout would let a program specify its bytes and byte order.

307. **Alignment control.** A real gap, not sugar: no Kova type can ask for more than its fields' alignment, so two counters two tasks write can share a 64-byte cache line ("false sharing"), and a buffer can't be page-aligned. The only form is a struct declared in `c.h` with C's `_Alignas` or `aligned`. Rust has `#[repr(align(N))]`, Zig `align(N)`, Odin `#align(N)`; Go pads by hand. Trigger: a program measured losing time to false sharing, or C or a device that needs an aligned buffer.

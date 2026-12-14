//! C flags for linked runtime support, package C and side files.

const std = @import("std");

pub const release = [_][]const u8{ "-O2", probes, floats, no_tail_calls };

/// A frame larger than a page touches each of its pages as it enters, so it can't step over
/// the guard page that ends a stack: a stack overflow is then a fault on that page, which
/// start-up's handler reports (`kova_on_fault`, `runtime/core/core.h`). Every build, GCC's and Clang's.
pub const probes = "-fstack-clash-protection";

/// Float arithmetic is IEEE (design/expressions.md), so `a * b + c` is two roundings, never
/// one fused multiply-add: GCC fuses it at `-O2` where the target has FMA, and not at `-O0`,
/// and Clang at `-O0` too, so a test and a release build would print different digits
/// (`tests/cases/native/dev_floats_unfused`). Every build's C, the
/// program's, its package's sources and `std`'s, is compiled with it; never `-ffast-math`.
pub const floats = "-ffp-contract=off";

/// No call in tail position becomes a jump, and no recursion in tail position a loop: Clang 21
/// at `-O2` (LLVM's tail recursion elimination) turns a function that calls itself last with a
/// struct passed by value, as a type's `==` or hash of an `indirect` field
/// (`kova_eq_Path_1_Node(*a.rest, *b.rest)`), into a loop that writes its own copy of the
/// argument, yet keeps it marked as only reading memory, so the inliner drops the copy a caller
/// makes. The loop then overwrites the caller's value and its original tail leaks on drop
/// (`tests/cases/expressions/eq_fields`; llvm/llvm-project#235074). Use the same flag for
/// both compilers. It is unnecessary at `-O0`, where neither pass runs.
pub const no_tail_calls = "-fno-optimize-sibling-calls";

/// The C flags of a development build. Its traces walk the frame pointers (`runtime/core/trace.h`):
/// C that keeps one leaves the chain whole from a Kova callback through it to its Kova caller.
pub const unoptimized = [_][]const u8{ "-O0", probes, floats, frame_pointers };
pub const frame_pointers = "-fno-omit-frame-pointer";

/// `--sanitize`'s, to compile and to link (`driver/c_build.zig`, and a case library's host,
/// `cases.zig`): AddressSanitizer, with LeakSanitizer, and UndefinedBehaviorSanitizer, whose
/// first report ends the program, so it fails the test or the run, as AddressSanitizer's do.
/// GCC links UndefinedBehaviorSanitizer's runtime, `libubsan`, apart from `libasan`; Clang's
/// comes with it. Use `undefined` so Clang enables `function` without naming a check GCC
/// lacks. Keep `object-size` off (it does nothing at `-O0`; AddressSanitizer checks access
/// past an allocation). Name `bounds` for Clang's `local-bounds` and `float-cast-overflow`
/// for GCC; neither is enabled by that compiler's `undefined` group alone.
pub const sanitize_address = [_][]const u8{
    "-fsanitize=address,undefined,bounds,float-cast-overflow",
    "-fno-sanitize=object-size",
    "-fno-sanitize-recover=all",
    "-fno-omit-frame-pointer",
};

/// `--sanitize=thread`'s, to compile and to link.
pub const sanitize_thread = [_][]const u8{ "-fsanitize=thread", "-fno-omit-frame-pointer" };

/// The words after the C compiler's that join objects into one (`cc -r`), as `std`'s C and a
/// library's object are joined: no start files, no C library, and no sanitizer's runtime,
/// which Clang before 21 copies whole into the joined object when `$CC` names a sanitizer
/// (llvm/llvm-project#147905), so the program's link, which links it too, defines each of its
/// names twice. GCC and Clang take `-fno-sanitize=all`.
pub const join = [_][]const u8{ "-r", "-nostdlib", "-fno-sanitize=all" };

/// The code-generation flags of every native build's C, its package's sources, side files and
/// runtime support: position-independent, so one object links into an executable or a shared
/// library; no common symbols, so two C definitions of one name are an error the duplicate
/// check and the linker both see; a section for each function and variable, so the link drops
/// those it never reaches. The object cache accepts each of these (`objects.zig`, `probeable`):
/// a flag here must not hide an input, change the preprocessing phase or add an output, or
/// every package object would be compiled again in each build.
pub const objects = [_][]const u8{ "-fPIC", "-fno-common", "-ffunction-sections", "-fdata-sections", "-pthread" };

/// The code of an object only an executable links, as `std`'s C in a program: position-
/// independent, so a position-independent executable takes it, yet free to call and inline its
/// own global functions as an executable's, which GCC's `-fPIC` isn't, since another object of
/// a library could replace them. An executable at a fixed address takes it too.
pub const executable = "-fPIE";

/// The C flags of `std`'s own C (`std_c.zig`, and the shipped libraries `build.zig` builds),
/// in every build, beside the C compiler and the sanitizer of the build, and the module's
/// names header (`stdNames`): compiled once per machine for each, so `-O0` would buy nothing
/// but slower hashes and signatures in every test; `probes` for HACL*'s variable-length
/// arrays; hidden, so a shared library of a module exports its `c.h`'s functions alone, which
/// the names header makes visible; a section for each function and variable, so a program's
/// link drops those it never reaches as with HACL*'s unused hash helpers; `floats`, as every
/// build's C;
/// `no_errno`, so musl's `__builtin_sqrt` (`std/math/musl/libm.h`) is one instruction, never a
/// call of the C library's `sqrt` for a negative `x`: `std::math`'s C calls nothing outside it.
pub const std_c = [_][]const u8{ "-O2", probes, floats, no_tail_calls, no_errno, "-fvisibility=hidden", "-ffunction-sections", "-fdata-sections" };

/// The flag that puts the names header of `std`'s module `module` (its directory under
/// `std/`, `crypto`) first in each of its sources, C and assembly: `<id>_names.h`, `<id>` the
/// module's path with `_` for `/`, in that directory, which is on the include path of each
/// source of the module, so one name finds it where every module's directory is
/// (`tools/std_c_names.py` writes the headers). It renames each name the module's C defines
/// outside `kova_<id>_*`, its `c.h`'s functions, into `kova__<id>_*`, and gives `c.h`'s
/// functions default visibility. `--include=`, not `-include` and a word of its own, which
/// Zig's build reads as a path from where it runs; GCC and Clang take either.
pub fn stdNames(a: std.mem.Allocator, module: []const u8) ![]const u8 {
    const id = try a.dupe(u8, module);
    std.mem.replaceScalar(u8, id, '/', '_');
    return std.fmt.allocPrint(a, "--include={s}_names.h", .{id});
}

/// Side files and runtime support use GNU C11. Package sources use the
/// C compiler's default language version.
pub const standard = "-std=gnu11";

/// Runtime and std math do not use `errno`.
pub const no_errno = "-fno-math-errno";

/// Internal runtime vector types are not part of the public C ABI.
pub const no_psabi = "-Wno-psabi";

/// A program for macOS: arm64, and the deployment target (`target.macos_min`), which a Mac's
/// Clang otherwise takes from the running macOS.
pub const macos = [_][]const u8{ "-arch", "arm64", "-mmacosx-version-min=" ++ @import("target.zig").macos_min };

/// A program for another Linux than the host's, through Clang: the target `<arch>-linux-musl`,
/// and the headers of the bundle at `sysroot`, its C library's then `includes`, never the
/// host's (`driver/native_build.zig`, `Cross`).
pub fn cross(a: std.mem.Allocator, arch: []const u8, sysroot: []const u8, includes: []const []const u8) ![]const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    try flags.appendSlice(a, &.{ try std.fmt.allocPrint(a, "--target={s}-linux-musl", .{arch}), try std.fmt.allocPrint(a, "--sysroot={s}", .{sysroot}), "-nostdlibinc" });
    for (includes) |dir| try flags.appendSlice(a, &.{ "-isystem", dir });
    return flags.items;
}

/// What a native build compiles its C for and how. Its methods make each compile's flags,
/// for the build and for the object cache's test of them (`objects.zig`, `probeable`), so
/// every flag a build passes is one that test checks: a flag the cache refuses compiles
/// every source again in each build.
pub const Build = struct {
    /// The C compiler's words, as `$CC` gives them.
    cc: []const []const u8,
    /// The target's flags after them: none for the host's Linux, `macos`, or `cross`'s.
    target: []const []const u8 = &.{},
    release: bool,
    sanitizer: Sanitizer = .none,
    /// A shared library's: its package C and side files hidden.
    library: bool = false,
    /// The runtime's: on the checking heap from its first allocation; using the bundled
    /// allocation family; passing Kova's callbacks a trace frame; free to select epoll.
    checked_heap: bool = false,
    bundled_heap: bool = false,
    traced: bool = false,
    io_auto: bool = false,

    /// The words every compile and the link start with: the compiler, the target, the
    /// mode, `objects` and the sanitizer.
    pub fn link(b: Build, a: std.mem.Allocator) ![][]const u8 {
        return std.mem.concat(a, []const u8, &.{ b.cc, b.target, if (b.release) &release else &unoptimized, &objects, b.sanitizer.flags() });
    }

    /// A package's C sources: `link`'s, hidden in a library, which spares calls between
    /// them the indirection a symbol another object may replace takes.
    pub fn sources(b: Build, a: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(a, []const u8, &.{ try b.link(a), b.hidden() });
    }

    /// The side files of `c.h`s: `link`'s, in GNU C11, hidden in a library.
    pub fn sides(b: Build, a: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(a, []const u8, &.{ try b.link(a), &support, b.hidden() });
    }

    /// The runtime, where a build compiles it (under a sanitizer, or for another Linux; else the
    /// install carries it, built by `build.zig` with these flags but the compiler's): hidden
    /// always, so a library exports its `c.h`'s functions alone. The heap's mode is set in the
    /// runtime's own unit, not by a start-up hook of the executable.
    pub fn runtime(b: Build, a: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(a, []const u8, &.{
            try b.link(a),                                                  &support,
            if (b.checked_heap) &.{"-DKOVA_LINK_CHECKED_HEAP=1"} else &.{}, &.{"-fvisibility=hidden"},
            if (b.bundled_heap) &.{"-DKOVA_BUNDLED_HEAP=1"} else &.{},      if (b.traced) &.{"-DKOVA_TRACE=1"} else &.{},
            if (b.library) &.{"-DKOVA_LIBRARY=1"} else &.{},                if (b.io_auto) &.{"-DKOVA_INTERNAL_IO_AUTO=1"} else &.{},
        });
    }

    /// `std`'s C (`std_c.zig`): `std_c`, whatever the mode, with the target's flags and the
    /// sanitizer; position-independent, never the C compiler's default, which differs by
    /// distribution, so it links into a position-independent executable on every host:
    /// `-fPIC` in a library, else `executable`. Each source adds its module's include path and
    /// names header (`stdNames`).
    pub fn stdC(b: Build, a: std.mem.Allocator) ![]const []const u8 {
        return std.mem.concat(a, []const u8, &.{ b.cc, &std_c, b.target, b.sanitizer.flags(), &.{ "-pthread", if (b.library) "-fPIC" else executable } });
    }

    fn hidden(b: Build) []const []const u8 {
        return if (b.library) &.{"-fvisibility=hidden"} else &.{};
    }
};

/// The language and warnings of kova's own C, side files and runtime.
const support = [_][]const u8{ standard, no_errno, no_psabi };

/// Link libm where the C runtime or package uses it.
pub const libm = [_][]const u8{ "-Wl,--as-needed", "-lm", "-Wl,--no-as-needed" };

/// Sanitizer selected for C compilation, native code and the system link. AddressSanitizer and ThreadSanitizer exclude each
/// other: one program can't hold both.
pub const Sanitizer = enum {
    none,
    /// `--sanitize`: AddressSanitizer, LeakSanitizer with it, and UndefinedBehaviorSanitizer,
    /// whose first report ends the program (`-fno-sanitize-recover`), so it fails the test
    /// or the run: C support code that relies on undefined behavior, such as signed overflow,
    /// a misaligned read or a null pointer given to `memcpy`, has a bug an optimiser may
    /// act on.
    address,
    /// `--sanitize=thread`: ThreadSanitizer, built with `clang`.
    thread,

    pub fn flags(s: Sanitizer) []const []const u8 {
        return switch (s) {
            .none => &.{},
            .address => &sanitize_address,
            .thread => &sanitize_thread,
        };
    }
};

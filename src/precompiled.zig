//! Target support and install paths for the hosted libraries and static link inputs.
//! Find the shared objects (ELF on Linux, Mach-O `.dylib`s on macOS) under `kova-runtime/`
//! next to the actual kova executable,
//! not relative to cwd or argv[0]. `Runtime.path` takes that executable's directory.
//! Use one runtime mode per process, loaded for its lifetime: C ABI `kova_panic`
//! (reason and source location are NUL-terminated strings, does not return),
//! `kova_alloc`, `kova_start`, `kova_os_*`, etc. from the marked runtime headers.
//! Do not unload after startup installs signal handlers. Generated code binds
//! only the runtime's functions (`platform/runtime.zig`), never its data or
//! thread-local storage.
//! These objects link the host's C library (glibc; `libSystem`) and are for in-memory
//! execution, not the pure ELF link. `stdPath` finds an object by its std module path;
//! a module exports the `kova_<module>_*` functions in its `c.h`.

const std = @import("std");

/// Whether `kova` built for `target` loads programs in memory beside these shared objects:
/// on x86-64 and arm64 Linux with GNU's C library.
pub fn supported(target: std.Target) bool {
    return target.os.tag == .linux and onArch(target) and target.abi == .gnu;
}

fn onArch(target: std.Target) bool {
    return target.cpu.arch == .x86_64 or target.cpu.arch == .aarch64;
}

pub const IoBackend = enum(u8) { auto, threads };

pub const Runtime = enum {
    dev,
    release,

    pub fn name(object: Runtime, backend: IoBackend) []const u8 {
        return switch (object) {
            inline else => |mode| switch (backend) {
                .auto => "kova-runtime-" ++ @tagName(mode),
                .threads => "kova-runtime-" ++ @tagName(mode) ++ "-threads",
            },
        };
    }

    pub fn staticInput(object: Runtime, backend: IoBackend) Static {
        return switch (object) {
            .dev => if (backend == .auto) .runtime_dev else .runtime_dev_threads,
            .release => if (backend == .auto) .runtime_release else .runtime_release_threads,
        };
    }

    /// The shared runtime of a `kova` for `os`, under its `bin`. Linux keeps a
    /// separate runtime for the checking heap so its backing allocations stay on libc.
    pub fn path(object: Runtime, gpa: std.mem.Allocator, bin_dir: []const u8, backend: IoBackend, os: Os, checked_heap: bool) ![]const u8 {
        const suffix = if (os == .linux and checked_heap) Variant.checked_heap.suffix() else "";
        const installed = try std.fmt.allocPrint(gpa, "kova-runtime/lib{s}{s}.{s}", .{ object.name(backend), suffix, sharedSuffix(os) });
        if (bin_dir.len == 0) return installed;
        defer gpa.free(installed);
        return std.fs.path.join(gpa, &.{ bin_dir, installed });
    }
};

const Os = @import("target.zig").Os;

/// Sort after all the inputs so the release archive installs the index last.
pub fn runtimeIndex(a: std.mem.Allocator, target: @import("target.zig").Target, mode: Runtime, backend: IoBackend) ![]const u8 {
    const mac = target.os == .macos;
    const archive = if (mac) darwin.runtime(mode, .program) else mode.staticInput(backend).installed(target.arch);
    return std.fmt.allocPrint(a, "{s}/runtime-{s}{s}.idx", .{ std.fs.path.dirname(archive).?, @tagName(mode), if (!mac and backend == .threads) "-threads" else "" });
}

/// The file name suffix of a shared library on `os`: `so`, or `dylib` on macOS.
pub fn sharedSuffix(os: Os) []const u8 {
    return if (os == .macos) "dylib" else "so";
}

/// `module` is a path under std, e.g. `crypto`.
pub fn stdPath(gpa: std.mem.Allocator, bin_dir: []const u8, module: []const u8, os: Os) ![]const u8 {
    const rel = try std.fmt.allocPrint(gpa, "kova-runtime/std/{s}.{s}", .{ module, sharedSuffix(os) });
    if (bin_dir.len == 0) return rel;
    defer gpa.free(rel);
    return std.fs.path.join(gpa, &.{ bin_dir, rel });
}

/// The architectures whose written static Linux executables an install links: one bundle
/// each, `kova-runtime/<arch>-linux-musl/`.
pub const Arch = @import("target.zig").Arch;

/// Relocatable inputs for static Linux executables, never loaded into the host.
/// A pure executable links the runtime and std C archives. A cross system link
/// compiles those objects itself and uses the same start file and support archives.
pub const Static = enum {
    runtime_dev,
    runtime_release,
    runtime_dev_threads,
    runtime_release_threads,
    std_c,
    heap,
    libc,
    crt1,
    zigc,
    compiler_rt,
    musl_copyright,
    zig_license,
    heap_license,

    pub fn supportArchives(checked_heap: bool) []const Static {
        // The whole-family override must be discovered before the libc helpers.
        // The checking heap keeps its original Zig backing allocator.
        const archives = &[_]Static{ .heap, .libc, .zigc, .compiler_rt };
        return if (checked_heap) archives[1..] else archives;
    }

    pub fn supported(target: std.Target) bool {
        return target.os.tag == .linux and onArch(target) and (target.abi == .gnu or target.abi == .musl);
    }

    pub fn file(input: Static) []const u8 {
        return switch (input) {
            .runtime_dev => "lib" ++ (comptime Runtime.dev.name(.auto)) ++ ".a",
            .runtime_release => "lib" ++ (comptime Runtime.release.name(.auto)) ++ ".a",
            .runtime_dev_threads => "lib" ++ (comptime Runtime.dev.name(.threads)) ++ ".a",
            .runtime_release_threads => "lib" ++ (comptime Runtime.release.name(.threads)) ++ ".a",
            .std_c => "libkova-std.a",
            .heap => "libkova-heap.a",
            .libc => "libc.a",
            .crt1 => "crt1.o",
            .zigc => "libzigc.a",
            .compiler_rt => "libcompiler_rt.a",
            .musl_copyright => "COPYRIGHT",
            .zig_license => "Zig-LICENSE",
            .heap_license => "mimalloc-LICENSE",
        };
    }

    /// `kova-runtime/aarch64-linux-musl/libc.a`: under the install's `bin`.
    pub fn installed(input: Static, arch: Arch) []const u8 {
        return switch (arch) {
            inline else => |a| switch (input) {
                inline else => |tag| comptime "kova-runtime/" ++ a.triple() ++ "-linux-musl/" ++ tag.file(),
            },
        };
    }

    pub fn path(input: Static, gpa: std.mem.Allocator, bin_dir: []const u8, arch: Arch) ![]const u8 {
        return std.fs.path.join(gpa, &.{ bin_dir, input.installed(arch) });
    }
};

/// Whether a `kova` for `host` carries the inputs of the executables its linker writes for
/// `os`: an x86-64 or arm64 Linux install and an arm64 macOS one each carry Linux's bundles
/// and macOS's archives.
pub fn writes(host: std.Target, os: Os) bool {
    const mac = host.os.tag == .macos and host.cpu.arch == .aarch64;
    return (mac or Static.supported(host)) and (os == .linux or os == .macos);
}

/// What a runtime a system link takes is built for: a program, a program under the checking
/// heap, on from its first allocation (`KOVA_LINK_CHECKED_HEAP`), or a C library, with no
/// start-up and no traced frames, in either mode (`KOVA_LIBRARY`), on threads.
pub const Variant = enum {
    program,
    checked_heap,
    library,

    /// Its file's suffix after the mode's name.
    pub fn suffix(v: Variant) []const u8 {
        return switch (v) {
            .program => "",
            .checked_heap => "-checked",
            .library => "-library",
        };
    }
};

/// The runtime objects a system link for the host's Linux takes, under the install's `bin`, in
/// `kova-runtime/<arch>-linux-gnu/`, built by Zig for the oldest glibc the hosted shared
/// objects support, position-independent, so the host's C compiler compiles no runtime: each
/// mode, I/O backend and `Variant` (a library's on threads alone), the `kova` architecture's
/// alone, as another Linux takes the bundle's musl. The program and library objects
/// include the private heap; the checking-heap objects keep the C allocator.
pub const gnu = struct {
    /// `kova-runtime/x86_64-linux-gnu/kova-runtime-dev.o`, with the checking heap
    /// `kova-runtime-dev-checked.o`, for a library `kova-runtime-dev-threads-library.o`.
    pub fn runtime(arch: Arch, mode: Runtime, backend: IoBackend, variant: Variant) []const u8 {
        std.debug.assert(variant != .library or backend == .threads);
        return switch (arch) {
            inline else => |a| switch (mode) {
                inline else => |m| switch (backend) {
                    inline else => |io| switch (variant) {
                        inline else => |v| comptime "kova-runtime/" ++ a.triple() ++ "-linux-gnu/" ++ m.name(io) ++ v.suffix() ++ ".o",
                    },
                },
            },
        };
    }
};

/// The archives a program for macOS links, under the install's `bin`, built for the oldest macOS
/// Kova supports (`target.macos_min`) beside `libSystem` (no heap, C library or start file of the bundle's): the thread
/// backend's runtime of each mode and `std`'s C, which Kova's linker links into a pure
/// program, on any host; and on a Mac, each runtime also built with the checking heap on from
/// its first allocation, which Apple's linker links into a program with C, and built for a C
/// library, which a library `kova build` writes there joins.
pub const darwin = struct {
    const dir = "kova-runtime/aarch64-macos/";

    /// `kova-runtime/aarch64-macos/libkova-runtime-dev-threads.a`, with the checking heap
    /// `libkova-runtime-dev-threads-checked.a`, for a library `…-library.a`.
    pub fn runtime(mode: Runtime, variant: Variant) []const u8 {
        return switch (mode) {
            inline else => |m| switch (variant) {
                inline else => |v| comptime dir ++ "lib" ++ m.name(.threads) ++ v.suffix() ++ ".a",
            },
        };
    }

    pub const std_c = dir ++ Static.std_c.file();
};

/// The C headers of Linux on `arch` as the bundle sees them, under the install's `bin`, in
/// the order Zig searches them: musl's of the architecture, musl's every architecture shares,
/// Linux's own of the architecture, then Linux's every architecture shares. Each is the copy of
/// Zig's `lib/libc/include/` directory of its last name, installed once in
/// `kova-runtime/include/`, shared by the architectures that use it.
pub fn linuxIncludes(arch: Arch) [4][]const u8 {
    return switch (arch) {
        inline else => |a| comptime .{
            "kova-runtime/include/" ++ a.triple() ++ "-linux-musl",
            "kova-runtime/include/generic-musl",
            "kova-runtime/include/" ++ (if (a == .x86_64) "x86" else a.triple()) ++ "-linux-any",
            "kova-runtime/include/any-linux-any",
        },
    };
}

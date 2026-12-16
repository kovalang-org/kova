//! What a native image is built for: a `Target` and the C library it links. The file
//! writer and its binding policy, and relocation encoding, all independent of the
//! compiler's host. It neither maps executable memory nor
//! launches a process.
const std = @import("std");
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const binding = @import("static_bind.zig");
const symbols = @import("../image/symbols.zig");
const T = @import("../target.zig");
const Allocator = std.mem.Allocator;

pub const Machine = struct {
    target: T.Target,
    libc: T.Libc,

    /// Loaded in memory or linked by the system's C compiler, beside GNU's C library.
    pub const x86_64_linux_gnu: Machine = .{ .target = .x86_64_linux, .libc = .gnu };
    pub const arm64_linux_gnu: Machine = .{ .target = .arm64_linux, .libc = .gnu };
    /// A written static executable with musl.
    pub const x86_64_linux_musl: Machine = .{ .target = .x86_64_linux, .libc = .musl };
    pub const arm64_linux_musl: Machine = .{ .target = .arm64_linux, .libc = .musl };
    /// Beside `libSystem`, which `dyld` loads: loaded in memory, written by Kova's linker or
    /// linked by Apple's.
    pub const arm64_macos_system: Machine = .{ .target = .arm64_macos, .libc = .system };

    pub fn eql(a: Machine, b: Machine) bool {
        return a.target.eql(b.target) and a.libc == b.libc;
    }

    /// The machine of an image beside GNU's C library for `target`, null where none is built.
    pub fn gnu(target: T.Target) ?Machine {
        if (target.eql(.arm64_linux)) return .arm64_linux_gnu;
        return if (target.eql(.x86_64_linux)) .x86_64_linux_gnu else null;
    }

    /// The machine of an image beside the host's own C library, loaded in `kova`'s process or
    /// linked by the system's C compiler, for `t`: null unless `t` is the host and the host's
    /// C library is GNU's.
    pub fn hostGnu(t: T.Target) ?Machine {
        const host = @import("../host/target.zig");
        if (host.libc != .gnu or !host.target.eql(t)) return null;
        return .gnu(t);
    }

    /// The machine of an image beside the OS's own C library, which only its linker links,
    /// for `target`: macOS's. Null for an OS with another route.
    pub fn system(target: T.Target) ?Machine {
        return if (target.eql(.arm64_macos)) .arm64_macos_system else null;
    }

    /// The machine of an executable Kova's linker writes for `target`, given whether the
    /// install carries its inputs; null where none is built: static with musl on Linux,
    /// beside `libSystem` on macOS.
    pub fn written(target: T.Target, inputs: bool) ?Machine {
        if (!inputs) return null;
        if (target.eql(.arm64_linux)) return .arm64_linux_musl;
        if (target.eql(.arm64_macos)) return .arm64_macos_system;
        return if (target.eql(.x86_64_linux)) .x86_64_linux_musl else null;
    }

    /// `x86_64_linux_gnu`: as the backend report writes it.
    pub fn jsonStringify(m: Machine, w: anytype) !void {
        try w.print("\"{t}_{t}_{t}\"", .{ m.target.arch, m.target.os, m.libc });
    }

    pub fn fileWriter(t: Machine) FileWriter {
        return switch (t.target.objectFormat()) {
            .elf => @import("elf.zig").write,
            .macho => @import("macho.zig").write,
            .coff => unreachable,
        };
    }

    /// How the file writer lays out the image: its segments, and whether a name no input
    /// defines is imported.
    pub fn fileFormat(t: Machine) @import("static_layout.zig").Format {
        return switch (t.target.objectFormat()) {
            .elf => @import("elf.zig").format,
            .macho => @import("macho.zig").format,
            .coff => unreachable,
        };
    }

    pub fn filePolicy(t: Machine) FilePolicy {
        return switch (t.libc) {
            .gnu => .{},
            .system => .{
                .gc = true,
                .static_tls = true,
                .binding = .{
                    .qualify = staticName,
                    .synthetic = &macho_synthetic,
                    .importable = systemName,
                },
            },
            .musl => .{
                .gc = true,
                .static_tls = true,
                .binding = .{
                    .qualify = staticName,
                    .synthetic = &musl_synthetic,
                },
            },
        };
    }

    /// Whether `libSystem` may define a name the image doesn't: a C name, but not one of
    /// the runtime's or `std`'s, which are always the image's own.
    fn systemName(name: image.Name) bool {
        return std.mem.eql(u8, name.scope, "C") and !std.mem.startsWith(u8, name.spelling, "kova_");
    }

    fn staticName(name: image.Name) image.Name {
        // Bind the hosted spellings to static C definitions, not to a DSO.
        return if (std.mem.eql(u8, name.scope, "runtime") or std.mem.startsWith(u8, name.scope, symbols.std_c_prefix)) name.inScope("C") else name;
    }

    /// The fixup that stores a symbol's absolute address in a pointer-sized slot.
    pub fn pointerFixup(t: Machine) image.Kind {
        return switch (t.target.arch) {
            .x86_64 => @import("x86_64/relocate.zig").Kind.abs64.tag(),
            .arm64 => @import("arm64/relocate.zig").Kind.abs64.tag(),
        };
    }

    /// How an image loaded in memory is relocated: arm64 reaches the runtime's shared
    /// objects through trampolines, as a branch spans only ±128 MiB.
    pub fn relocator(t: Machine) image.Relocator {
        return switch (t.target.arch) {
            .x86_64 => .{ .apply = @import("x86_64/relocate.zig").apply },
            .arm64 => .{ .apply = @import("arm64/relocate.zig").apply, .trampoline = @import("arm64/relocate.zig").trampoline },
        };
    }
};

const musl_synthetic = [_]binding.Policy.Synthetic{
    // musl crt1's weak _DYNAMIC tests for zero in a static image.
    .{ .name = input.cName("_DYNAMIC"), .value = .{ .absolute = 0 } },
    arrayBoundary("__init_array_start", .init_start),
    arrayBoundary("__init_array_end", .init_end),
    arrayBoundary("__fini_array_start", .fini_start),
    arrayBoundary("__fini_array_end", .fini_end),
    // The development PC table's rows (`runtime/core/trace.h`), as the system linker
    // bounds an output section named as a C identifier.
    arrayBoundary("__start_kova_pc", .pc_start),
    arrayBoundary("__stop_kova_pc", .pc_end),
};

const macho_synthetic = [_]binding.Policy.Synthetic{
    // The development PC table's rows, as Apple's linker bounds a section (`os/darwin/system.h`).
    .{ .name = .init("Mach-O", "section$start$__TEXT$__kova_pc"), .value = .{ .synthetic = @fromBackingInt(@backingInt(Boundary.pc_start)) } },
    .{ .name = .init("Mach-O", "section$end$__TEXT$__kova_pc"), .value = .{ .synthetic = @fromBackingInt(@backingInt(Boundary.pc_end)) } },
    // The image's own header, as Apple's linker defines it: what `__cxa_atexit` is handed
    // for a C++ static's destructor (mimalloc's, in the runtime). `libSystem` has none.
    arrayBoundary("__dso_handle", .header),
};

/// What a synthetic symbol a file policy defines stands for: where the init and fini arrays
/// and the PC table's rows start and end, and the file's headers, at the start of its first
/// segment.
pub const Boundary = enum(u8) { init_start, init_end, fini_start, fini_end, pc_start, pc_end, header };

fn arrayBoundary(name: [:0]const u8, id: Boundary) binding.Policy.Synthetic {
    return .{ .name = input.cName(name), .value = .{ .synthetic = @fromBackingInt(@intCast(@backingInt(id))) } };
}

pub const FilePolicy = struct {
    binding: binding.Policy = .{},
    gc: bool = false,
    static_tls: bool = false,
};

/// A target key travels with the image's machine bytes and kind tags. The
/// image schema itself has no target- or file-format-specific fields.
pub const Program = struct {
    target: Machine,
    image: image.Image,
};

/// File inputs are separate from hosted publication; direct objects follow
/// the generated fragments and precede any extracted archive members.
pub const FileProgram = struct {
    target: Machine,
    image: image.Image,
    objects: []const input.Object = &.{},
    archives: []const input.Archive = &.{},
    symbols: bool = false,
    /// The program's name, which a signature that names one holds (Mach-O's).
    identifier: []const u8 = "a.out",
};

/// The writer lays out and binds the relocatable input independently of the
/// hosted loader. The caller owns the stream and file permissions. A link
/// issue borrows the input's name and leaves the stream untouched.
pub const FileWriter = *const fn (Allocator, FileProgram, *std.Io.Writer) FileError!?LinkIssue;
pub const FileError = input.ReadError || std.Io.Writer.Error || error{ InvalidImage, UnsupportedFixup, UnsupportedStorage };
pub const LinkIssue = input.LinkIssue;

test "a machine for each target kova builds" {
    try std.testing.expect(Machine.gnu(.x86_64_linux).?.eql(.x86_64_linux_gnu));
    try std.testing.expect(Machine.written(.x86_64_linux, true).?.eql(.x86_64_linux_musl));
    try std.testing.expectEqual(null, Machine.written(.x86_64_linux, false));
    try std.testing.expect(Machine.gnu(.arm64_linux).?.eql(.arm64_linux_gnu));
    try std.testing.expect(Machine.written(.arm64_linux, true).?.eql(.arm64_linux_musl));
    try std.testing.expectEqual(null, Machine.written(.arm64_linux, false));
    try std.testing.expect(Machine.system(.arm64_macos).?.eql(.arm64_macos_system));
    try std.testing.expect(Machine.written(.arm64_macos, true).?.eql(.arm64_macos_system));
    for (T.Target.all) |t| if (!t.codegen()) {
        try std.testing.expectEqual(null, Machine.gnu(t));
        try std.testing.expectEqual(null, Machine.written(t, true));
        try std.testing.expectEqual(null, Machine.system(t));
    };
}

test {
    _ = @import("elf.zig");
    _ = @import("../image/elf_names.zig");
    _ = @import("elf_object.zig");
    _ = @import("macho_relocatable.zig");
    _ = @import("macho_object.zig");
    _ = @import("macho.zig");
    _ = @import("static_layout.zig");
    _ = @import("merge_strings.zig");
    _ = @import("static_bind.zig");
    _ = @import("static_closure.zig");
    _ = @import("ar.zig");
    _ = @import("../image/wire.zig");
    _ = @import("report.zig");
    _ = @import("x86_64/encode.zig");
    _ = @import("x86_64/sysv.zig");
    _ = @import("x86_64/relocate.zig");
    _ = @import("arm64/encode.zig");
    _ = @import("arm64/relocate.zig");
}

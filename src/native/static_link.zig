//! The installed inputs of an executable Kova's linker writes: on Linux the private static
//! musl bundle, on macOS the runtime's and `std`'s archives, which `libSystem` completes.
//! Locate the pinned files through the install contract; never search the environment for
//! libc or a host toolchain.
const std = @import("std");
const files = @import("../host/files.zig");
const on_linux = @import("../host/target.zig").linux;
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const target = @import("machine.zig");
const object = @import("elf_object.zig");
const archive = @import("ar.zig");
const precompiled = @import("../precompiled.zig");
const Allocator = std.mem.Allocator;

pub const Storage = enum { copy, prefer_mapped };
const limit = 64 * 1024 * 1024;
const Mapping = files.Mapping;
const max_inputs = 3 + precompiled.Static.supportArchives(false).len;

/// The installed files a written executable for `machine` links, under the install's `bin`:
/// on Linux musl's start file first, then the archives in binding order.
pub fn inputs(machine: target.Machine, mode: precompiled.Runtime, backend: precompiled.IoBackend, checked_heap: bool) Inputs {
    var list: Inputs = .{};
    if (machine.target.os == .macos) {
        // The thread backend's runtime, the only one; under the checking heap too, which
        // the entry starts.
        list.append(precompiled.darwin.runtime(mode, .program));
        list.append(precompiled.darwin.std_c);
        return list;
    }
    std.debug.assert(machine.libc == .musl);
    const arch = machine.target.arch;
    list.append(precompiled.Static.crt1.installed(arch));
    list.append(mode.staticInput(backend).installed(arch));
    list.append(precompiled.Static.std_c.installed(arch));
    for (precompiled.Static.supportArchives(checked_heap)) |file| list.append(file.installed(arch));
    return list;
}

pub const Inputs = struct {
    buffer: [max_inputs][]const u8 = undefined,
    len: usize = 0,

    fn append(list: *Inputs, path: []const u8) void {
        list.buffer[list.len] = path;
        list.len += 1;
    }

    pub fn slice(list: *const Inputs) []const []const u8 {
        return list.buffer[0..list.len];
    }
};

/// All parsed objects and archives borrow input bytes. Copied bytes and parsed
/// data belong to the link arena; mapped bytes are owned by this bundle.
pub const Bundle = struct {
    machine: target.Machine,
    /// musl's start file, whose `_start` is the entry; none on macOS, whose entry is the
    /// generated C `main` that `dyld` calls.
    crt: []const input.Object,
    archives: []const input.Archive,

    mappings: [max_inputs]Mapping = undefined,
    mapped: usize = 0,

    pub fn deinit(b: *Bundle) void {
        if (on_linux) for (b.mappings[0..b.mapped]) |mapping| files.unmap(mapping);
        b.mapped = 0;
    }

    pub fn load(a: Allocator, io: std.Io, bin_dir: []const u8, machine: target.Machine, mode: precompiled.Runtime, backend: precompiled.IoBackend, checked_heap: bool, storage: Storage) !Bundle {
        var b: Bundle = .{ .machine = machine, .crt = &.{}, .archives = &.{} };
        errdefer b.deinit();
        const list = inputs(machine, mode, backend, checked_heap);
        var paths = list.slice();
        if (machine.target.os != .macos) {
            const crt = try a.alloc(input.Object, 1);
            crt[0] = try object.read(a, try b.bytes(a, io, bin_dir, paths[0], storage));
            if (start(crt[0]) == null) return error.InvalidObject;
            b.crt = crt;
            paths = paths[1..];
        }
        const archives = try a.alloc(input.Archive, paths.len);
        for (archives, paths) |*lib, path| lib.* = try archive.open(a, try b.bytes(a, io, bin_dir, path, storage));
        b.archives = archives;
        return b;
    }

    /// The bytes of `installed`, a path under `bin_dir`.
    fn bytes(b: *Bundle, a: Allocator, io: std.Io, bin_dir: []const u8, installed: []const u8, storage: Storage) ![]const u8 {
        const path = try std.fs.path.join(a, &.{ bin_dir, installed });
        defer a.free(path);
        const cwd = std.Io.Dir.cwd();
        if (!on_linux or storage == .copy) return cwd.readFileAlloc(io, path, a, .limited(limit));

        const handle = try cwd.openFile(io, path, .{});
        defer handle.close(io);
        if (try files.mapImmutable(handle, limit)) |mapping| {
            b.mappings[b.mapped] = mapping;
            b.mapped += 1;
            return mapping;
        }
        var reader = handle.reader(io, &.{});
        // Match Dir.readFileAlloc: reject files at the limit as well as over it.
        return reader.interface.allocRemainingAlignedSentinel(a, .limited(limit), .of(u8), null) catch |err| switch (err) {
            error.ReadFailed => reader.err.?,
            else => |e| e,
        };
    }
};

/// The program of `generated` linked with `objects`, musl's start file first on Linux, then
/// `archives`' members as it needs them.
pub fn program(machine: target.Machine, generated: []const image.Fragment, objects: []const input.Object, archives: []const input.Archive) error{InvalidImage}!target.FileProgram {
    const entry: image.Ref = if (machine.target.os == .macos) try main(generated) else .{
        .fragment = generated.len,
        .symbol = if (objects.len == 0) return error.InvalidImage else start(objects[0]) orelse return error.InvalidImage,
    };
    return .{ .target = machine, .image = .{ .fragments = generated, .entry = entry }, .objects = objects, .archives = archives };
}

/// musl's `_start`, in its start file.
pub fn start(crt: input.Object) ?usize {
    for (crt.fragment.symbols, 0..) |symbol, i| {
        if (symbol.linkage == .global and std.mem.eql(u8, symbol.linkage.global.name.spelling, "_start")) return i;
    }
    return null;
}

/// The generated C `main`.
fn main(generated: []const image.Fragment) error{InvalidImage}!image.Ref {
    for (generated, 0..) |f, fi| for (f.symbols, 0..) |sym, si| switch (sym.linkage) {
        .global, .exported => |d| if (std.mem.eql(u8, d.name.scope, "C") and std.mem.eql(u8, d.name.spelling, "main"))
            return .{ .fragment = fi, .symbol = si },
        else => {},
    };
    return error.InvalidImage;
}

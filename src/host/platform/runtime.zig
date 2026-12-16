//! Hosted resolver, beside GNU's C library on Linux or `libSystem` on macOS. Only this
//! consumer knows the shared library's install path or dlopen/dlsym. Nothing called in the
//! compiler starts runtime state.
const std = @import("std");
const wire = @import("../../native/wire.zig");
const std_modules = @import("../../std_c_slots.zig").modules;
const precompiled = @import("../../precompiled.zig");
const names = @import("../../native/symbols.zig");
const image = @import("../../native/image.zig");
const Allocator = std.mem.Allocator;

const Runtime = @This();
handle: *anyopaque,
mode: precompiled.Runtime,
uses_hash: bool = false,
/// The executable segments (start, size) of the objects imports have bound to: all of
/// an object's or none, the table starting over when the next object's don't fit.
code: [32][2]usize = undefined,
code_len: usize = 0,
std_support: ?struct { a: Allocator, bin: []const u8, handles: [std_modules.len]?*anyopaque = @splat(null) } = null,

pub fn openPath(path: [:0]const u8, mode: precompiled.Runtime) !Runtime {
    return .{ .mode = mode, .handle = std.c.dlopen(path, .{ .NOW = true }) orelse return error.NativeRuntimeMissing };
}

pub fn close(rt: Runtime) void {
    _ = std.c.dlclose(rt.handle);
}

pub fn resolver(rt: *Runtime) image.Resolver {
    return .{ .context = rt, .lookup = resolve };
}

/// Generated code imports functions, and one word of data, the hash seed it reads: an import
/// binds to code of the runtime or a module of `std`'s C, never to other data or thread-local
/// storage. An image that hashes has the seed set before its entry runs.
fn resolve(context: ?*anyopaque, name: image.Name, storage: image.Storage) image.Error!image.Binding {
    const rt: *Runtime = @ptrCast(@alignCast(context.?));
    if (storage != .ordinary) return error.Unsupported;
    const handle = if (std.mem.startsWith(u8, name.scope, names.std_c_prefix))
        try rt.stdHandle(name.scope[names.std_c_prefix.len..])
    else if (std.mem.eql(u8, name.scope, "runtime")) rt.handle else return error.Unsupported;
    const seed = handle == rt.handle and std.mem.eql(u8, name.spelling, names.hash_seed.spelling);
    if (seed or handle == rt.handle and (std.mem.eql(u8, name.spelling, "kova_os_hash_seed") or
        std.mem.eql(u8, name.spelling, "kova_os_hash_bytes"))) rt.uses_hash = true;
    const address = @intFromPtr(std.c.dlsym(handle, name.spelling) orelse return error.Unsupported);
    if (!seed and !try rt.inCode(address)) return error.Unsupported;
    return .{ .ordinary = address };
}

const macos = @import("builtin").os.tag == .macos;

/// Whether `address` is in an executable segment of a loaded object.
fn inCode(rt: *Runtime, address: usize) image.Error!bool {
    for (rt.code[0..rt.code_len]) |r| if (address -% r[0] < r[1]) return true;
    return if (macos) rt.machoCode(address) else rt.elfCode(address);
}

/// Makes room for an object's `count` executable segments, starting the table over when
/// they don't fit beside those known; false when they never fit, so none is remembered.
fn room(rt: *Runtime, count: usize) bool {
    if (count > rt.code.len) return false;
    if (rt.code.len - rt.code_len < count) rt.code_len = 0;
    return true;
}

fn addCode(rt: *Runtime, start: usize, size: usize) void {
    rt.code[rt.code_len] = .{ start, size };
    rt.code_len += 1;
}

/// Whether `address` is in an executable segment of a loaded ELF object, whose executable
/// segments are then remembered. The loader's list of objects gives each one's segments,
/// so nothing searches a symbol table, as `dladdr` does for the nearest symbol.
fn elfCode(rt: *Runtime, address: usize) bool {
    const Search = struct {
        rt: *Runtime,
        address: usize,

        fn each(info: *std.c.dl_phdr_info, _: usize, data: ?*anyopaque) callconv(.c) c_int {
            const search: *@This() = @ptrCast(@alignCast(data.?));
            const phdrs = info.phdr[0..info.phnum];
            var count: usize = 0;
            var holds = false;
            for (phdrs) |ph| {
                if (ph.type != .LOAD or !ph.flags.X) continue;
                count += 1;
                holds = holds or search.address -% (info.addr +% ph.vaddr) < ph.memsz;
            }
            if (!holds) return 0;
            if (search.rt.room(count)) for (phdrs) |ph| if (ph.type == .LOAD and ph.flags.X) search.rt.addCode(info.addr +% ph.vaddr, ph.memsz);
            return 1;
        }
    };
    var search: Search = .{ .rt = rt, .address = address };
    // The last call's result: 1 once an object holds the address, else 0.
    return std.c.dl_iterate_phdr(Search.each, &search) != 0;
}

/// Whether `address` is in an executable segment of the Mach-O image that holds it, whose
/// executable segments are then remembered. The image's header, which `dladdr` finds, is at
/// the start of `__TEXT`, which gives the slide from its addresses (an image of the shared
/// cache included).
fn machoCode(rt: *Runtime, address: usize) image.Error!bool {
    var info: std.c.dl_info = undefined;
    if (std.c.dladdr(@ptrFromInt(address), &info) == 0) return false;
    const base = @intFromPtr(info.fbase);
    const macho = std.macho;
    const header: *const macho.mach_header_64 = @ptrFromInt(base);
    if (header.magic != macho.MH_MAGIC_64) return error.Unsupported;
    var slide: ?usize = null;
    var count: usize = 0;
    var keep = false;
    var holds = false;
    for (0..2) |pass| {
        var at = base + @sizeOf(macho.mach_header_64);
        for (0..header.ncmds) |_| {
            const cmd: *align(1) const macho.load_command = @ptrFromInt(at);
            if (cmd.cmd == .SEGMENT_64) {
                const seg: *align(1) const macho.segment_command_64 = @ptrFromInt(at);
                if (pass == 0) {
                    if (std.mem.eql(u8, std.mem.sliceTo(&seg.segname, 0), "__TEXT")) slide = base -% seg.vmaddr;
                    if (seg.initprot.EXEC) count += 1;
                } else if (seg.initprot.EXEC) {
                    const start = slide.? +% seg.vmaddr;
                    holds = holds or address -% start < seg.vmsize;
                    if (keep) rt.addCode(start, seg.vmsize);
                }
            }
            at += cmd.cmdsize;
        }
        if (slide == null) return error.Unsupported;
        if (pass == 0) keep = rt.room(count);
    }
    return holds;
}

fn stdHandle(rt: *Runtime, module: []const u8) image.Error!*anyopaque {
    const support = if (rt.std_support) |*s| s else return error.Unsupported;
    for (std_modules, &support.handles) |m, *slot| {
        if (!std.mem.eql(u8, module, m)) continue;
        if (slot.*) |handle| return handle;
        const path = try precompiled.stdPath(support.a, support.bin, m, @import("../target.zig").target.os);
        const handle = std.c.dlopen(try support.a.dupeSentinel(u8, path, 0), .{ .NOW = true }) orelse return error.Unsupported;
        slot.* = handle;
        return handle;
    }
    return error.Unsupported;
}

/// Hands a development runtime the PC table the loader laid out
/// (`runtime/core/trace.h`); a release runtime has no traces.
pub fn registerTable(rt: Runtime, table: []const u8) void {
    if (rt.mode != .dev or table.len == 0) return;
    const register: *const fn ([*]const u8, usize) callconv(.c) void = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_pc_register") orelse return));
    register(table.ptr, table.len);
}

// The ABI of kova_string in runtime/core/core.h. Arguments own none of their bytes.
const Arg = extern struct {
    ptr: [*]const u8,
    len: usize,
    cap: usize = 0,
};

const Start = *const fn () callconv(.c) void;

const ArgSlice = extern struct { ptr: [*]const Arg, len: usize };

pub fn programArgs(a: Allocator, args: []const []const u8) ![]const Arg {
    const argv = try a.alloc(Arg, args.len);
    for (args, argv) |arg, *v| v.* = .{ .ptr = arg.ptr, .len = arg.len };
    return argv;
}

const WireTest = @import("../../native/wire.zig").Test;
// The runner owns the fixture and passes its two pointer words by value.
const TestingWorld = extern struct {
    root: extern struct { world: *anyopaque, stop: ?*anyopaque = null },
};
const SimRuntime = struct {
    new: *const fn (u64, [*:0]const u8) callconv(.c) ?*anyopaque,
    drop: *const fn (*anyopaque, [*:0]const u8) callconv(.c) void,
};

pub const TestChild = struct {
    child: Child,
    sim: ?SimRuntime,
    status: *const fn () callconv(.c) c_int,
    /// Sets the hash seed to the test's own, where the image hashes.
    start_hash: ?*const fn (u64) callconv(.c) void,

    pub fn enter(rt: TestChild, t: WireTest, addr: usize) bool {
        rt.child.begin(true, t.note);
        if (rt.start_hash) |start| start(t.seed);
        if (rt.sim) |sim| {
            const world = sim.new(t.seed, t.capability.simulated.testdata) orelse return false;
            defer sim.drop(world, "the end of the test");
            const fixture: TestingWorld = .{ .root = .{ .world = world } };
            const body: *const fn (TestingWorld) callconv(.c) void = @ptrFromInt(addr);
            body(fixture);
        } else {
            const body: *const fn () callconv(.c) void = @ptrFromInt(addr);
            body();
        }
        return true;
    }
};

pub fn testChild(rt: Runtime, t: WireTest) !TestChild {
    var base = try rt.child();
    // A test hashes with its own seed, never the system's.
    base.start_hash = null;
    return .{
        .child = base,
        .start_hash = if (rt.uses_hash)
            @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_start_test_hash") orelse return error.NativeRuntimeMissing))
        else
            null,
        .status = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_native_test_status") orelse return error.NativeRuntimeMissing)),
        .sim = switch (t.capability) {
            .none, .real => null,
            .simulated => .{
                .new = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_native_test_world") orelse return error.NativeRuntimeMissing)),
                .drop = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_os_sim_drop") orelse return error.NativeRuntimeMissing)),
            },
        },
    };
}

pub const Child = struct {
    start: Start,
    start_hash: ?Start,
    note: *?[*:0]const u8,
    testing: *bool,

    pub fn runProgram(rt: Child, comptime Result: type, addr: usize, args: []const Arg) Result {
        rt.begin(false, null);
        if (args.len == 0) {
            const main: *const fn () callconv(.c) Result = @ptrFromInt(addr);
            return main();
        }
        const main: *const fn (ArgSlice) callconv(.c) Result = @ptrFromInt(addr);
        return main(.{ .ptr = args.ptr, .len = args.len });
    }

    fn begin(rt: Child, testing: bool, note_path: ?[:0]const u8) void {
        rt.testing.* = testing;
        rt.note.* = if (note_path) |path| path.ptr else null;
        rt.start();
        if (rt.start_hash) |start| start();
    }
};

/// The runtime's checking heap (`runtime/core/checked_heap.h`): on before any runtime code runs;
/// the result's `end` reports what the entry left held, true when clean.
pub const HeapCheck = struct {
    end: *const fn () callconv(.c) bool,
};

pub fn startHeapCheck(rt: Runtime) !HeapCheck {
    const start: *const fn () callconv(.c) bool = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_heap_check_start") orelse return error.NativeRuntimeMissing));
    const end: *const fn () callconv(.c) bool = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_heap_check_end") orelse return error.NativeRuntimeMissing));
    if (!start()) return error.NativeHelperSetup;
    return .{ .end = end };
}

fn startup(rt: Runtime) !Start {
    return @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_start") orelse return error.NativeRuntimeMissing));
}

pub fn child(rt: Runtime) !Child {
    return .{
        .start = try rt.startup(),
        .start_hash = if (rt.uses_hash)
            @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_start_hash") orelse return error.NativeRuntimeMissing))
        else
            null,
        .note = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_panic_path") orelse return error.NativeRuntimeMissing)),
        .testing = @ptrCast(@alignCast(std.c.dlsym(rt.handle, "kova_testing") orelse return error.NativeRuntimeMissing)),
    };
}

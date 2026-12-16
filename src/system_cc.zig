//! Native code for the system C driver's link: beside the host's C library, or, for another
//! Linux, the bundle's musl; on macOS, Apple's linker beside `libSystem`. Only its object consumes the neutral image. The runtime TU
//! contains C support, never Kova bodies.
const std = @import("std");
const C = @import("checked.zig");
const image = @import("image/image.zig");
const Namespace = @import("c_namespace.zig").Namespace;
const elf = @import("native/elf_relocatable.zig");
const cName = @import("native/static_input.zig").cName;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const c_tools = @import("c_tools.zig");

/// Native sanitizers and a build for another Linux need Clang. Keep flags explicitly given
/// to Clang (e.g. a package or std's compile-time configuration), without
/// sending another compiler's flags to it. Recognize direct Clang drivers
/// (including absolute paths and version suffixes), not wrappers. As on the
/// C path, TSan ignores CC.
pub fn clangCompiler(cc: ?[]const u8, thread: bool) []const u8 {
    if (!thread) if (cc) |command| {
        var words = std.mem.tokenizeScalar(u8, command, ' ');
        if (c_tools.isClangDriver(words.next() orelse "")) return command;
    };
    return "clang";
}

test clangCompiler {
    for ([_]?[]const u8{ null, "  ", "gcc -Werror", "clang-unknown -Werror", "ccache gcc" }) |cc|
        try std.testing.expectEqualStrings("clang", clangCompiler(cc, false));
    inline for (.{ "clang", "/usr/bin/clang", "clang-21", "/usr/bin/clang-21" }) |driver| {
        const configured = driver ++ " -DKOVA_CRYPTO_HASH_CHUNK=128";
        try std.testing.expectEqualStrings(configured, clangCompiler(configured, false));
        try std.testing.expectEqualStrings("clang", clangCompiler(configured, true));
    }
}

// Pointer-bearing read-only data is writable only while the dynamic loader relocates it.
pub const immutable_data_link_flags = &[_][]const u8{ "-Wl,-z,text", "-Wl,-z,relro" };
pub const executable_link_flags = &([_][]const u8{ "-Wl,--gc-sections", "-Wl,-z,nostart-stop-gc" } ++ immutable_data_link_flags.*);

/// The kind of executable a system link for the host's Linux makes: position-independent, said
/// rather than left to the C compiler's default, which differs by distribution (Debian's,
/// Ubuntu's and Arch's GCC and Clang link PIE, Fedora's don't), so code a PIE link refuses
/// fails on every host alike, never only on some. `-no-pie` makes it a fixed-address one
/// instead; each object the link takes is position-independent either way (`cflags.objects`,
/// `Build.stdC`). A static link stays fixed-address and is never given it, rather than left to
/// a driver to drop beside `-static`: the bundle's musl for another Linux and Kova's own
/// linker (`elf.zig`).
pub const executable_kind = "-pie";

pub const Entry = enum { program, library, tests };
pub const Prepared = struct {
    fragments: []const image.Fragment,
};

/// Core owns language adapters. Keep C assertions and wrappers for
/// actual header definitions, but the side emitter must see no adapters.
pub fn sideModule(a: Allocator, module: C.Module) Allocator.Error!C.Module {
    const headers = try a.dupe(C.CHeader, module.c_headers);
    for (headers) |*h| {
        var wrappers: std.ArrayList(C.Extern) = .empty;
        for (h.pointer_calls) |call| {
            const name = call.native orelse continue;
            const decl = h.table.functions.get(name) orelse continue;
            if (!decl.defined) continue;
            if (wrappers.items.len == 0) try wrappers.appendSlice(a, h.externs);
            try wrappers.append(a, .{ .name = call.symbol, .symbol = call.symbol, .params = call.params, .ret = call.ret, .variadic = call.type.variadic, .wraps = name });
        }
        if (wrappers.items.len != 0) h.externs = wrappers.items;
        h.pointer_calls = &.{};
    }
    var result = module;
    result.c_headers = headers;
    return result;
}

/// The object of the image's code in `target`'s format: ELF, or Mach-O on macOS.
pub fn writeObject(a: Allocator, prepared: Prepared, target: @import("target.zig").Target, ns: *const Namespace, _: @import("cflags.zig").Sanitizer, w: *std.Io.Writer) elf.Error!void {
    switch (target.objectFormat()) {
        .elf => try elf.write(a, prepared.fragments, .{ .arch = target.arch, .context = ns, .external = external }, w),
        .macho => {
            if (target.arch != .arm64) return error.Unsupported;
            try @import("native/macho_relocatable.zig").write(a, prepared.fragments, .{ .context = ns, .external = external, .prefix = target.symbolPrefix() }, w);
        },
        .coff => return error.Unsupported,
    }
}

/// Both links root the C entry points by their actual ELF names. A dynamic program
/// also exposes public exports to the dynamic loader, not private bridges.
pub fn appendExportRoots(a: Allocator, argv: *std.ArrayList([]const u8), prepared: Prepared, ns: *const Namespace, library: bool, dynamic: bool) !void {
    for (prepared.fragments) |fragment| for (fragment.symbols) |sym| {
        if (sym.linkage != .exported) continue;
        const name = sym.linkage.exported.name;
        const public = eq(u8, name.scope, "C");
        if (!public and !(library and eq(u8, name.scope, "C bridge"))) continue;
        const label = if (public) name.spelling else ns.private(name.spelling);
        try argv.append(a, try std.fmt.allocPrint(a, "-Wl,--undefined={s}", .{label}));
        if (!library and dynamic) try argv.append(a, try std.fmt.allocPrint(a, "-Wl,--export-dynamic-symbol={s}", .{label}));
    };
}

pub fn external(ctx: *const anyopaque, a: Allocator, name: image.Name) image.Error!?[:0]const u8 {
    const ns: *const Namespace = @ptrCast(@alignCast(ctx));
    if (eq(u8, name.scope, "C") or std.mem.startsWith(u8, name.scope, @import("image/symbols.zig").std_c_prefix)) return name.spelling;
    if (eq(u8, name.scope, "C bridge") or eq(u8, name.scope, "runtime")) return try a.dupeSentinel(u8, ns.private(name.spelling), 0);
    if (eq(u8, name.scope, "foreign")) {
        const prefix = "bridge:";
        return if (std.mem.startsWith(u8, name.spelling, prefix)) try a.dupeSentinel(u8, ns.private(name.spelling[prefix.len..]), 0) else name.spelling;
    }
    return null;
}

/// Use the same marked runtime headers as the installed support objects.
/// Flatten only the quoted includes owned by the runtime translation unit: paths from the
/// runtime's directory, which only `object.c` and `prelude.h` write.
pub fn runtimeSource(w: *std.Io.Writer, sanitizer: @import("cflags.zig").Sanitizer) std.Io.Writer.Error!void {
    try runtimeInclude(w, "object.c");
    switch (sanitizer) {
        .none => {},
        .address => try runtimeInclude(w, "core/native_asan.h"),
        .thread => try runtimeInclude(w, "core/native_tsan.h"),
    }
}

fn runtimeInclude(w: *std.Io.Writer, comptime path: []const u8) std.Io.Writer.Error!void {
    @setEvalBranchQuota(1_000_000);
    comptime var lines = std.mem.splitScalar(u8, @embedFile("runtime/" ++ path), '\n');
    comptime var start = 0;
    const text = @embedFile("runtime/" ++ path);
    inline while (comptime lines.next()) |line| {
        const prefix = "#include \"";
        if (comptime std.mem.startsWith(u8, line, prefix) and std.mem.endsWith(u8, line, "\"")) {
            try w.writeAll(text[start .. lines.index.? - line.len - 1]);
            try runtimeInclude(w, line[prefix.len .. line.len - 1]);
            start = lines.index.?;
        }
    }
    try w.writeAll(text[start..]);
}

test "write a PIC object without resolving its C imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var runtime: std.Io.Writer.Allocating = .init(a);
    try runtimeSource(&runtime.writer, .none);
    try std.testing.expect(std.mem.indexOf(u8, runtime.written(), "kova_pc_register") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime.written(), "#include \"prelude.h\"") == null);
    var object: std.Io.Writer.Allocating = .init(a);
    // call kova_native_status; call kova_test_body; ret
    const Kind = @import("native/x86_64/relocate.zig").Kind;
    const fragment: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .alignment = .@"16", .bytes = "\xe8\x00\x00\x00\x00\xe8\x00\x00\x00\x00\xc3" }},
        .symbols = &.{
            .{ .linkage = .{ .global = .{ .name = cName("main"), .range = .{ .section = 0, .size = 11 } } } },
            .{ .linkage = .{ .imported = @import("image/symbols.zig").runtime("kova_native_status") } },
            .{ .linkage = .{ .imported = cName("kova_test_body") } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 1, .symbol = 1, .kind = Kind.plt32.tag(), .addend = -4 },
            .{ .section = 0, .offset = 6, .symbol = 2, .kind = Kind.plt32.tag(), .addend = -4 },
        },
    };
    try writeObject(a, .{ .fragments = &.{fragment} }, .x86_64_linux, &.{}, .none, &object.writer);
    const decoded = try @import("native/elf_object.zig").read(a, object.written());
    try std.testing.expectEqual(@as(usize, 2), decoded.fragment.fixups.len);
}

test "the runtime's byte, substring and literal-set searches, its byte comparison and its byte moves agree with byte loops at every alignment, length, page edge and random range" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(io, &env, "cc", &buf) == null) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // The host's own searches, which `cc` compiles: SSE2 (SSSE3 and AVX2 where the processor
    // has them) on x86-64, NEON on arm64.
    const arch = @tagName(@import("host/target.zig").target.arch);
    try tmp.dir.writeFile(io, .{ .sub_path = "find_byte.h", .data = @embedFile("runtime/arch/" ++ arch ++ "/find_byte.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "find.h", .data = @embedFile("runtime/core/find.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "teddy_arch.h", .data = @embedFile("runtime/arch/" ++ arch ++ "/teddy.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "teddy.h", .data = @embedFile("runtime/core/teddy.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "find_test.c", .data = @embedFile("runtime/core/find_test.c") });
    try tmp.dir.writeFile(io, .{ .sub_path = "teddy_test.c", .data = @embedFile("runtime/core/teddy_test.c") });
    try tmp.dir.writeFile(io, .{ .sub_path = "compare_arch.h", .data = @embedFile("runtime/arch/" ++ arch ++ "/compare.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "compare.h", .data = @embedFile("runtime/core/compare.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "compare_test.c", .data = @embedFile("runtime/core/compare_test.c") });
    try tmp.dir.writeFile(io, .{ .sub_path = "move.h", .data = @embedFile("runtime/core/move.h") });
    try tmp.dir.writeFile(io, .{ .sub_path = "move_test.c", .data = @embedFile("runtime/core/move_test.c") });
    const exe = try std.fs.path.join(arena, &.{ root, "test" });
    // The development runtime's -O0 and the release runtime's -O2.
    for ([_][]const u8{ "find_test.c", "teddy_test.c", "compare_test.c", "move_test.c" }) |file| for ([_][]const u8{ "-O0", "-O2" }) |opt| for ([_][]const []const u8{
        &.{ "cc", "-std=gnu11", opt, "-Wall", "-Wextra", "-Werror", "-o", exe, try std.fs.path.join(arena, &.{ root, file }) },
        &.{exe},
    }) |argv| {
        const r = try @import("host/temp.zig").run(arena, io, .{ .argv = argv });
        if (!r.term.success()) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
        try std.testing.expect(r.term.success());
    };
}

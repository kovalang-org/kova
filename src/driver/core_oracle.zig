//! Internal compiler probe: print core, ask Clang for an object, and pass
//! its code to the same startup, runtime and link machinery as native core.
const std = @import("std");
const llvm = @import("../core/llvm.zig");
const build = @import("../core/build.zig");
const plan = @import("../core/plan.zig");
const G = @import("../core/graph.zig");
const Bindings = @import("../core/bindings.zig");
const image = @import("../native/image.zig");
const target = @import("../native/machine.zig");
const elf = @import("../native/elf_object.zig");
const Kind = @import("../native/x86_64/relocate.zig").Kind;
const pkg = @import("package_io.zig");
const A = std.mem.Allocator;
const Io = std.Io;

pub const Image = struct {
    fragments: []const image.Fragment,
    tests: []const image.Ref,
};

pub fn compile(a: A, io: Io, env: *std.process.Environ.Map, stderr: *Io.Writer, p: *const plan.Plan, machine: target.Machine, ir: []const u8) !?Image {
    var text: Io.Writer.Allocating = .init(a);
    defer text.deinit();
    var sink: Sink = .{ .m = .{ .a = a, .w = &text.writer } };
    // The oracle's code is x86-64 Linux's (its `x86_fp80` and `byval` are SysV's).
    std.debug.assert(machine.target.eql(.x86_64_linux));
    const triple = try std.fmt.allocPrint(a, "x86_64-unknown-linux-{t}", .{machine.libc});
    try text.writer.print("target triple = \"{s}\"\n", .{triple});
    try build.bodies(a, p, &sink);
    try sink.m.finish();
    try pkg.writeTemp(io, ir, text.written());

    const dir = try pkg.tempDir(a, io, env);
    defer dir.deinit(io, stderr);
    const obj = try std.fs.path.join(a, &.{ dir.path, "core.o" });
    const clang = env.get("KOVA_INTERNAL_LLVM_CLANG") orelse "clang";
    const input = if (std.mem.startsWith(u8, ir, "-")) try std.fmt.allocPrint(a, "./{s}", .{ir}) else ir;
    const made = @import("../host/temp.zig").run(a, io, .{ .argv = &.{
        clang,                                                         "-O2",                "-target",                         triple,                 "-x",                  "ir",              "-c", input, "-o", obj,
        if (p.system_link or p.hostedTests()) "-fPIC" else "-fno-pic", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-fno-stack-protector", "-ffunction-sections", "-fdata-sections",
    } }) catch |err| switch (err) {
        error.FileNotFound => {
            try stderr.print("error[llvm-oracle]: cannot find {s}\n", .{clang});
            return null;
        },
        else => return err,
    };
    if (!made.term.success()) {
        try stderr.print("error[llvm-oracle]: Clang could not compile {s}\n{s}{s}", .{ ir, made.stdout, made.stderr });
        return null;
    }
    const bytes = try Io.Dir.cwd().readFileAlloc(io, obj, a, .limited(64 * 1024 * 1024));
    const parsed = elf.read(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try stderr.print("error[llvm-oracle]: cannot read the Clang object ({s})\n", .{@errorName(err)});
            return null;
        },
    };
    const tests = try a.alloc(image.Ref, if (p.hostedTests()) p.roots.len else 0);
    const frags = try a.dupe(image.Fragment, &.{parsed.fragment});

    // LLVM labels carry no native namespace. Recover binding keys, including
    // for the same C spelling in distinct scopes. Only the roots stay global.
    const symbols = @constCast(parsed.fragment.symbols);
    var found_tests: usize = 0;
    for (symbols, parsed.symbols, 0..) |*sym, prop, i| switch (sym.linkage) {
        .global => |def| {
            const link = sink.m.links.get(def.name.spelling) orelse return error.UnexpectedLLVMDefinition;
            sym.linkage = if (link.visibility == .exported)
                .{ .exported = .{ .name = link.name, .range = def.range } }
            else
                .{ .global = .{ .name = link.name, .range = def.range } };
            if (link.visibility == .test_entry) {
                const index = for (0..tests.len) |t| {
                    if (image.NameContext.eql(.{}, plan.testName(p, t), link.name)) break t;
                } else return error.UnexpectedLLVMDefinition;
                tests[index] = .{ .fragment = 0, .symbol = i };
                found_tests += 1;
            }
        },
        .imported => |raw| if (prop.value == .regular) {
            // Clang may introduce libc imports when lowering LLVM memory operations.
            sym.linkage.imported = if (sink.m.links.get(raw.spelling)) |link| link.name else for ([_][:0]const u8{ "memcpy", "memmove", "memset", "bcmp" }) |libc| {
                if (std.mem.eql(u8, raw.spelling, libc)) break image.Name{ .scope = if (p.hostedTests()) "runtime" else "C", .spelling = libc };
            } else {
                try stderr.print("error[llvm-oracle]: unexpected import {s}\n", .{raw.spelling});
                return null;
            };
        },
        .exported, .local => {},
    };
    if (found_tests != tests.len) return error.MissingLLVMTestEntry;
    for (@constCast(parsed.fragment.fixups)) |*fix| {
        if (symbols[fix.symbol].linkage != .imported) continue;
        if (parsed.symbols[fix.symbol].value != .regular) return error.UnexpectedLLVMRelocation;
        // The static ELF reader normalizes PLT32 to a direct call. In the
        // system link these undefined function references need a PLT again.
        if (p.system_link and fix.kind == Kind.rel32.tag()) fix.kind = Kind.plt32.tag();
    }
    // Clang's null and file symbols, and those of sections the image leaves out, are no
    // symbols of the program, and no fixup names one (above): left as imports, they would
    // reach the object as nameless globals.
    const kept = try a.alloc(usize, symbols.len);
    var count: usize = 0;
    for (symbols, parsed.symbols, kept) |sym, prop, *at| {
        at.* = count;
        if (sym.linkage == .imported and prop.value != .regular) continue;
        symbols[count] = sym;
        count += 1;
    }
    for (@constCast(parsed.fragment.fixups)) |*fix| fix.symbol = kept[fix.symbol];
    for (tests) |*t| t.symbol = kept[t.symbol];
    frags[0].symbols = symbols[0..count];
    return .{ .fragments = frags, .tests = tests };
}

const Sink = struct {
    m: llvm.Module,
    pub fn witness(s: *Sink, _: *const plan.Plan, name: image.Name, slots: []const ?image.Name) !void {
        try s.m.witness(name, slots);
    }

    pub fn body(s: *Sink, g: *const G.Graph, name: image.Name, vis: Bindings.Visibility, bindings: Bindings.Set, _: *const plan.Plan) !void {
        try s.m.body(g, name, vis, bindings);
    }
};

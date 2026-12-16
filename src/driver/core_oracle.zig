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
const macho = @import("../native/macho_object.zig");
const Kind = @import("../native/x86_64/relocate.zig").Kind;
const abi = @import("../core/abi.zig");
const macos_min = @import("../target.zig").macos_min;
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
    const os = machine.target.os;
    if (os == .windows) {
        try stderr.print("error[llvm-oracle]: no Clang route for {f}\n", .{machine.target});
        return null;
    }
    var sink: Sink = .{ .m = .{ .a = a, .w = &text.writer, .convention = abi.ofTarget(machine.target).? } };
    // Clang's name of the target, and macOS's from the oldest Kova supports, as Kova's Mach-O files.
    const triple = if (os == .macos)
        "arm64-apple-macosx" ++ macos_min
    else
        try std.fmt.allocPrint(a, "{s}-unknown-linux-{t}", .{ machine.target.arch.triple(), machine.libc });
    try text.writer.print("target triple = \"{s}\"\n", .{triple});
    try build.bodies(a, p, &sink, {});
    try sink.m.finish();
    try pkg.writeTemp(io, ir, text.written());
    if (p.system_link) if (env.get("KOVA_INTERNAL_LLVM_LINK_MAP")) |path| {
        // The training link keeps Clang's object intact except for its external names.
        // This map is for inputs that need no private C namespace escapes.
        const ns: @import("../c_namespace.zig").Namespace = .{};
        const prefix = machine.target.symbolPrefix();
        var map: Io.Writer.Allocating = .init(a);
        defer map.deinit();
        var links = sink.m.links.iterator();
        while (links.next()) |link| {
            const spelling = (try @import("../native/system_cc.zig").external(&ns, a, link.value_ptr.name)) orelse continue;
            if (!std.mem.eql(u8, link.key_ptr.*, spelling)) try map.writer.print("{s}{s} {s}{s}\n", .{ prefix, link.key_ptr.*, prefix, spelling });
        }
        try pkg.writeTemp(io, path, map.written());
    };

    const dir = try pkg.tempDir(a, io, env);
    defer dir.deinit(io, stderr);
    const obj = try std.fs.path.join(a, &.{ dir.path, "core.o" });
    const clang = env.get("KOVA_INTERNAL_LLVM_CLANG") orelse "clang";
    const input = if (std.mem.startsWith(u8, ir, "-")) try std.fmt.allocPrint(a, "./{s}", .{ir}) else ir;
    // Mach-O's code is position-independent and split at its symbols, without asking.
    const argv: []const []const u8 = if (os == .macos) &.{
        clang, "-O2", "-target", triple, "-x", "ir", "-c", input, "-o", obj, "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-fno-stack-protector",
    } else &.{
        clang,                                                         "-O2",                "-target",                         triple,                 "-x",                  "ir",              "-c", input, "-o", obj,
        if (p.system_link or p.hostedTests()) "-fPIC" else "-fno-pic", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-fno-stack-protector", "-ffunction-sections", "-fdata-sections",
    };
    const made = @import("../host/temp.zig").run(a, io, .{ .argv = argv }) catch |err| switch (err) {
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
    const object_limit_mib = 64;
    const bytes = Io.Dir.cwd().readFileAlloc(io, obj, a, .limited(object_limit_mib * 1024 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => {
            try stderr.print("error[llvm-oracle]: the Clang object reaches the {d} MiB read limit\n", .{object_limit_mib});
            return null;
        },
        else => return err,
    };
    const parsed = (if (os == .macos) macho.read(a, bytes) else elf.read(a, bytes)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            try stderr.print("error[llvm-oracle]: cannot read the Clang object ({s})\n", .{@errorName(err)});
            return null;
        },
    };
    if (parsed.refused) |kind| {
        try stderr.print("error[llvm-oracle]: the Clang object has a relocation the linker doesn't encode ({s})\n", .{kind});
        return null;
    }
    const tests = try a.alloc(image.Ref, if (p.hostedTests()) p.roots.len else 0);
    const frags = try a.dupe(image.Fragment, &.{parsed.fragment});

    // LLVM labels carry no native namespace. Recover binding keys, including
    // for the same C spelling in distinct scopes. Only the roots stay global.
    const symbols = @constCast(parsed.fragment.symbols);
    // Clang can introduce libc calls when lowering memory operations, including
    // libSystem pattern fills from Darwin's loop-idiom optimization.
    const memory_imports = [_][:0]const u8{ "memcpy", "memmove", "memset", "bcmp", "bzero" };
    const libc_imports: []const [:0]const u8 = if (os == .macos)
        &(memory_imports ++ [_][:0]const u8{ "memset_pattern4", "memset_pattern8", "memset_pattern16" })
    else
        &memory_imports;
    var found_tests: usize = 0;
    for (symbols, parsed.symbols, 0..) |*sym, prop, i| switch (sym.linkage) {
        .global => |def| {
            const link = sink.m.links.get(def.name.spelling) orelse {
                try stderr.print("error[llvm-oracle]: unexpected definition {s}\n", .{def.name.spelling});
                return null;
            };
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
            sym.linkage.imported = if (sink.m.links.get(raw.spelling)) |link| link.name else for (libc_imports) |libc| {
                if (std.mem.eql(u8, raw.spelling, libc)) break image.Name.init(if (p.hostedTests()) "runtime" else "C", libc);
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
        if (p.system_link and machine.target.arch == .x86_64 and fix.kind == Kind.rel32.tag()) fix.kind = Kind.plt32.tag();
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

//! Makes each symbol an ELF relocatable object defines local, but those a library exports, in
//! kova itself, with no binutils tool: the one member of a library's `.a` (`library.zig`),
//! where `ld -r` keeps every global, hidden or not, and a program that links two libraries, or
//! defines a name a library's C does, would see each twice. ELF64 little-endian only, as every
//! target kova builds a library for.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Not an ELF64 little-endian relocatable, or one whose tables don't fit in it.
    InvalidObject,
    /// A section that names symbols by index in a form this doesn't rewrite.
    UnsupportedSection,
};

const sht_symtab = 2;
const sht_rela = 4;
const sht_rel = 9;
const sht_group = 17;
const sht_symtab_shndx = 18;
const sht_llvm_addrsig = 0x6fff4c03;
const shn_undef = 0;
const shn_common = 0xfff2;
const shn_xindex = 0xffff;
const stb_local = 0;
const stb_global = 1;
const stb_weak = 2;
const sym_size = 24;
const shdr_size = 64;

const Object = struct {
    bytes: []u8,

    fn check(o: Object, off: u64, len: u64) Error!usize {
        if (off > o.bytes.len or len > o.bytes.len - off) return error.InvalidObject;
        return @intCast(off);
    }

    fn get(o: Object, comptime T: type, off: u64) Error!T {
        const at = try o.check(off, @sizeOf(T));
        return std.mem.readInt(T, o.bytes[at..][0..@sizeOf(T)], .little);
    }

    fn set(o: Object, comptime T: type, off: u64, v: T) Error!void {
        const at = try o.check(off, @sizeOf(T));
        std.mem.writeInt(T, o.bytes[at..][0..@sizeOf(T)], v, .little);
    }
};

const Section = struct {
    header: u64,
    kind: u32,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,

    fn read(o: Object, header: u64) Error!Section {
        return .{
            .header = header,
            .kind = try o.get(u32, header + 4),
            .offset = try o.get(u64, header + 24),
            .size = try o.get(u64, header + 32),
            .link = try o.get(u32, header + 40),
            .info = try o.get(u32, header + 44),
        };
    }
};

/// Rewrites `bytes`, an ELF64 little-endian relocatable, in place: each symbol it defines,
/// global or weak, whose name `keep` lacks becomes local. A unique one stays, as `objcopy`
/// leaves it: C++'s one object per program, an inline function's `static`, in a group of
/// sections the link takes from one object alone, so a copy made local in a group the link
/// drops would leave the code that uses it naming a dropped section. The symbol table is
/// reordered, locals first as ELF requires, and each relocation, group and extended section
/// index follows its symbol. An address-significance table, which names symbols by index too,
/// is marked stale (no link to the symbol table), as tools that reorder symbols leave one, and a
/// linker then ignores it.
pub fn keepGlobals(gpa: Allocator, bytes: []u8, keep: *const std.StringHashMapUnmanaged(void)) (Error || Allocator.Error)!void {
    const o: Object = .{ .bytes = bytes };
    if (bytes.len < 64 or !std.mem.eql(u8, bytes[0..4], "\x7fELF") or bytes[4] != 2 or bytes[5] != 1 or try o.get(u16, 16) != 1)
        return error.InvalidObject;
    const shoff = try o.get(u64, 0x28);
    if (try o.get(u16, 0x3a) != shdr_size) return error.InvalidObject;
    var shnum: u64 = try o.get(u16, 0x3c);
    if (shnum == 0 and shoff != 0) shnum = try o.get(u64, shoff + 32);
    if (shnum > bytes.len / shdr_size) return error.InvalidObject;
    _ = try o.check(shoff, shnum * shdr_size);

    var symtab_index: ?u32 = null;
    for (0..shnum) |i| if (try o.get(u32, shoff + i * shdr_size + 4) == sht_symtab) {
        if (symtab_index != null) return error.InvalidObject;
        symtab_index = @intCast(i);
    };
    const symtab = try Section.read(o, shoff + @as(u64, symtab_index orelse return) * shdr_size);
    const n = std.math.divExact(u64, symtab.size, sym_size) catch return error.InvalidObject;
    _ = try o.check(symtab.offset, symtab.size);
    if (symtab.info > n or symtab.link >= shnum) return error.InvalidObject;
    const strtab = try Section.read(o, shoff + @as(u64, symtab.link) * shdr_size);
    _ = try o.check(strtab.offset, strtab.size);
    var xindex: ?Section = null;
    for (0..shnum) |i| {
        const s = try Section.read(o, shoff + i * shdr_size);
        if (s.kind == sht_symtab_shndx and s.link == symtab_index.?) {
            if (s.size != n * 4) return error.InvalidObject;
            _ = try o.check(s.offset, s.size);
            xindex = s;
        }
    }

    // The new order: the locals, then those made local, then the rest.
    const local = try gpa.alloc(bool, n);
    defer gpa.free(local);
    var moved: u64 = 0;
    for (local, 0..) |*l, i| {
        const at = symtab.offset + i * sym_size;
        const bind = try o.get(u8, at + 4) >> 4;
        const shndx = try o.get(u16, at + 6);
        const defined = shndx != shn_undef and shndx != shn_common;
        l.* = i >= symtab.info and defined and (bind == stb_global or bind == stb_weak) and
            !keep.contains(try name(o, strtab, try o.get(u32, at)));
        moved += @intFromBool(l.*);
    }
    if (moved == 0) return;
    const map = try gpa.alloc(u32, n);
    defer gpa.free(map);
    var next_local: u64 = symtab.info;
    var next_global: u64 = symtab.info + moved;
    for (map, local, 0..) |*m, l, i| {
        const to = if (i < symtab.info) i else if (l) next_local else next_global;
        if (i >= symtab.info) {
            if (l) next_local += 1 else next_global += 1;
        }
        m.* = @intCast(to);
    }

    const old = try gpa.dupe(u8, bytes[symtab.offset..][0..symtab.size]);
    defer gpa.free(old);
    for (map, local, 0..) |to, l, i| {
        const entry = bytes[symtab.offset + to * sym_size ..][0..sym_size];
        @memcpy(entry, old[i * sym_size ..][0..sym_size]);
        if (l) entry[4] = (stb_local << 4) | (entry[4] & 0xf);
    }
    if (xindex) |x| {
        const old_x = try gpa.dupe(u8, bytes[x.offset..][0..x.size]);
        defer gpa.free(old_x);
        for (map, 0..) |to, i| @memcpy(bytes[x.offset + to * 4 ..][0..4], old_x[i * 4 ..][0..4]);
    }
    try o.set(u32, symtab.header + 44, @intCast(symtab.info + moved));

    for (0..shnum) |i| {
        const s = try Section.read(o, shoff + i * shdr_size);
        if (s.link != symtab_index.? or i == symtab_index.?) continue;
        switch (s.kind) {
            sht_rela, sht_rel => {
                const size: u64 = if (s.kind == sht_rela) 24 else 16;
                const count = std.math.divExact(u64, s.size, size) catch return error.InvalidObject;
                _ = try o.check(s.offset, s.size);
                for (0..count) |k| {
                    const at = s.offset + k * size + 8;
                    const r_info = try o.get(u64, at);
                    const sym = r_info >> 32;
                    if (sym >= n) return error.InvalidObject;
                    try o.set(u64, at, (@as(u64, map[sym]) << 32) | (r_info & 0xffff_ffff));
                }
            },
            sht_group => {
                if (s.info >= n) return error.InvalidObject;
                try o.set(u32, s.header + 44, map[s.info]);
            },
            sht_symtab_shndx => {},
            sht_llvm_addrsig => try o.set(u32, s.header + 40, 0),
            else => return error.UnsupportedSection,
        }
    }
}

fn name(o: Object, strtab: Section, off: u32) Error![]const u8 {
    if (off >= strtab.size) return error.InvalidObject;
    const table = o.bytes[strtab.offset..][0..strtab.size];
    const end = std.mem.indexOfScalarPos(u8, table, off, 0) orelse return error.InvalidObject;
    return table[off..end];
}

// A library's object, joined from C with a hidden helper, a global variable, a weak function,
// a unique object and an export: after the rewrite only the export and the unique object are
// global, and a program that defines the others too links, each side using its own.
test keepGlobals {
    const c_tools = @import("../c_tools.zig");
    const temp = @import("../host/temp.zig");
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (c_tools.findProgram(std.testing.io, &env, "cc", &buf) == null) return error.SkipZigTest;
    // The fixture is the host C compiler's ELF object, with ELF's sections and symbol types.
    if (@import("../host/target.zig").target.objectFormat() != .elf) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "lib.c", .data =
        \\__attribute__((visibility("hidden"))) int helper(void) { return 1; }
        \\int table = 2;
        \\__attribute__((weak)) int fallback(void) { return 3; }
        \\__asm__(".pushsection .bss.once,\"aw\",@nobits\n.type once, %gnu_unique_object\nonce: .zero 4\n.popsection");
        \\extern int once;
        \\int api(void) { return 100 * helper() + 10 * table + fallback() + once; }
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.c", .data =
        \\int api(void);
        \\int helper(void) { return 5; }
        \\int table = 6;
        \\int fallback(void) { return 7; }
        \\int main(void) { return api() == 123 && helper() + table + fallback() == 18 ? 0 : 1; }
        \\
    });
    var paths: [4][]const u8 = undefined;
    for (&paths, [_][]const u8{ "lib.o", "joined.o", "main.c", "main" }) |*p, n| p.* = try std.fs.path.join(arena, &.{ root, n });
    const lib_o, const joined, const main_c, const main = paths;
    for ([_][]const []const u8{
        &.{ "cc", "-c", "-fPIC", "-ffunction-sections", "-fdata-sections", "-o", lib_o, try std.fs.path.join(arena, &.{ root, "lib.c" }) },
        &.{ "cc", "-r", "-nostdlib", "-o", joined, lib_o },
    }) |step| try std.testing.expect((try temp.run(arena, io, .{ .argv = step })).term.success());
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, joined, arena, .unlimited);
    var keep: std.StringHashMapUnmanaged(void) = .empty;
    try keep.put(arena, "api", {});
    try keepGlobals(std.testing.allocator, bytes, &keep);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = joined, .data = bytes });

    // The globals it defines: `api` alone.
    const o: Object = .{ .bytes = bytes };
    const shoff = try o.get(u64, 0x28);
    var globals: std.ArrayList([]const u8) = .empty;
    for (0..try o.get(u16, 0x3c)) |i| {
        const s = try Section.read(o, shoff + i * shdr_size);
        if (s.kind != sht_symtab) continue;
        const strtab = try Section.read(o, shoff + @as(u64, s.link) * shdr_size);
        for (0..s.size / sym_size) |k| {
            const at = s.offset + k * sym_size;
            const bind = try o.get(u8, at + 4) >> 4;
            // ELF's rule: the locals first, `sh_info` the first that isn't.
            try std.testing.expectEqual(k < s.info, bind == stb_local);
            if (bind != stb_local and try o.get(u16, at + 6) != shn_undef) try globals.append(arena, try name(o, strtab, try o.get(u32, at)));
        }
    }
    std.mem.sort([]const u8, globals.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    try std.testing.expectEqual(2, globals.items.len);
    try std.testing.expectEqualStrings("api", globals.items[0]);
    try std.testing.expectEqualStrings("once", globals.items[1]);
    for ([_][]const []const u8{ &.{ "cc", "-o", main, main_c, joined }, &.{main} }) |step| {
        const r = try temp.run(arena, io, .{ .argv = step });
        if (!r.term.success()) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
        try std.testing.expect(r.term.success());
    }
}

//! Rewrites of the static bundle's link inputs, which come from Zig's cache.
//!
//! Every GNU archive (`!<arch>`) gets each member named by its basename, in headers with
//! zero dates and owners: Zig names a member by its object's full path in the cache, which
//! holds the builder's home directory and differs between cache roots. Member bytes,
//! member order and the symbol index stay as they were, but for the index's offsets.
//!
//! The pinned Zig inputs (musl, its CRT, compiler-rt) also lose their debug sections:
//! x86-64 and arm64 ELF relocatables, alone or in an archive. Zig 0.17.1 objcopy accepts
//! neither format for this job. Section and symbol indices stay as they were, so live
//! relocations need no rewrite.
//!
//! Run as `static_archive <in> <out>`, it renames the members of the archive `<in>`.
const std = @import("std");
const elf = std.elf;
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);
const sht_llvm_addrsig = 0x6fff4c03;
const x86_64 = 62;
const aarch64 = 183;

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) return error.ExpectedInputAndOutputPaths;
    const cwd = std.Io.Dir.cwd();
    const input = try cwd.readFileAlloc(io, args[1], gpa, .limited(256 * 1024 * 1024));
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = try archive(gpa, input, .keep) });
}

/// One ELF relocatable without its debug sections, or an archive of them with its members
/// renamed too.
pub fn strip(gpa: Allocator, input: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, input, "!<arch>\n")) return stripObject(gpa, input);
    return archive(gpa, input, .strip);
}

const Member = struct { name: []const u8, data: []const u8, offset: u32 };

fn archive(gpa: Allocator, input: []const u8, debug: enum { keep, strip }) ![]const u8 {
    if (!std.mem.startsWith(u8, input, "!<arch>\n")) return error.InvalidArchive;
    var members: std.ArrayList(Member) = .empty;
    var index: ?[]const u8 = null;
    var long_names: ?[]const u8 = null;
    var offset: usize = 8;
    while (offset < input.len) {
        const header = try block(input, offset, 60);
        if (!std.mem.eql(u8, header[58..], "`\n")) return error.InvalidArchive;
        const len = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, header[48..58], " "), 10);
        const data = try block(input, offset + 60, len);
        const name = std.mem.trimEnd(u8, header[0..16], " ");
        if (std.mem.eql(u8, name, "/")) {
            if (offset != 8 or data.len < 4) return error.InvalidArchive;
            index = data;
        } else if (std.mem.eql(u8, name, "//")) {
            if (long_names != null or members.items.len != 0 or index == null) return error.InvalidArchive;
            long_names = data;
        } else {
            if (name.len == 0 or index == null) return error.InvalidArchive;
            const path = if (name[0] == '/') long: {
                // Other dialects (including /SYM64/) are not supported.
                const start = std.fmt.parseInt(usize, name[1..], 10) catch return error.UnsupportedArchive;
                const names = long_names orelse return error.InvalidArchive;
                if (start >= names.len or (start != 0 and (start < 2 or
                    !std.mem.eql(u8, names[start - 2 .. start], "/\n")))) return error.InvalidArchive;
                const end = std.mem.indexOfPos(u8, names, start, "/\n") orelse return error.InvalidArchive;
                if (end == start or std.mem.indexOfScalar(u8, names[start..end], '\n') != null) return error.InvalidArchive;
                break :long names[start..end];
            } else if (name[name.len - 1] == '/') name[0 .. name.len - 1] else return error.UnsupportedArchive;
            const base = std.fs.path.basename(path);
            if (base.len == 0) return error.InvalidArchive;
            try members.append(gpa, .{
                .name = base,
                .data = if (debug == .strip) try stripObject(gpa, data) else data,
                .offset = std.math.cast(u32, offset) orelse return error.UnsupportedArchive,
            });
        }
        offset += 60 + len;
        if (len % 2 != 0) {
            if ((try block(input, offset, 1))[0] != '\n') return error.InvalidArchive;
            offset += 1;
        }
    }
    const symbols = index orelse return error.InvalidArchive;
    if (offset != input.len) return error.InvalidArchive;

    // A name too long for the header's 16 bytes with its `/` goes in the `//` table.
    var table: Bytes = .empty;
    for (members.items) |m| if (m.name.len > 15) try table.print(gpa, "{s}/\n", .{m.name});
    // binutils reads the next member right after an odd table: pad it within its size, as LLVM does.
    if (table.items.len % 2 != 0) try table.append(gpa, '\n');
    var out: Bytes = .empty;
    try out.ensureTotalCapacity(gpa, input.len);
    try out.appendSlice(gpa, "!<arch>\n");
    try append(gpa, &out, "/", .index, symbols);
    if (table.items.len != 0) try append(gpa, &out, "//", .names, table.items);
    var offsets: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var next_long: usize = 0;
    for (members.items) |m| {
        try offsets.put(gpa, m.offset, std.math.cast(u32, out.items.len) orelse return error.UnsupportedArchive);
        var buf: [16]u8 = undefined;
        const name = if (m.name.len > 15) long: {
            defer next_long += m.name.len + 2;
            break :long try std.fmt.bufPrint(&buf, "/{d}", .{next_long});
        } else try std.fmt.bufPrint(&buf, "{s}/", .{m.name});
        try append(gpa, &out, name, .member, m.data);
    }

    const new_index = out.items[68..][0..symbols.len];
    const count = std.mem.readInt(u32, new_index[0..4], .big);
    if (count > new_index.len / 4 - 1) return error.InvalidArchive;
    var names = new_index[4 + 4 * @as(usize, count) ..];
    for (0..count) |i| {
        const end = std.mem.indexOfScalar(u8, names, 0) orelse return error.InvalidArchive;
        if (end == 0) return error.InvalidArchive;
        names = names[end + 1 ..];
        const entry = new_index[4 + 4 * i ..][0..4];
        const new = offsets.get(std.mem.readInt(u32, entry, .big)) orelse return error.InvalidArchive;
        std.mem.writeInt(u32, entry, new, .big);
    }
    if (!std.mem.allEqual(u8, names, 0)) return error.InvalidArchive;
    return out.items;
}

/// One member, its header as `ar D` writes it: date, owner and group 0; the name table's blank.
fn append(gpa: Allocator, out: *Bytes, name: []const u8, kind: enum { index, names, member }, data: []const u8) !void {
    var header: [60]u8 = @splat(' ');
    @memcpy(header[0..name.len], name);
    if (kind != .names) {
        header[16] = '0';
        header[28] = '0';
        header[34] = '0';
        @memcpy(header[40..][0..3], if (kind == .index) "0  " else "644");
    }
    _ = std.fmt.bufPrint(header[48..58], "{d}", .{data.len}) catch return error.UnsupportedArchive;
    header[58..60].* = "`\n".*;
    try out.appendSlice(gpa, &header);
    try out.appendSlice(gpa, data);
    if (data.len % 2 != 0) try out.append(gpa, '\n');
}

fn stripObject(gpa: Allocator, input: []const u8) ![]const u8 {
    const header = try block(input, 0, 64);
    if (!std.mem.eql(u8, header[0..7], "\x7fELF\x02\x01\x01") or get(u16, header, 16) != 1 or
        (get(u16, header, 18) != x86_64 and get(u16, header, 18) != aarch64) or get(u32, header, 20) != 1 or get(u64, header, 32) != 0 or
        get(u16, header, 54) != 0 or get(u16, header, 56) != 0 or
        get(u16, header, 52) != 64 or get(u16, header, 58) != 64) return error.UnsupportedElf;
    const count = get(u16, header, 60);
    const names_idx = get(u16, header, 62);
    if (count == 0 or count >= elf.SHN_LORESERVE or names_idx == 0 or names_idx >= count) return error.UnsupportedElf;
    const original = try block(input, get(u64, header, 40), @as(usize, count) * 64);
    if (!std.mem.allEqual(u8, shdr(original, 0), 0)) return error.UnsupportedElf;
    const table = try gpa.dupe(u8, original);
    const names_header = shdr(table, names_idx);
    if (get(u32, names_header, 4) != elf.SHT_STRTAB) return error.UnsupportedElf;
    const names = try contents(input, names_header);
    const removed = try gpa.alloc(bool, count);
    @memset(removed, false);
    for (1..count) |i| {
        const h = shdr(table, i);
        // Some section types carry extra indices in their payloads. Do not
        // pass through unfamiliar types (notably SHT_SYMTAB_SHNDX).
        switch (get(u32, h, 4)) {
            elf.SHT_NULL,
            elf.SHT_PROGBITS,
            elf.SHT_SYMTAB,
            elf.SHT_STRTAB,
            elf.SHT_RELA,
            elf.SHT_NOTE,
            elf.SHT_NOBITS,
            elf.SHT_REL,
            elf.SHT_INIT_ARRAY,
            elf.SHT_FINI_ARRAY,
            elf.SHT_GROUP,
            sht_llvm_addrsig,
            => {},
            0x70000001 => if (get(u16, header, 18) != x86_64) return error.UnsupportedElf, // X86_64_UNWIND
            else => return error.UnsupportedElf,
        }
        const name_offset = get(u32, h, 0);
        if (name_offset >= names.len) return error.InvalidElf;
        const end = std.mem.indexOfScalarPos(u8, names, name_offset, 0) orelse return error.InvalidElf;
        const name = names[name_offset..end];
        removed[i] = std.mem.startsWith(u8, name, ".debug_") or std.mem.startsWith(u8, name, ".zdebug_");
        if (removed[i] and get(u32, h, 4) != elf.SHT_PROGBITS) return error.UnsupportedElf;
    }
    for (1..count) |i| {
        const h = shdr(table, i);
        const kind = get(u32, h, 4);
        if (kind == elf.SHT_REL or kind == elf.SHT_RELA) {
            const target = get(u32, h, 44);
            if (target == 0 or target >= count) return error.InvalidElf;
            switch (get(u32, shdr(original, target), 4)) {
                elf.SHT_NULL, elf.SHT_REL, elf.SHT_RELA, elf.SHT_GROUP => return error.UnsupportedElf,
                else => {},
            }
            removed[i] = removed[target];
        }
        if (removed[i] and get(u64, h, 8) & (elf.SHF_ALLOC | elf.SHF_GROUP) != 0) return error.UnsupportedElf;
    }

    // Validate even objects with no debug: the archive contains both kinds.
    const rewrite = !std.mem.allEqual(bool, removed, false);
    var out: Bytes = .empty;
    if (rewrite) {
        try out.ensureTotalCapacity(gpa, input.len);
        try out.appendSlice(gpa, header);
    }
    for (1..count) |i| {
        const h = shdr(table, i);
        if (removed[i]) {
            @memset(h, 0); // Inactive SHT_NULL slot, not referenced by any kept section.
            continue;
        }
        const kind = get(u32, h, 4);
        const link = get(u32, h, 40);
        const info = get(u32, h, 44);
        if (link >= count or removed[link]) return error.UnsupportedElf;
        if (get(u64, h, 8) & elf.SHF_INFO_LINK != 0 and (info >= count or removed[info])) return error.UnsupportedElf;
        const data = if (kind == elf.SHT_NOBITS) &.{} else try contents(input, h);
        if (rewrite and kind != elf.SHT_NULL) {
            try pad(gpa, &out, get(u64, h, 48));
            put(u64, h, 24, out.items.len);
            try out.appendSlice(gpa, data);
        }
        if (kind == elf.SHT_SYMTAB) {
            if (get(u64, h, 56) != 24 or get(u32, shdr(original, link), 4) != elf.SHT_STRTAB or
                info == 0 or info > data.len / 24) return error.UnsupportedElf;
            try checkSymbols(data, if (rewrite) out.items[out.items.len - data.len ..] else null, removed);
        }
        // The seed's partial CRT link leaves an unlinked addrsig section
        // (sh_link=0); LLD ignores it. Keep its bytes but check live tables.
        const addrsig = kind == sht_llvm_addrsig and link != 0;
        if (kind == elf.SHT_REL or kind == elf.SHT_RELA or kind == elf.SHT_GROUP or addrsig) {
            // Use the original table: the new file offsets are written in place.
            const sym_header = shdr(original, link);
            if (get(u32, sym_header, 4) != elf.SHT_SYMTAB) return error.UnsupportedElf;
            const syms = try contents(input, sym_header);
            if (addrsig) {
                var reader: std.Io.Reader = .fixed(data);
                while (reader.seek < reader.end) {
                    const symbol = reader.takeLeb128(u32) catch return error.InvalidElf;
                    if (try debugSymbol(syms, symbol, removed)) return error.UnsupportedElf;
                }
            } else if (kind == elf.SHT_GROUP) {
                if (try debugSymbol(syms, info, removed)) return error.UnsupportedElf;
                if (get(u64, h, 56) != 4 or data.len < 8 or data.len % 4 != 0) return error.InvalidElf;
                var off: usize = 4; // The first word contains flags, not a section index.
                while (off < data.len) : (off += 4) {
                    const member = get(u32, data, off);
                    if (member == 0 or member >= count or removed[member]) return error.UnsupportedElf;
                }
            } else {
                const stride: usize = if (kind == elf.SHT_RELA) 24 else 16;
                if (get(u64, h, 56) != stride or data.len % stride != 0) return error.InvalidElf;
                var off: usize = 0;
                while (off < data.len) : (off += stride) {
                    if (try debugSymbol(syms, get(u32, data, off + 12), removed)) return error.UnsupportedElf;
                }
            }
        }
    }
    if (!rewrite) return input;
    try pad(gpa, &out, 8);
    put(u64, out.items, 40, out.items.len);
    try out.appendSlice(gpa, table);
    return out.items;
}

fn checkSymbols(syms: []const u8, output: ?[]u8, removed: []const bool) !void {
    if (syms.len % 24 != 0) return error.InvalidElf;
    var off: usize = 0;
    while (off < syms.len) : (off += 24) {
        const sym = syms[off..][0..24];
        const section = get(u16, sym, 6);
        if (section == elf.SHN_ABS or section == elf.SHN_COMMON) continue;
        if (section >= elf.SHN_LORESERVE) return error.UnsupportedElf; // Includes SHN_XINDEX.
        if (section >= removed.len) return error.InvalidElf;
        if (!removed[section]) continue;
        // Local only: a section's own, or an untyped one such as arm64's mapping symbol `$d`.
        if (sym[4] != elf.STT_SECTION and sym[4] != elf.STT_NOTYPE) return error.UnsupportedElf;
        // Keep the index occupied by a valid, anonymous local ABS symbol.
        const slot = (output orelse unreachable)[off..][0..24];
        @memset(slot, 0);
        put(u16, slot, 6, elf.SHN_ABS);
    }
}

fn debugSymbol(syms: []const u8, i: u32, removed: []const bool) !bool {
    if (i >= syms.len / 24) return error.InvalidElf;
    const section = get(u16, syms, @as(usize, i) * 24 + 6);
    return section < removed.len and removed[section];
}

fn shdr(table: anytype, i: usize) @TypeOf(table) {
    return table[64 * i ..][0..64];
}

fn contents(input: []const u8, header: []const u8) ![]const u8 {
    return block(input, get(u64, header, 24), get(u64, header, 32));
}

fn block(input: []const u8, off: u64, len: u64) ![]const u8 {
    if (off > input.len or len > input.len - off) return error.TruncatedInput;
    return input[@intCast(off)..][0..@intCast(len)];
}

fn pad(gpa: Allocator, out: *Bytes, alignment: u64) !void {
    if (alignment <= 1) return;
    if (!std.math.isPowerOfTwo(alignment) or alignment > 4096) return error.UnsupportedElf;
    const aligned = std.mem.alignForward(usize, out.items.len, @intCast(alignment));
    try out.appendNTimes(gpa, 0, aligned - out.items.len);
}

fn get(comptime T: type, bytes: []const u8, off: usize) T {
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .little);
}

fn put(comptime T: type, bytes: []u8, off: usize, value: T) void {
    std.mem.writeInt(T, bytes[off..][0..@sizeOf(T)], value, .little);
}

test "keep ELF indices and reject unsupported section references" {
    const names = "\x00.debug_info\x00";
    const table_offset = 64;
    const data_offset = table_offset + 64 * 5;
    var input: [data_offset + 48 + 8 + names.len + 1]u8 = @splat(0);
    input[0..7].* = "\x7fELF\x02\x01\x01".*;
    put(u16, &input, 16, 1);
    put(u16, &input, 18, 62);
    put(u32, &input, 20, 1);
    put(u64, &input, 40, table_offset);
    put(u16, &input, 52, 64);
    put(u16, &input, 58, 64);
    put(u16, &input, 60, 5);
    put(u16, &input, 62, 3);
    const table: []u8 = input[table_offset..data_offset];
    const symtab = shdr(table, 1);
    put(u32, symtab, 4, elf.SHT_SYMTAB);
    put(u64, symtab, 24, data_offset);
    put(u64, symtab, 32, 48);
    put(u32, symtab, 40, 3);
    put(u32, symtab, 44, 2);
    put(u64, symtab, 56, 24);
    const debug = shdr(table, 2);
    put(u32, debug, 0, 1);
    put(u32, debug, 4, elf.SHT_PROGBITS);
    put(u64, debug, 24, input.len - 1);
    put(u64, debug, 32, 1);
    const strtab = shdr(table, 3);
    put(u32, strtab, 4, elf.SHT_STRTAB);
    put(u64, strtab, 24, data_offset + 56);
    put(u64, strtab, 32, names.len);
    input[data_offset + 56 ..][0..names.len].* = names.*;
    input[data_offset + 24 + 4] = elf.STT_SECTION;
    put(u16, &input, data_offset + 24 + 6, 2);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try strip(a, &input);
    try std.testing.expectEqual(@as(u16, 3), get(u16, result, 62));
    try std.testing.expectEqual(@as(u16, 5), get(u16, result, 60));
    try std.testing.expectEqual(@as(u16, elf.SHN_ABS), get(u16, result, 64 + 24 + 6));
    const new_table = result[@intCast(get(u64, result, 40))..];
    try std.testing.expect(std.mem.allEqual(u8, shdr(new_table, 2), 0));

    // Neither the special st_shndx nor its companion section is understood.
    put(u16, &input, data_offset + 24 + 6, elf.SHN_HIRESERVE);
    try std.testing.expectError(error.UnsupportedElf, strip(a, &input));
    put(u16, &input, data_offset + 24 + 6, 2);
    const extra = shdr(table, 4);
    put(u32, extra, 4, elf.SHT_SYMTAB_SHNDX);
    try std.testing.expectError(error.UnsupportedElf, strip(a, &input));

    // Even if a producer forgot SHF_GROUP on a member, don't silently
    // retain a group that names an inactive section.
    put(u32, extra, 4, elf.SHT_GROUP);
    put(u64, extra, 24, data_offset + 48);
    put(u64, extra, 32, 8);
    put(u32, extra, 40, 1);
    put(u64, extra, 56, 4);
    put(u32, &input, data_offset + 52, 2);
    try std.testing.expectError(error.UnsupportedElf, strip(a, &input));
}

test "name archive members by their basenames and keep their bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "/cache/o/0123/a_long_member_nam.o";
    const short = "/cache/o/4567/s.o";
    const table = long ++ "/\n" ++ short ++ "/\n";
    // Two symbols, `x` in the long-named member and `y` in the other.
    const first = 8 + (60 + 16) + (60 + table.len + table.len % 2);
    const second = first + 60 + 4;
    var index: [16]u8 = undefined;
    std.mem.writeInt(u32, index[0..4], 2, .big);
    std.mem.writeInt(u32, index[4..8], first, .big);
    std.mem.writeInt(u32, index[8..12], second, .big);
    index[12..16].* = "x\x00y\x00".*;
    var input: Bytes = .empty;
    try input.appendSlice(a, "!<arch>\n");
    try append(a, &input, "/", .index, &index);
    try append(a, &input, "//", .names, table);
    try append(a, &input, "/0", .member, "xyz");
    try append(a, &input, std.fmt.comptimePrint("/{d}", .{long.len + 2}), .member, "data");

    const result = try archive(a, input.items, .keep);
    var expected: Bytes = .empty;
    try expected.appendSlice(a, "!<arch>\n");
    std.mem.writeInt(u32, index[4..8], 8 + (60 + 16) + (60 + 22), .big);
    std.mem.writeInt(u32, index[8..12], 8 + (60 + 16) + (60 + 22) + (60 + 4), .big);
    try append(a, &expected, "/", .index, &index);
    try append(a, &expected, "//", .names, "a_long_member_nam.o/\n\n");
    try append(a, &expected, "/0", .member, "xyz");
    try append(a, &expected, "s.o/", .member, "data");
    try std.testing.expectEqualSlices(u8, expected.items, result);
    const header = "s.o/            0           0     0     644     4         `\n";
    try std.testing.expectEqualStrings(header, result[result.len - 64 ..][0..60]);

    // An index offset that names no member.
    std.mem.writeInt(u32, input.items[8 + 60 + 4 ..][0..4], first + 2, .big);
    try std.testing.expectError(error.InvalidArchive, archive(a, input.items, .keep));
}

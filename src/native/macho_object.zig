//! Reader for the arm64 Mach-O relocatable files (`MH_OBJECT`) in a macOS install's archives,
//! as Zig's Clang writes them: file-format numbers stop here, and the binder sees Objects.
//!
//! A section split by its symbols (`MH_SUBSECTIONS_VIA_SYMBOLS`) is one image section per
//! piece from a symbol to the next, as Apple's linker splits it into atoms, so the static
//! linker keeps a function or a variable alone, as it keeps an ELF object's sections; a
//! symbol marked `N_ALT_ENTRY` starts none. Strings (`__cstring`) are one section whose
//! strings the linker keeps one by one; literals of 4, 8 or 16 bytes one section each. Unwind
//! tables (`__compact_unwind`, `__eh_frame`) and debug sections are left out: a written
//! program unwinds nothing, and its traces walk frame pointers. A C name loses Mach-O's `_`
//! (`_kova_alloc` binds as C's `kova_alloc`); another symbol name, as `section$start$…`,
//! keeps its spelling under the scope `Mach-O`.
const std = @import("std");
const macho = std.macho;
const image = @import("image.zig");
const input = @import("static_input.zig");
const Kind = @import("arm64/relocate.zig").Kind;
const pageOffset = @import("arm64/relocate.zig").pageOffset;
const relaxGotLoad = @import("arm64/relocate.zig").relaxGotLoad;
const Allocator = std.mem.Allocator;
pub const Error = input.ReadError;

/// What a Mach-O symbol name binds as.
pub fn name(spelling: [:0]const u8) image.Name {
    if (spelling.len != 0 and spelling[0] == '_') return input.cName(spelling[1..]);
    return .{ .scope = scope, .spelling = spelling };
}

/// The scope of a symbol name that isn't a C name.
pub const scope = "Mach-O";

fn int(comptime T: type, bytes: []const u8, off: usize) T {
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .little);
}

fn block(file: []const u8, off: u64, size: u64) Error![]const u8 {
    if (off > file.len or size > file.len - off) return error.InvalidObject;
    return file[@intCast(off)..][0..@intCast(size)];
}

const Section = struct {
    sectname: []const u8,
    segname: []const u8,
    addr: u64,
    size: usize,
    offset: u32,
    alignment: u32,
    reloff: u32,
    nreloc: u32,
    flags: u32,
    /// Where its pieces start, from 0, and the image section of the first; null for a
    /// section left out.
    starts: []usize = &.{},
    first: ?usize = null,

    fn kind(s: Section) u32 {
        return s.flags & macho.SECTION_TYPE;
    }

    /// The piece holding byte `offset`, as an index into `starts`. The end counts as the last's.
    fn piece(s: Section, offset: usize) usize {
        var lo: usize = 0;
        var hi = s.starts.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (s.starts[mid] <= offset) lo = mid else hi = mid;
        }
        return lo;
    }

    fn pieceEnd(s: Section, i: usize) usize {
        return if (i + 1 < s.starts.len) s.starts[i + 1] else s.size;
    }
};

/// `N_ALT_ENTRY`: a symbol inside another's code or data, which starts no piece of its own.
const alt_entry: u16 = 0x200;

pub const Nlist = struct { strx: u32, type: u8, sect: u8, desc: u16, value: u64 };

/// A 64-bit Mach-O file as its load commands lay it out: its header's flags, its sections and
/// its symbol table (none without `LC_SYMTAB`), each command, table and section header
/// checked against the file, so a malformed one is `error.InvalidObject`, never a read past
/// its end. What `read` links, and what the checks of a program's C names read
/// (`object_symbols.zig`).
pub const Parsed = struct {
    header: *const [@sizeOf(macho.mach_header_64)]u8,
    sections: []Section,
    nlists: []const Nlist,
    strings: []const u8,
};

pub fn parse(a: Allocator, file: []const u8) Error!Parsed {
    const header = try block(file, 0, @sizeOf(macho.mach_header_64));
    if (int(u32, header, 0) != macho.MH_MAGIC_64) return error.InvalidObject;
    const ncmds = int(u32, header, 16);
    const commands = try block(file, header.len, int(u32, header, 20));
    var sections: std.ArrayList(Section) = .empty;
    var symtab: ?[]const u8 = null;
    var at: usize = 0;
    for (0..ncmds) |_| {
        const size = int(u32, try block(commands, at, 8), 4);
        // A 64-bit file's commands are each a multiple of 8 bytes.
        if (size < 8 or size % 8 != 0) return error.InvalidObject;
        const cmd = try block(commands, at, size);
        switch (int(u32, cmd, 0)) {
            @backingInt(macho.LC.SEGMENT_64) => {
                const nsects = int(u32, try block(cmd, 0, 72), 64);
                const raw = try block(cmd, 72, @as(u64, nsects) * 80);
                for (0..nsects) |k| {
                    const s = raw[k * 80 ..][0..80];
                    try sections.append(a, .{
                        .sectname = std.mem.sliceTo(s[0..16], 0),
                        .segname = std.mem.sliceTo(s[16..32], 0),
                        .addr = int(u64, s, 32),
                        .size = std.math.cast(usize, int(u64, s, 40)) orelse return error.InvalidObject,
                        .offset = int(u32, s, 48),
                        .alignment = int(u32, s, 52),
                        .reloff = int(u32, s, 56),
                        .nreloc = int(u32, s, 60),
                        .flags = int(u32, s, 64),
                    });
                }
            },
            @backingInt(macho.LC.SYMTAB) => symtab = try block(cmd, 0, 24),
            else => {},
        }
        at += size;
    }
    const st = symtab orelse return .{ .header = header[0..32], .sections = sections.items, .nlists = &.{}, .strings = &.{} };
    const strings = try block(file, int(u32, st, 16), int(u32, st, 20));
    const raw_symbols = try block(file, int(u32, st, 8), @as(u64, int(u32, st, 12)) * 16);
    const nlists = try a.alloc(Nlist, raw_symbols.len / 16);
    for (nlists, 0..) |*n, i| {
        const b = raw_symbols[i * 16 ..][0..16];
        n.* = .{ .strx = int(u32, b, 0), .type = b[4], .sect = b[5], .desc = int(u16, b, 6), .value = int(u64, b, 8) };
    }
    return .{ .header = header[0..32], .sections = sections.items, .nlists = nlists, .strings = strings };
}

/// The name at `strx` of `strings`, a symbol's.
pub fn spellingAt(strings: []const u8, strx: u32) Error![:0]const u8 {
    if (strx >= strings.len) return error.InvalidObject;
    const end = std.mem.indexOfScalarPos(u8, strings, strx, 0) orelse return error.InvalidObject;
    return strings[strx..end :0];
}

/// Sections borrow file bytes; records are allocated in the link arena.
pub fn read(a: Allocator, file: []const u8) Error!input.Object {
    const parsed = try parse(a, file);
    const header = parsed.header;
    if (int(u32, header, 4) != macho.CPU_TYPE_ARM64 or int(u32, header, 12) != macho.MH_OBJECT) return error.InvalidObject;
    const subsections = int(u32, header, 24) & macho.MH_SUBSECTIONS_VIA_SYMBOLS != 0;
    const sections = parsed.sections;
    const nlists = parsed.nlists;
    const strings = parsed.strings;

    // Each kept section's pieces: from its start and each symbol in it.
    var images: std.ArrayList(image.Section) = .empty;
    var metadata: std.ArrayList(input.Section) = .empty;
    for (sections, 1..) |*s, ordinal| {
        const kind = s.kind();
        if (s.size == 0 or s.flags & macho.S_ATTR_DEBUG != 0 or std.mem.eql(u8, s.segname, "__LD") or
            (std.mem.eql(u8, s.segname, "__TEXT") and std.mem.eql(u8, s.sectname, "__eh_frame"))) continue;
        const zero = kind == macho.S_ZEROFILL or kind == macho.S_THREAD_LOCAL_ZEROFILL;
        // Any other kind is refused, split or not: its contents mean more than their bytes.
        const splittable = switch (kind) {
            macho.S_REGULAR, macho.S_ZEROFILL, macho.S_THREAD_LOCAL_REGULAR, macho.S_THREAD_LOCAL_ZEROFILL, macho.S_THREAD_LOCAL_VARIABLES => true,
            macho.S_CSTRING_LITERALS, macho.S_4BYTE_LITERALS, macho.S_8BYTE_LITERALS, macho.S_16BYTE_LITERALS, macho.S_MOD_INIT_FUNC_POINTERS => false,
            else => return error.UnsupportedObject,
        };
        const split = subsections and splittable;
        if (s.alignment > 15) return error.InvalidObject;
        var starts: std.ArrayList(usize) = .empty;
        try starts.append(a, 0);
        if (split) for (nlists) |n| {
            if (n.type & macho.N_STAB != 0 or n.type & macho.N_TYPE != macho.N_SECT or n.sect != ordinal or n.desc & alt_entry != 0) continue;
            if (n.value < s.addr or n.value - s.addr > s.size) return error.InvalidObject;
            const offset: usize = @intCast(n.value - s.addr);
            if (offset != 0 and offset != s.size) try starts.append(a, offset);
        };
        std.mem.sort(usize, starts.items, {}, std.sort.asc(usize));
        s.starts = try dedupe(a, starts.items);
        s.first = images.items.len;
        const code = s.flags & (macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS) != 0;
        const thread_local = kind == macho.S_THREAD_LOCAL_REGULAR or kind == macho.S_THREAD_LOCAL_ZEROFILL;
        const descriptors = kind == macho.S_THREAD_LOCAL_VARIABLES;
        const read_only = std.mem.eql(u8, s.segname, "__TEXT") or std.mem.eql(u8, s.segname, "__DATA_CONST") or
            (std.mem.eql(u8, s.segname, "__DATA") and std.mem.eql(u8, s.sectname, "__const"));
        if (code and (zero or thread_local or descriptors or !std.mem.eql(u8, s.segname, "__TEXT"))) return error.UnsupportedObject;
        const bytes = if (zero) &.{} else try block(file, s.offset, s.size);
        for (s.starts, 0..) |start, i| {
            const end = s.pieceEnd(i);
            const section_alignment = @as(usize, 1) << @intCast(s.alignment);
            // A piece keeps the alignment its offset in the section had, up to the section's.
            var alignment = if (start == 0) section_alignment else @min(section_alignment, @as(usize, 1) << @intCast(@ctz(start)));
            // `dyld` writes a descriptor's pointer, whatever the object's alignment says.
            if (descriptors) alignment = @max(alignment, 8);
            try images.append(a, .{
                .permissions = if (code) .code else if (read_only and !thread_local and !descriptors) .read_only else .writable,
                .alignment = .fromByteUnits(alignment),
                .bytes = if (zero) &.{} else bytes[start..end],
                .zero_fill = if (zero) end - start else 0,
                .storage = if (thread_local) .thread_local else .ordinary,
            });
            if (kind == macho.S_MOD_INIT_FUNC_POINTERS and (read_only or s.size % 8 != 0)) return error.InvalidObject;
            try metadata.append(a, .{
                .retain = s.flags & macho.S_ATTR_NO_DEAD_STRIP != 0,
                .array = if (kind == macho.S_MOD_INIT_FUNC_POINTERS) .{ .kind = .init } else null,
                .string_unit = if (kind == macho.S_CSTRING_LITERALS) 1 else null,
                .thread_descriptors = descriptors,
            });
        }
    }

    // A symbol for each nlist entry, in order, so a relocation's index is its own; then one
    // per piece a relocation names by its section, made when first needed.
    var symbols: std.ArrayList(image.Symbol) = try .initCapacity(a, nlists.len);
    var properties: std.ArrayList(input.Symbol) = try .initCapacity(a, nlists.len);
    for (nlists) |n| {
        const spelling = try spellingAt(strings, n.strx);
        var sym: image.Symbol = .{ .linkage = .{ .imported = input.cName("") } };
        var prop: input.Symbol = .{ .value = .omitted };
        const external = n.type & macho.N_EXT != 0;
        if (n.type & macho.N_STAB == 0) switch (n.type & macho.N_TYPE) {
            macho.N_UNDF => if (external) {
                if (n.value != 0) return error.UnsupportedObject; // a common symbol
                sym.linkage = .{ .imported = name(spelling) };
                prop = .{ .weak = n.desc & macho.N_WEAK_REF != 0 };
            },
            macho.N_ABS => {
                if (external) sym.linkage = .{ .imported = name(spelling) };
                prop.value = .{ .absolute = std.math.cast(usize, n.value) orelse return error.InvalidObject };
            },
            macho.N_SECT => {
                if (n.sect == 0 or n.sect > sections.len) return error.InvalidObject;
                const s = sections[n.sect - 1];
                if (s.first) |first| {
                    if (n.value < s.addr or n.value - s.addr > s.size) return error.InvalidObject;
                    const offset: usize = @intCast(n.value - s.addr);
                    const i = s.piece(offset);
                    const start = s.starts[i];
                    const index = first + i;
                    // A string's symbol has no size: the linker keeps the string it points to.
                    const size = if (s.kind() == macho.S_CSTRING_LITERALS) 0 else s.pieceEnd(i) - offset;
                    const r: image.Range = .{ .section = index, .offset = offset - start, .size = size };
                    // Kept whether or not anything reaches it (`__attribute__((used))`).
                    if (n.desc & macho.N_NO_DEAD_STRIP != 0) metadata.items[index].retain = true;
                    sym.storage = images.items[index].storage;
                    sym.linkage = if (external) .{ .global = .{ .name = name(spelling), .range = r } } else .{ .local = r };
                    // `l…` and `L…` are the assembler's own labels, which no table shows.
                    const private = spelling.len == 0 or spelling[0] == 'l' or spelling[0] == 'L';
                    prop = .{
                        .weak = n.desc & macho.N_WEAK_DEF != 0,
                        .debug = if (private) null else .{ .name = spelling, .kind = if (sym.storage == .thread_local)
                            .tls
                        else if (images.items[index].permissions == .code) .function else .object },
                    };
                }
            },
            else => return error.UnsupportedObject, // N_INDR, N_PBUD
        };
        symbols.appendAssumeCapacity(sym);
        properties.appendAssumeCapacity(prop);
    }

    var fixups: std.ArrayList(image.Fixup) = .empty;
    var refused: ?[:0]const u8 = null;
    const anchors = try a.alloc(?usize, images.items.len);
    @memset(anchors, null);
    for (sections) |s| {
        const first = s.first orelse continue;
        const entries = try block(file, s.reloff, @as(u64, s.nreloc) * 8);
        var addend: ?i64 = null;
        var subtrahend: ?u32 = null;
        var k: usize = 0;
        while (k < entries.len) : (k += 8) {
            const address = int(u32, entries, k);
            const info = int(u32, entries, k + 4);
            const symbolnum: u24 = @truncate(info);
            const pcrel = info >> 24 & 1 == 1;
            const length: u2 = @truncate(info >> 25);
            const external = info >> 27 & 1 == 1;
            const kind = std.enums.fromInt(macho.reloc_type_arm64, info >> 28) orelse return error.UnsupportedObject;
            if (address & 0x80000000 != 0) return error.UnsupportedObject; // scattered
            switch (kind) {
                .ARM64_RELOC_ADDEND => {
                    addend = @as(i24, @bitCast(symbolnum));
                    continue;
                },
                .ARM64_RELOC_SUBTRACTOR => {
                    if (!external or symbolnum >= symbols.items.len) return error.InvalidObject;
                    subtrahend = symbolnum;
                    continue;
                },
                else => {},
            }
            defer addend = null;
            defer subtrahend = null;
            const width: usize = if (length == 3) 8 else 4;
            if (length < 2 or address > s.size or width > s.size - address) return error.InvalidObject;
            const i = s.piece(address);
            const section = first + i;
            const offset = address - s.starts[i];
            if (width > s.pieceEnd(i) - address) return error.InvalidObject;
            const field = images.items[section].bytes;
            const word: u32 = if (field.len >= offset + 4) int(u32, field, offset) else 0;
            var fix: image.Fixup = .{ .section = section, .offset = offset, .symbol = symbolnum, .kind = undefined, .addend = addend orelse 0 };
            if (!external) {
                // A pointer whose bytes hold the target's address, in the section numbered.
                if (kind != .ARM64_RELOC_UNSIGNED or length != 3 or symbolnum == 0 or symbolnum > sections.len) {
                    if (refused == null) refused = try std.fmt.allocPrintSentinel(a, "{t} by section", .{kind}, 0);
                    continue;
                }
                const into = sections[symbolnum - 1];
                const into_first = into.first orelse return error.UnsupportedObject;
                const target = int(u64, field, offset);
                if (target < into.addr or target - into.addr > into.size) return error.InvalidObject;
                const target_offset: usize = @intCast(target - into.addr);
                const piece = into.piece(target_offset);
                const anchor = &anchors[into_first + piece];
                if (anchor.* == null) {
                    anchor.* = symbols.items.len;
                    try symbols.append(a, .{ .storage = images.items[into_first + piece].storage, .linkage = .{ .local = .{ .section = into_first + piece, .size = 0 } } });
                    try properties.append(a, .{});
                }
                fix.symbol = anchor.*.?;
                fix.addend = @intCast(target_offset - into.starts[piece]);
                fix.kind = Kind.abs64.tag();
                try fixups.append(a, fix);
                continue;
            }
            if (symbolnum >= nlists.len) return error.InvalidObject;
            const mapped: ?Kind = switch (kind) {
                .ARM64_RELOC_UNSIGNED => unsigned: {
                    if (pcrel or addend != null) return error.InvalidObject;
                    const value: i64 = if (length == 3) int(i64, field, offset) else int(i32, field, offset);
                    fix.addend = value;
                    const b = subtrahend orelse break :unsigned @as(?Kind, if (length == 3) .abs64 else .abs32);
                    // `A - B + value`, with B in the field's own piece: the field's distance from A.
                    const r = symbols.items[b].range() orelse break :unsigned null;
                    if (r.section != section) break :unsigned null;
                    fix.addend = value + @as(i64, @intCast(offset)) - @as(i64, @intCast(r.offset));
                    break :unsigned @as(?Kind, if (length == 3) .prel64 else .prel32);
                },
                .ARM64_RELOC_BRANCH26 => if (word & 0x7c000000 == 0x14000000) @as(?Kind, .call26) else null,
                .ARM64_RELOC_PAGE21 => if (word & 0x9f000000 == 0x90000000) @as(?Kind, .adr_prel_pg_hi21) else null,
                .ARM64_RELOC_PAGEOFF12 => pageOffset(word),
                .ARM64_RELOC_GOT_LOAD_PAGE21 => if (word & 0x9f000000 == 0x90000000) @as(?Kind, .got_load_page21) else null,
                .ARM64_RELOC_GOT_LOAD_PAGEOFF12 => if (relaxGotLoad(word) != null) @as(?Kind, .got_load_pageoff12) else null,
                .ARM64_RELOC_TLVP_LOAD_PAGE21 => if (word & 0x9f000000 == 0x90000000) @as(?Kind, .tlvp_load_page21) else null,
                .ARM64_RELOC_TLVP_LOAD_PAGEOFF12 => if (relaxGotLoad(word) != null) @as(?Kind, .tlvp_load_pageoff12) else null,
                else => null,
            };
            fix.kind = (mapped orelse {
                // Refused when the object is linked, by name.
                if (refused == null) refused = if (subtrahend != null) "ARM64_RELOC_SUBTRACTOR" else try std.fmt.allocPrintSentinel(a, "{t}", .{kind}, 0);
                continue;
            }).tag();
            if (fix.kind != Kind.abs64.tag() and fix.kind != Kind.abs32.tag() and fix.kind != Kind.prel32.tag() and fix.kind != Kind.prel64.tag()) {
                if (!pcrel and (kind == .ARM64_RELOC_BRANCH26 or kind == .ARM64_RELOC_PAGE21)) return error.InvalidObject;
                if (images.items[section].permissions != .code) return error.UnsupportedObject;
            }
            try fixups.append(a, fix);
        }
        if (addend != null or subtrahend != null) return error.InvalidObject;
    }
    return .{
        .fragment = .{ .sections = images.items, .symbols = symbols.items, .fixups = fixups.items },
        .sections = metadata.items,
        .symbols = properties.items,
        .refused = refused,
    };
}

fn dedupe(a: Allocator, sorted: []const usize) Allocator.Error![]usize {
    var out: std.ArrayList(usize) = try .initCapacity(a, sorted.len);
    for (sorted) |x| if (out.items.len == 0 or out.items[out.items.len - 1] != x) out.appendAssumeCapacity(x);
    return out.items;
}

//! Static Linux ELF writer, for x86-64 and arm64. The image owns no ELF layout, and this
//! writer never resolves a name through the compiler process.
const std = @import("std");
const elf = std.elf;
const Ehdr = elf.Elf64.Ehdr;
const Phdr = elf.Elf64.Phdr;
const Shdr = elf.Elf64.Shdr;
const Sym = elf.Elf64.Sym;
const elf_names = @import("elf_names.zig");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const target = @import("machine.zig");
const reloc = @import("x86_64/relocate.zig");
const arm64_reloc = @import("arm64/relocate.zig");
const Error = target.FileError;

const base = 0x400000;
const branch_span = 128 << 20;
// The first load contains the headers (which Linux needs mapped for auxv).
// Loads use disjoint virtual pages; their file ranges need not start on new pages.
const order: []const image.Permissions = &.{ .read_only, .code, .writable };
const Stack: Phdr = .{
    .type = elf.PT.GNU_STACK,
    .flags = .{ .R = true, .W = true },
    .offset = 0,
    .vaddr = 0,
    .paddr = 0,
    .filesz = 0,
    .memsz = 0,
    .@"align" = 16,
};

const layout_mod = @import("static_layout.zig");
const Layout = layout_mod.Layout;
const Segment = layout_mod.Segment;
const binding = @import("static_bind.zig");
const add = layout_mod.add;
const alignUp = layout_mod.alignUp;

/// A load per permission: the headers and read-only data, the code, then writable data.
pub const format: layout_mod.Format = .{
    .base = base,
    .segments = &.{
        .{ .classes = &.{.read_only} },
        .{ .classes = &.{.code} },
        .{ .classes = &.{.writable}, .optional = true },
    },
};

fn loadHeader(s: Segment, perm: image.Permissions, page: usize) Phdr {
    return .{
        .type = .LOAD,
        .flags = .{ .R = true, .X = perm == .code, .W = perm == .writable },
        .offset = s.file,
        .vaddr = s.addr,
        .paddr = s.addr,
        .filesz = s.backed,
        .memsz = s.size,
        .@"align" = @max(page, s.alignment),
    };
}

fn tlsHeader(t: layout_mod.Tls, seg: Segment) Phdr {
    return .{
        .type = .TLS,
        .flags = .{ .R = true },
        .offset = seg.file + t.offset,
        .vaddr = seg.addr + t.offset,
        .paddr = seg.addr + t.offset,
        .filesz = t.backed,
        .memsz = t.size,
        .@"align" = t.alignment,
    };
}

/// ELF applies every fixup as the architecture encodes it.
const Plain = struct {
    pub fn apply(_: Plain, _: *const Layout, _: binding.Bound, _: Layout.Field) Error!bool {
        return false;
    }
};

// Debug sections are appended after all file-backed loads. They describe the
// existing layout; they do not participate in placement, reachability or fixups.
// A new section, or a new order, goes in `elf_written.sections` too.
const DebugTable = struct {
    sections: std.ArrayList(Shdr) = .empty,
    locals: std.ArrayList(Sym) = .empty,
    globals: std.ArrayList(Sym) = .empty,
    names: std.Io.Writer.Allocating,
    section_names: std.Io.Writer.Allocating,
    offset: usize = 0,
    shoff: usize = 0,
    shstrndx: u16 = 0,

    fn section(d: *DebugTable, a: Allocator, name: []const u8, sh: Shdr) Error!u16 {
        var h = sh;
        h.name = std.math.cast(u32, d.section_names.written().len) orelse return error.InvalidImage;
        d.section_names.writer.writeAll(name) catch return error.OutOfMemory;
        d.section_names.writer.writeByte(0) catch return error.OutOfMemory;
        const index: u16 = @intCast(d.sections.items.len);
        try d.sections.append(a, h);
        return index;
    }

    fn loadSection(d: *DebugTable, a: Allocator, name: []const u8, seg: Segment, start: usize, end: usize, kind: elf.SHT, flags: elf.SHF) Error!u16 {
        // These are aggregate ranges: alignment is limited by the actual
        // start, e.g. .rodata follows the headers and .tbss follows .tdata.
        const alignment = @min(seg.alignment, @as(usize, 1) << @intCast(@ctz(seg.addr + start)));
        return d.section(a, name, .{
            .name = 0,
            .type = kind,
            .flags = .{ .shf = flags },
            .addr = seg.addr + start,
            .offset = seg.file + start,
            .size = end - start,
            .link = 0,
            .info = 0,
            .addralign = alignment,
            .entsize = 0,
        });
    }

    fn init(a: Allocator, layout: Layout, bound: binding.Bound, generated: usize, headers: usize, end: usize) Error!DebugTable {
        var d: DebugTable = .{ .names = .init(a), .section_names = .init(a), .offset = try alignUp(end, 8) };
        try d.sections.append(a, std.mem.zeroes(Shdr));
        try d.locals.append(a, std.mem.zeroes(Sym));
        d.names.writer.writeByte(0) catch return error.OutOfMemory;
        d.section_names.writer.writeByte(0) catch return error.OutOfMemory;
        const ro = layout.segmentOf(.read_only).?.*;
        const rx = layout.segmentOf(.code).?.*;
        const rw = layout.segmentOf(.writable).?.*;
        const rodata = try d.loadSection(a, ".rodata", ro, headers, ro.size, .PROGBITS, .{ .ALLOC = true });
        const text = try d.loadSection(a, ".text", rx, 0, rx.size, .PROGBITS, .{ .ALLOC = true, .EXECINSTR = true });
        const rw_flags: elf.SHF = .{ .ALLOC = true, .WRITE = true };
        const tls_flags: elf.SHF = .{ .ALLOC = true, .WRITE = true, .TLS = true };
        var visitor: Symbols = .{ .a = a, .d = &d, .rodata = rodata, .text = text };
        if (rw.present) {
            const data_end = if (layout.tls) |tls| @min(tls.offset, rw.backed) else rw.backed;
            visitor.data = try d.loadSection(a, ".data", rw, 0, data_end, .PROGBITS, rw_flags);
            var bss_start = rw.backed;
            if (layout.tls) |tls| {
                visitor.tdata = try d.loadSection(a, ".tdata", rw, tls.offset, tls.offset + tls.backed, .PROGBITS, tls_flags);
                visitor.tbss = try d.loadSection(a, ".tbss", rw, tls.offset + tls.backed, tls.offset + tls.size, .NOBITS, tls_flags);
                bss_start = tls.offset + tls.size;
            }
            visitor.bss = try d.loadSection(a, ".bss", rw, bss_start, rw.size, .NOBITS, rw_flags);
        }
        try layout.symbols(bound, generated, &visitor);
        const section_end = try add(d.offset, (d.locals.items.len + d.globals.items.len) * @sizeOf(Sym));
        const strings_end = try add(section_end, d.names.written().len);
        const symtab: Shdr = .{
            .name = 0,
            .type = .SYMTAB,
            .flags = .{ .shf = .{} },
            .addr = 0,
            .offset = d.offset,
            .size = section_end - d.offset,
            .link = @intCast(d.sections.items.len + 1),
            .info = std.math.cast(u32, d.locals.items.len) orelse return error.InvalidImage,
            .addralign = 8,
            .entsize = @sizeOf(Sym),
        };
        _ = try d.section(a, ".symtab", symtab);
        const strtab: Shdr = .{
            .name = 0,
            .type = .STRTAB,
            .flags = .{ .shf = .{} },
            .addr = 0,
            .offset = section_end,
            .size = d.names.written().len,
            .link = 0,
            .info = 0,
            .addralign = 1,
            .entsize = 0,
        };
        _ = try d.section(a, ".strtab", strtab);
        var shstrtab = strtab;
        shstrtab.offset = strings_end;
        d.shstrndx = try d.section(a, ".shstrtab", shstrtab);
        d.sections.items[d.shstrndx].size = d.section_names.written().len;
        d.shoff = try alignUp(try add(strings_end, d.section_names.written().len), 8);
        return d;
    }

    const Symbols = struct {
        a: Allocator,
        d: *DebugTable,
        rodata: u16,
        text: u16,
        data: u16 = 0,
        bss: u16 = 0,
        tdata: u16 = 0,
        tbss: u16 = 0,

        pub fn symbol(v: *Symbols, sym: layout_mod.Symbol) Error!void {
            const d = v.d;
            var shndx: u16 = elf.SHN_ABS;
            var value: usize = undefined;
            switch (sym.at) {
                .placed => |at| {
                    shndx = switch (at.class) {
                        .read_only => v.rodata,
                        .code => v.text,
                        .writable => if (at.thread_offset != null) (if (at.zero_fill) v.tbss else v.tdata) else (if (at.zero_fill) v.bss else v.data),
                        .relro, .thread_descriptors => return error.InvalidImage,
                    };
                    value = at.thread_offset orelse at.address;
                },
                .absolute => |x| value = x,
            }
            const str = std.math.cast(u32, d.names.written().len) orelse return error.InvalidImage;
            const w = &d.names.writer;
            (switch (sym.name) {
                .raw => |raw| w.writeAll(raw),
                .name => |named| elf_names.write(w, named),
                .helper => |h| helper: {
                    try elf_names.write(w, h.parent);
                    break :helper w.print("${s}.{d}", .{ h.role, h.symbol });
                },
                .anonymous => |h| w.print("{s}.{d}.{d}", .{ h.role, h.fragment, h.symbol }),
            }) catch return error.OutOfMemory;
            w.writeByte(0) catch return error.OutOfMemory;
            const bind: elf.STB = if (sym.local) .LOCAL else if (sym.weak) .WEAK else .GLOBAL;
            const table = if (sym.local) &d.locals else &d.globals;
            try table.append(v.a, .{
                .name = str,
                .info = .{ .type = switch (sym.kind) {
                    .unspecified => .NOTYPE,
                    .object => .OBJECT,
                    .function => .FUNC,
                    .tls => .TLS,
                }, .bind = bind },
                .other = .{ .visibility = .DEFAULT },
                .shndx = shndx,
                .value = value,
                .size = sym.size,
            });
        }
    };

    fn write(d: DebugTable, out: *std.Io.Writer, end: usize) Error!void {
        try out.splatByteAll(0, d.offset - end);
        for (d.locals.items) |sym| try out.writeStruct(sym, .little);
        for (d.globals.items) |sym| try out.writeStruct(sym, .little);
        try out.writeAll(d.names.writer.buffered());
        try out.writeAll(d.section_names.writer.buffered());
        const names = d.sections.items[d.shstrndx];
        try out.splatByteAll(0, d.shoff - names.offset - names.size);
        for (d.sections.items) |sh| try out.writeStruct(sh, .little);
    }
};

pub fn write(a: Allocator, program: target.FileProgram, out: *std.Io.Writer) Error!?target.LinkIssue {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    var linked = switch (try layout_mod.keep(work, program, format)) {
        .issue => |issue| return issue,
        .linked => |l| l,
    };
    const layout = &linked.layout;
    const bound = linked.bound;
    const has_rw = layout.segmentOf(.writable).?.present;
    const phnum: u16 = @as(u16, if (has_rw) 4 else 3) + @intFromBool(layout.tls != null);
    const perms = order[0..if (has_rw) order.len else order.len - 1];
    const headers = @sizeOf(Ehdr) + @sizeOf(Phdr) * @as(usize, phnum);
    try layout.arrange(bound, headers);
    // A direct arm64 branch spans ±128 MiB; no veneers bridge a longer one.
    const code = layout.segmentOf(.code).?.size;
    if (layout.arch == .arm64 and code > branch_span) return .{ .branch_range = code };
    try layout.allocate(work);
    try layout.fill(bound, Plain{});
    var end = headers;
    for (layout.segments) |seg| {
        if (seg.present and seg.backed != 0) end = seg.file + seg.backed;
    }
    const debug = if (program.symbols) try DebugTable.init(work, layout.*, bound, program.image.fragments.len, headers, end) else null;
    const header: Ehdr = .{
        .ident = .{ .class = .@"64", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
        .type = .EXEC,
        .machine = switch (layout.arch) {
            .x86_64 => .X86_64,
            .arm64 => .AARCH64,
        },
        .version = 1,
        .entry = layout.address(bound, linked.entry).address,
        .phoff = @sizeOf(Ehdr),
        .phnum = phnum,
        .ehsize = @sizeOf(Ehdr),
        .phentsize = @sizeOf(Phdr),
        .flags = @bitCast(@as(u32, 0)),
        .shoff = if (debug) |d| d.shoff else 0,
        .shentsize = if (debug != null) @sizeOf(Shdr) else 0,
        .shnum = if (debug) |d| @intCast(d.sections.items.len) else 0,
        .shstrndx = if (debug) |d| d.shstrndx else 0,
    };
    try out.writeStruct(header, .little);
    for (perms, layout.segments[0..perms.len]) |perm, seg| try out.writeStruct(loadHeader(seg, perm, layout.page), .little);
    if (layout.tls) |tls| try out.writeStruct(tlsHeader(tls, layout.segmentOf(.writable).?.*), .little);
    try out.writeStruct(Stack, .little);
    var written = headers;
    for (perms, layout.segments[0..perms.len]) |perm, seg| {
        if (seg.backed == 0) continue;
        const skip = if (perm == .read_only) headers else 0;
        try out.splatByteAll(0, seg.file + skip - written);
        try out.writeAll(seg.bytes[skip..]);
        written = seg.file + seg.backed;
    }
    if (debug) |d| try d.write(out, written);
    return null;
}

const answer: image.Name = .{ .scope = "fixture", .spelling = "answer" };
const fixture_code = [_]u8{
    0x0f, 0xb6, 0x3d, 0, 0, 0, 0, // movzx edi, byte ptr [rip + answer + 1]
    0x03, 0x3d, 0, 0, 0, 0, // add edi, dword ptr [rip + bss]
    0xb8, 60, 0, 0, 0, // mov eax, SYS_exit
    0x0f, 0x05, // syscall
};
const fixture = target.FileProgram{ .target = .x86_64_linux_gnu, .image = .{
    .entry = .{ .fragment = 0, .symbol = 0 },
    .fragments = &.{
        .{
            .sections = &.{.{ .permissions = .code, .alignment = .@"16", .bytes = &fixture_code }},
            .symbols = &.{
                .{ .linkage = .{ .local = .{ .section = 0, .size = fixture_code.len } } },
                .{ .linkage = .{ .imported = answer } },
                .{ .linkage = .{ .imported = .{ .scope = "fixture", .spelling = "data" } } },
            },
            .fixups = &.{
                .{ .section = 0, .offset = 3, .symbol = 1, .kind = reloc.Kind.rel32.tag(), .addend = -3 },
                .{ .section = 0, .offset = 9, .symbol = 2, .kind = reloc.Kind.rel32.tag(), .addend = 4096 - 4 },
            },
        },
        .{
            .sections = &.{
                .{ .permissions = .read_only, .bytes = &.{ 0, 42, 0 } },
                .{ .permissions = .writable, .alignment = .fromByteUnits(8192), .bytes = &.{0xa5}, .zero_fill = 8192 },
            },
            .symbols = &.{
                .{ .linkage = .{ .exported = .{ .name = answer, .range = .{ .section = 0, .size = 3 } } } },
                .{ .linkage = .{ .global = .{ .name = .{ .scope = "fixture", .spelling = "data" }, .range = .{ .section = 1, .size = 8193 } } } },
            },
            .fixups = &.{.{ .section = 1, .offset = 1, .symbol = 0, .kind = reloc.Kind.abs64.tag(), .addend = 2 }},
        },
    },
} };

test "static ELF bytes match readelf and objdump; the Linux kernel runs it" {
    const t = std.testing;
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try fixture.target.fileWriter()(t.allocator, fixture, &file.writer));
    const bytes = file.written();
    try t.expectEqual(0x2009, bytes.len);
    // readelf -Whl: ELF64 little endian EXEC x86-64; entry 0x401130,
    // phoff 64, phentsize 56, phnum 4; no section headers.
    try t.expectEqualSlices(u8, "\x7fELF\x02\x01\x01", bytes[0..7]);
    try t.expectEqual(2, std.mem.readInt(u16, bytes[16..18], .little));
    try t.expectEqual(62, std.mem.readInt(u16, bytes[18..20], .little));
    try t.expectEqual(0x401130, std.mem.readInt(u64, bytes[24..32], .little));
    try t.expectEqual(64, std.mem.readInt(u64, bytes[32..40], .little));
    try t.expectEqual(0, std.mem.readInt(u64, bytes[40..48], .little));
    try t.expectEqual(56, std.mem.readInt(u16, bytes[54..56], .little));
    try t.expectEqual(4, std.mem.readInt(u16, bytes[56..58], .little));
    // Type, flags, offset, vaddr, paddr, filesz, memsz, align.
    const phdrs = [_][7]u64{
        .{ 1, 4, 0, 0x400000, 0x123, 0x123, 0x1000 }, // LOAD R (headers and answer)
        .{ 1, 5, 0x130, 0x401130, 0x14, 0x14, 0x1000 }, // LOAD R E
        .{ 1, 6, 0x2000, 0x402000, 9, 0x2001, 0x2000 }, // LOAD RW (BSS)
        .{ 0x6474e551, 6, 0, 0, 0, 0, 16 }, // GNU_STACK RW
    };
    for (phdrs, 0..) |want, i| {
        const got = bytes[64 + i * 56 ..][0..56];
        const actual = [_]u64{
            std.mem.readInt(u32, got[0..4], .little),   std.mem.readInt(u32, got[4..8], .little),
            std.mem.readInt(u64, got[8..16], .little),  std.mem.readInt(u64, got[16..24], .little),
            std.mem.readInt(u64, got[32..40], .little), std.mem.readInt(u64, got[40..48], .little),
            std.mem.readInt(u64, got[48..56], .little),
        };
        try t.expectEqual(want, actual);
        try t.expectEqual(want[3], std.mem.readInt(u64, got[24..32], .little));
    }
    try t.expectEqualSlices(u8, &.{ 0, 42, 0 }, bytes[0x120..0x123]);
    // objdump -D -b binary -mi386:x86-64 --adjust-vma=0x401130 on the RX bytes:
    // 401130: 0f b6 3d ea ef ff ff  movzbl -0x1016(%rip),%edi # 400121
    // 401137: 03 3d c3 1e 00 00     add    0x1ec3(%rip),%edi # 403000
    try t.expectEqualSlices(u8, &.{ 0x0f, 0xb6, 0x3d, 0xea, 0xef, 0xff, 0xff, 0x03, 0x3d, 0xc3, 0x1e, 0, 0, 0xb8, 60, 0, 0, 0, 0x0f, 0x05 }, bytes[0x130..0x144]);
    try t.expectEqual(0xa5, bytes[0x2000]);
    try t.expectEqual(0x400122, std.mem.readInt(u64, bytes[0x2001..0x2009], .little));

    if (@import("../host/target.zig").target.eql(.x86_64_linux)) {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(t.io, .{ .sub_path = "answer", .data = bytes, .flags = .{ .permissions = .executable_file } });
        const path = try tmp.dir.realPathFileAlloc(t.io, "answer", t.allocator);
        defer t.allocator.free(path);
        var child = try std.process.spawn(t.io, .{ .argv = &.{path} });
        defer child.kill(t.io);
        try t.expectEqual(std.process.Child.Term{ .exited = 42 }, try child.wait(t.io));
    }
}

test "ELF link issues name the unresolved or duplicate binding without writing" {
    const t = std.testing;
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    var program = fixture;
    program.image.fragments = fixture.image.fragments[0..1];
    const unresolved = (try program.target.fileWriter()(t.allocator, program, &file.writer)).?;
    try t.expectEqualStrings(answer.scope, unresolved.undefined_symbol.scope);
    try t.expectEqualStrings(answer.spelling, unresolved.undefined_symbol.spelling);
    const first, const second = fixture.image.fragments[0..2].*;
    program.image.fragments = &.{ first, second, second };
    const duplicate = (try program.target.fileWriter()(t.allocator, program, &file.writer)).?;
    try t.expectEqualStrings(answer.spelling, duplicate.duplicate_symbol.spelling);
    try t.expectEqual(0, file.written().len);
}

test "ELF rejects a symbol or fixup that crosses its section boundary before writing" {
    const t = std.testing;
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    var program = fixture;
    var fragments = fixture.image.fragments[0..2].*;
    program.image.fragments = &fragments;

    // Sections have no input addresses to overlap or misalign; the writer places
    // them. But a malformed range could reach outside its own section into padding
    // or another section if the writer only checked the segment's bounds.
    var symbols = fragments[0].symbols[0..3].*;
    symbols[0].linkage.local.size += 1;
    fragments[0].symbols = &symbols;
    try t.expectError(error.InvalidImage, program.target.fileWriter()(t.allocator, program, &file.writer));
    fragments[0] = fixture.image.fragments[0];

    var fixups = fragments[0].fixups[0..2].*;
    fixups[1].offset = fixture_code.len - 3; // The rel32 field needs four bytes.
    fragments[0].fixups = &fixups;
    try t.expectError(error.InvalidImage, program.target.fileWriter()(t.allocator, program, &file.writer));
    try t.expectEqual(0, file.written().len);
}

test "ELF symbols name loaded addresses without moving load bytes" {
    const t = std.testing;
    var plain: std.Io.Writer.Allocating = .init(t.allocator);
    defer plain.deinit();
    try t.expectEqual(null, try write(t.allocator, fixture, &plain.writer));
    var named: std.Io.Writer.Allocating = .init(t.allocator);
    defer named.deinit();
    var program = fixture;
    program.symbols = true;
    try t.expectEqual(null, try write(t.allocator, program, &named.writer));
    const bytes = named.written();
    const orig = plain.written();
    try t.expectEqualSlices(u8, orig[0..40], bytes[0..40]);
    try t.expectEqualSlices(u8, orig[48..58], bytes[48..58]);
    try t.expectEqualSlices(u8, orig[64..], bytes[64..orig.len]);
    const shoff = std.mem.readInt(u64, bytes[40..48], .little);
    const shnum = std.mem.readInt(u16, bytes[60..62], .little);
    try t.expectEqual(bytes.len, shoff + shnum * @sizeOf(Shdr));
    // .symtab is followed by .strtab and .shstrtab.
    const table = bytes[shoff + (shnum - 3) * @sizeOf(Shdr) ..][0..@sizeOf(Shdr)];
    try t.expectEqual(@backingInt(elf.SHT.SYMTAB), std.mem.readInt(u32, table[4..8], .little));
    try t.expectEqual(shnum - 2, std.mem.readInt(u32, table[40..44], .little));
    try t.expectEqual(1, std.mem.readInt(u32, table[44..48], .little)); // just the null local
    const syms = std.mem.readInt(u64, table[24..32], .little);
    const strings = syms + std.mem.readInt(u64, table[32..40], .little);
    const symbol = bytes[syms + @sizeOf(Sym) ..][0..@sizeOf(Sym)];
    try t.expectEqual(0x400120, std.mem.readInt(u64, symbol[8..16], .little));
    const name = std.mem.readInt(u32, symbol[0..4], .little);
    try t.expectEqualSlices(u8, "fixture.answer\x00", bytes[strings + name ..][0..15]);
}

test "the written lane credits these executables, with or without symbols, not system-cc static ones" {
    const t = std.testing;
    const elf_written = @import("elf_written.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(path);
    const program_path = try std.fs.path.join(t.allocator, &.{ path, "program" });
    defer t.allocator.free(program_path);
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    // Release (no section table) and development (sections + symbols).
    for ([_]bool{ false, true }) |symbols| {
        file.clearRetainingCapacity();
        var program = fixture;
        program.symbols = symbols;
        try t.expectEqual(null, try write(t.allocator, program, &file.writer));
        try tmp.dir.writeFile(t.io, .{ .sub_path = "program", .data = file.written() });
        try t.expectEqual(.musl, try elf_written.link(t.io, program_path));
    }
    // One difference from this writer's shape each, as another linker's output has.
    const clean = try t.allocator.dupe(u8, file.written());
    defer t.allocator.free(clean);
    const shoff = std.mem.readInt(u64, clean[40..48], .little);
    const shdr = struct {
        fn at(b: []u8, off: u64, i: usize) []u8 {
            return b[off + i * @sizeOf(Shdr) ..][0..@sizeOf(Shdr)];
        }
    }.at;
    for (0..4) |mutation| {
        const bytes = file.written();
        @memcpy(bytes, clean);
        switch (mutation) {
            0 => { // a name this writer never writes
                const strings = shdr(bytes, shoff, std.mem.readInt(u16, bytes[62..64], .little));
                const text = std.mem.indexOfPos(u8, bytes, std.mem.readInt(u64, strings[24..32], .little), ".text\x00").?;
                @memcpy(bytes[text..][0..5], ".init");
            },
            1 => { // .text before .rodata, as GNU ld orders them
                const rodata = std.mem.readInt(u32, shdr(bytes, shoff, 1)[0..4], .little);
                std.mem.writeInt(u32, shdr(bytes, shoff, 1)[0..4], std.mem.readInt(u32, shdr(bytes, shoff, 2)[0..4], .little), .little);
                std.mem.writeInt(u32, shdr(bytes, shoff, 2)[0..4], rodata, .little);
            },
            2 => bytes[@sizeOf(Ehdr) + 4] |= 1, // headers in an executable first load
            3 => bytes[56] -= 1, // no GNU_STACK
            else => unreachable,
        }
        try tmp.dir.writeFile(t.io, .{ .sub_path = "program", .data = bytes });
        try t.expectError(error.UnknownStaticElf, elf_written.link(t.io, program_path));
    }

    // Static glibc may not be installed; -nostdlib uses the same toolchain.
    if (@import("../host/target.zig").target.arch != .x86_64) return error.SkipZigTest;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "start.c", .data = "void _start(void) { __asm__ volatile(\"mov $60, %eax; xor %edi, %edi; syscall\"); }\n" });
    const cc = std.process.run(t.allocator, t.io, .{
        .argv = &.{ "cc", "-static", "-nostdlib", "-O2", "start.c", "-o", "program" },
        .cwd = .{ .dir = tmp.dir },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer t.allocator.free(cc.stdout);
    defer t.allocator.free(cc.stderr);
    try t.expect(cc.term.success());
    try t.expectError(error.UnknownStaticElf, elf_written.link(t.io, program_path));
}

test "musl layout roots and sorts init/fini arrays, keeps live TLS and prunes dead sections" {
    const t = std.testing;
    const input = @import("static_input.zig");
    const z: [8]u8 = @splat(0);
    const entry: [24]u8 = @splat(0);
    const o: input.Object = .{
        .fragment = .{
            .sections = &.{
                .{ .permissions = .code, .bytes = &entry },
                .{ .permissions = .writable, .bytes = &.{ 1, 2, 3, 4 }, .alignment = .@"16", .storage = .thread_local },
                .{ .permissions = .writable, .zero_fill = 8, .alignment = .@"8", .storage = .thread_local },
                .{ .permissions = .writable, .bytes = &z }, // late init
                .{ .permissions = .writable, .bytes = &z }, // early init
                .{ .permissions = .writable, .bytes = &z }, // fini
                .{ .permissions = .code, .bytes = &.{0x90} },
                .{ .permissions = .code, .bytes = &.{0xc3} },
                .{ .permissions = .code, .bytes = &.{0xcc} },
                .{ .permissions = .read_only, .zero_fill = 8192 }, // unreferenced
                .{ .permissions = .writable, .bytes = &z }, // explicit last priority
            },
            .symbols = &.{
                .{ .linkage = .{ .local = .{ .section = 0, .size = entry.len } } },
                .{ .storage = .thread_local, .linkage = .{ .local = .{ .section = 1, .size = 4 } } },
                .{ .storage = .thread_local, .linkage = .{ .local = .{ .section = 2, .size = 8 } } },
                .{ .linkage = .{ .imported = input.cName("__init_array_start") } },
                .{ .linkage = .{ .imported = input.cName("__fini_array_end") } },
                .{ .linkage = .{ .local = .{ .section = 6, .size = 1 } } },
                .{ .linkage = .{ .local = .{ .section = 7, .size = 1 } } },
                .{ .linkage = .{ .local = .{ .section = 8, .size = 1 } } },
            },
            .fixups = &.{
                .{ .section = 0, .offset = 0, .symbol = 1, .kind = reloc.Kind.thread_pointer32.tag() },
                .{ .section = 0, .offset = 4, .symbol = 2, .kind = reloc.Kind.thread_pointer32.tag() },
                .{ .section = 0, .offset = 8, .symbol = 3, .kind = reloc.Kind.abs64.tag() },
                .{ .section = 0, .offset = 16, .symbol = 4, .kind = reloc.Kind.abs64.tag() },
                .{ .section = 3, .offset = 0, .symbol = 5, .kind = reloc.Kind.abs64.tag() },
                .{ .section = 4, .offset = 0, .symbol = 6, .kind = reloc.Kind.abs64.tag() },
                .{ .section = 5, .offset = 0, .symbol = 7, .kind = reloc.Kind.abs64.tag() },
                .{ .section = 10, .offset = 0, .symbol = 7, .kind = reloc.Kind.abs64.tag() },
            },
        },
        .sections = &.{
            .{},                                                .{},                                                 .{},
            .{ .array = .{ .kind = .init, .priority = null } }, .{ .array = .{ .kind = .init, .priority = 5 } },     .{ .array = .{ .kind = .fini, .priority = null } },
            .{},                                                .{},                                                 .{},
            .{},                                                .{ .array = .{ .kind = .init, .priority = 65535 } },
        },
    };
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try write(t.allocator, .{
        .target = .x86_64_linux_musl,
        .image = .{ .fragments = &.{}, .entry = .{ .fragment = 0, .symbol = 0 } },
        .objects = &.{o},
    }, &file.writer));
    const b = file.written();
    const tls = b[64 + 56 * 3 ..][0..56];
    try t.expectEqual(7, std.mem.readInt(u32, tls[0..4], .little)); // PT_TLS
    try t.expectEqual(0x1a0, std.mem.readInt(u64, tls[8..16], .little));
    try t.expectEqual(0x4021a0, std.mem.readInt(u64, tls[16..24], .little));
    try t.expectEqual(4, std.mem.readInt(u64, tls[32..40], .little));
    try t.expectEqual(16, std.mem.readInt(u64, tls[40..48], .little));
    try t.expectEqual(16, std.mem.readInt(u64, tls[48..56], .little));
    try t.expectEqual(-16, std.mem.readInt(i32, b[0x158..0x15c], .little));
    try t.expectEqual(-8, std.mem.readInt(i32, b[0x15c..0x160], .little));
    try t.expectEqual(0x402180, std.mem.readInt(u64, b[0x160..0x168], .little));
    try t.expectEqual(0x4021a0, std.mem.readInt(u64, b[0x168..0x170], .little));
    try t.expectEqual(0x401171, std.mem.readInt(u64, b[0x180..0x188], .little));
    try t.expectEqual(0x401172, std.mem.readInt(u64, b[0x188..0x190], .little));
    try t.expectEqual(0x401170, std.mem.readInt(u64, b[0x190..0x198], .little));
    try t.expectEqual(0x401172, std.mem.readInt(u64, b[0x198..0x1a0], .little));
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, b[0x1a0..]);
}

test "only live strong references are diagnosed, and weak relocations use zero plus addend" {
    const t = std.testing;
    const input = @import("static_input.zig");
    const z: [16]u8 = @splat(0);
    var rels: [4]image.Fixup = .{
        .{ .section = 0, .offset = 0, .symbol = 1, .kind = reloc.Kind.abs64.tag(), .addend = -1 },
        .{ .section = 0, .offset = 8, .symbol = 1, .kind = reloc.Kind.rel32.tag(), .addend = -4 },
        .{ .section = 0, .offset = 12, .symbol = 2, .kind = reloc.Kind.thread_pointer32.tag(), .addend = 8 },
        .{ .section = 1, .offset = 0, .symbol = 3, .kind = reloc.Kind.abs64.tag() },
    };
    const o: input.Object = .{
        .fragment = .{
            .sections = &.{ .{ .permissions = .code, .bytes = &z }, .{ .permissions = .read_only, .zero_fill = 8192 } },
            .symbols = &.{
                .{ .linkage = .{ .local = .{ .section = 0, .size = z.len } } },
                .{ .linkage = .{ .imported = input.cName("optional") } },
                .{ .storage = .thread_local, .linkage = .{ .imported = input.cName("optional_tls") } },
                .{ .linkage = .{ .imported = input.cName("missing") } },
            },
            .fixups = &rels,
        },
        .symbols = &.{ .{}, .{ .weak = true }, .{ .weak = true }, .{} },
    };
    const program: target.FileProgram = .{
        .target = .x86_64_linux_musl,
        .image = .{ .fragments = &.{}, .entry = .{ .fragment = 0, .symbol = 0 } },
        .objects = &.{o},
    };
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try write(t.allocator, program, &file.writer));
    const bytes = file.written();
    try t.expectEqual(0xf8, bytes.len);
    try t.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x0c, 0xef, 0xbf, 0xff, 8, 0, 0, 0 }, bytes[0xe8..]);
    rels[3].section = 0;
    const issue = (try write(t.allocator, program, &file.writer)).?;
    try t.expectEqualStrings("missing", issue.undefined_symbol.spelling);
}

test "a live empty aligned TLS section still has a template address" {
    const t = std.testing;
    const f: image.Fragment = .{
        .sections = &.{ .{ .permissions = .code, .bytes = &.{ 0, 0, 0, 0 } }, .{ .permissions = .writable, .storage = .thread_local, .alignment = .@"64" } },
        .symbols = &.{
            .{ .linkage = .{ .local = .{ .section = 0, .size = 4 } } },
            .{ .storage = .thread_local, .linkage = .{ .local = .{ .section = 1, .size = 0 } } },
        },
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 1, .kind = reloc.Kind.thread_pointer32.tag() }},
    };
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try write(t.allocator, .{
        .target = .x86_64_linux_musl,
        .image = .{ .fragments = &.{f}, .entry = .{ .fragment = 0, .symbol = 0 } },
    }, &file.writer));
    const bytes = file.written();
    const tls = bytes[64 + 56 * 3 ..][0..56];
    try t.expectEqual(7, std.mem.readInt(u32, tls[0..4], .little));
    try t.expectEqual(0, std.mem.readInt(u64, tls[40..48], .little));
    try t.expectEqual(64, std.mem.readInt(u64, tls[48..56], .little));
    try t.expectEqual(0, std.mem.readInt(i32, bytes[0x158..0x15c], .little));
}

test "arm64 thread-locals follow the thread pointer's control block, as the pinned Zig's linker puts them" {
    // `zig cc -target aarch64-linux-musl -nostdlib -static` of
    //   add x0, x0, :tprel_hi12:t; add x0, x0, :tprel_lo12_nc:t
    //   .section .tbss,"awT",@nobits; .p2align 5; .skip 8; t: .skip 8
    // wrote 91400000 9100a000 (t 40 bytes past the thread pointer: 16 aligned to 32, plus 8)
    // and a PT_TLS of 16 bytes, none in the file, aligned to 32.
    const t = std.testing;
    const Kind = arm64_reloc.Kind;
    const code = std.mem.sliceAsBytes(&[_]u32{ 0x91400000, 0x91000000 }); // as assembled
    const f: image.Fragment = .{
        .sections = &.{ .{ .permissions = .code, .bytes = code }, .{ .permissions = .writable, .storage = .thread_local, .alignment = .@"32", .zero_fill = 16 } },
        .symbols = &.{
            .{ .linkage = .{ .local = .{ .section = 0, .size = 8 } } },
            .{ .storage = .thread_local, .linkage = .{ .local = .{ .section = 1, .offset = 8, .size = 8 } } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 0, .symbol = 1, .kind = Kind.tlsle_add_tprel_hi12.tag() },
            .{ .section = 0, .offset = 4, .symbol = 1, .kind = Kind.tlsle_add_tprel_lo12_nc.tag() },
        },
    };
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try write(t.allocator, .{
        .target = .arm64_linux_musl,
        .image = .{ .fragments = &.{f}, .entry = .{ .fragment = 0, .symbol = 0 } },
    }, &file.writer));
    const bytes = file.written();
    const header = std.mem.bytesToValue(Ehdr, bytes[0..@sizeOf(Ehdr)]);
    const phdrs = std.mem.bytesAsSlice(Phdr, bytes[header.phoff..][0 .. @as(usize, header.phnum) * @sizeOf(Phdr)]);
    const tls = for (phdrs) |ph| {
        if (ph.type == .TLS) break ph;
    } else return error.TestExpectedTls;
    try t.expectEqual(0, tls.filesz);
    try t.expectEqual(16, tls.memsz);
    try t.expectEqual(32, tls.@"align");
    const text = phdrs[1];
    try t.expectEqual(header.entry, text.vaddr);
    try t.expectEqual(0x91400000, std.mem.readInt(u32, bytes[text.offset..][0..4], .little));
    try t.expectEqual(0x9100a000, std.mem.readInt(u32, bytes[text.offset + 4 ..][0..4], .little));
}

test "an arm64 image whose code a direct branch can't span is refused before it is written" {
    const t = std.testing;
    const f: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .bytes = &.{ 0, 0, 0, 0 }, .zero_fill = branch_span }},
        .symbols = &.{.{ .linkage = .{ .local = .{ .section = 0, .size = 4 } } }},
    };
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    const issue = (try write(t.allocator, .{
        .target = .arm64_linux_musl,
        .image = .{ .fragments = &.{f}, .entry = .{ .fragment = 0, .symbol = 0 } },
    }, &file.writer)).?;
    try t.expectEqual(branch_span + 4, issue.branch_range);
    try t.expectEqual(0, file.written().len);
}

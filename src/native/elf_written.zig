//! Tells a `kova build` executable's link: written by `elf.zig` (static musl) or glibc-linked.
const std = @import("std");
const Io = std.Io;

/// The sections `elf.zig` writes, in its order; only the writable ones may be
/// absent. Another linker's table differs: system-cc static glibc adds .init,
/// .note.ABI-tag, .comment …; GNU ld puts .text before .rodata.
pub const sections = [_]struct { []const u8, enum { always, optional } }{
    .{ ".rodata", .always },   .{ ".text", .always },  .{ ".data", .optional }, .{ ".tdata", .optional },
    .{ ".tbss", .optional },   .{ ".bss", .optional }, .{ ".symtab", .always }, .{ ".strtab", .always },
    .{ ".shstrtab", .always },
};

pub const Link = enum { musl, glibc };

pub fn link(io: Io, path: []const u8) !Link {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var reader = f.reader(io, &buf);
    const header = try std.elf.Header.read(&reader.interface);
    if (!header.is_64 or header.endian != .little or header.machine != .X86_64 or
        (header.type != .EXEC and header.type != .DYN) or header.entry == 0) return error.NotWrittenExecutable;
    var entry_in_load = false;
    var native_segments = true;
    var glibc = false;
    // elf.zig's first segment is the read-only load holding the headers; its last is GNU_STACK.
    var first: ?std.elf.Elf64.Phdr = null;
    var last: ?std.elf.Elf64.Phdr = null;
    var ph = header.iterateProgramHeaders(&reader);
    while (try ph.next()) |seg| {
        first = first orelse seg;
        last = seg;
        switch (seg.type) {
            .LOAD => if (seg.flags.X and header.entry >= seg.vaddr and header.entry - seg.vaddr < seg.filesz) {
                entry_in_load = true;
            },
            .TLS, .GNU_STACK => {},
            .INTERP => {
                try reader.seekTo(seg.offset);
                const loader = try reader.interface.take(std.math.cast(usize, seg.filesz) orelse return error.UnknownElfInterpreter);
                if (glibc or !std.fs.path.isAbsolute(loader) or !std.mem.eql(u8, std.fs.path.basename(loader), "ld-linux-x86-64.so.2\x00"))
                    return error.UnknownElfInterpreter;
                glibc = true;
            },
            else => native_segments = false,
        }
    }
    if (!entry_in_load) return error.NotWrittenExecutable;
    if (glibc) return .glibc;
    // The native writer emits only LOAD, optional TLS and GNU_STACK; a section table
    // (development builds, --internal-symbols) is exactly `sections`.
    // Don't credit system-cc static glibc (including static PIE).
    if (header.type != .EXEC or !native_segments) return error.UnknownStaticElf;
    if (first.?.type != .LOAD or first.?.flags.X or first.?.offset != 0 or last.?.type != std.elf.PT.GNU_STACK) return error.UnknownStaticElf;
    if (header.shoff != 0 and !try ownSections(&reader, header)) return error.UnknownStaticElf;
    return .musl;
}

fn ownSections(reader: *Io.File.Reader, header: std.elf.Header) !bool {
    if (header.shstrndx == 0 or header.shstrndx >= header.shnum) return false;
    var it = header.iterateSectionHeaders(reader);
    it.index = header.shstrndx;
    const strings = (try it.next()).?;
    // `sections` fit; a longer table names something else.
    var buf: [128]u8 = undefined;
    if (strings.sh_size > buf.len) return false;
    const names = buf[0..@intCast(strings.sh_size)];
    try reader.seekTo(strings.sh_offset);
    try reader.interface.readSliceAll(names);
    it.index = 1;
    var next: usize = 0;
    while (try it.next()) |sh| : (next += 1) {
        if (sh.sh_name >= names.len) return false;
        const name = std.mem.sliceTo(names[sh.sh_name..], 0);
        while (next < sections.len and !std.mem.eql(u8, name, sections[next][0])) : (next += 1)
            if (sections[next][1] == .always) return false;
        if (next == sections.len) return false;
    }
    return next == sections.len;
}

//! The static linker every file writer shares: which sections a bound image keeps, where
//! each lands, and the bytes of each segment with every fixup applied. A writer (`elf.zig`,
//! `macho.zig`) names its segments and the classes of section each holds, writes its headers
//! around them, and applies a fixup its own way where its format needs one (Mach-O's
//! pointers that `dyld` slides, calls through stubs); nothing here knows a file format.
//!
//! Sections are kept from the entry, the init and fini arrays, those marked to keep and,
//! without garbage collection, every section, through each live fixup; a body's PC-table row
//! is kept with its code. Then, segment by segment: each class's initialized sections, the
//! rows of the PC table after the read-only data, a writer's own bytes after a class (its
//! stubs, its GOT); then, in the segment holding writable data, the arrays and the
//! thread-local template, then the zero-filled sections, which stay out of the file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const target = @import("machine.zig");
const binding = @import("static_bind.zig");
const reloc = @import("x86_64/relocate.zig");
const arm64_reloc = @import("arm64/relocate.zig");
const Arch = @import("../target.zig").Arch;
const StringPieces = @import("merge_strings.zig");
const Array = input.Array;
pub const Error = target.FileError;
pub const FileBinding = reloc.FileBinding;

/// What a kept section holds, which decides its segment.
pub const Class = enum {
    read_only,
    code,
    /// Read-only data holding pointers, which a loader that slides the image writes once.
    relro,
    writable,
    /// Mach-O's thread-local variables' descriptors, kept together, as `dyld` finds them by
    /// their section.
    thread_descriptors,
};

pub const Format = struct {
    /// Each segment's classes, in address order; the first starts with the headers.
    segments: []const Segment.Spec,
    /// The first segment's address.
    base: usize,
    /// Whether each segment starts a page of the file, as it does of memory (Mach-O), rather
    /// than wherever the one before ends (ELF).
    whole_pages: bool = false,
    /// Whether read-only data holding pointers is `relro`, else `read_only`.
    relro: bool = false,
    /// How a thread-local's offset is counted.
    tls: enum {
        /// From the thread pointer, as ELF's local exec model: below it on x86-64
        /// (variant II), after its 16-byte control block on arm64 (variant I).
        thread_pointer,
        /// From the start of the template, as a Mach-O descriptor holds it.
        template,
    } = .thread_pointer,
    /// Whether a name no input defines is imported from the system's shared library, the
    /// writer's to bind; else it is a link issue.
    imports: bool = false,
};

pub const Placed = struct {
    size: usize,
    backed: usize,
    offset: usize = 0, // within its segment, not a file or process offset
    class: Class = .read_only,
    first_fixup: usize = no_fixup,
    live: bool = false,
    strings: ?StringPieces = null,
};

pub const Segment = struct {
    file: usize = 0,
    addr: usize = 0,
    alignment: usize = 1,
    backed: usize = 0,
    size: usize = 0,
    bytes: []u8 = &.{},
    /// Whether it is written: a segment that isn't optional, or one with a live section.
    present: bool = false,

    pub const Spec = struct { classes: []const Class, optional: bool = false };
};

/// Bytes a writer adds after a class's sections in its segment.
pub const Reserve = struct { size: usize = 0, alignment: usize = 1, offset: usize = 0 };

/// A name no input defines that the writer imports, in the order fixups first need it.
pub const Import = struct { name: image.Name, weak: bool };

pub const SectionRef = struct { fragment: usize, section: usize };
pub const no_fixup = std.math.maxInt(usize);

pub const Tls = struct {
    offset: usize = 0,
    alignment: usize = 1,
    backed: usize = 0,
    size: usize = 0,
    /// A thread-local's offset, less its offset in the template.
    bias: i64 = 0,
};

/// A program bound and its live sections found, before anything is placed.
pub const Linked = struct { bound: binding.Bound, layout: Layout, entry: binding.Value };

/// Binds `program`'s names, its archives' members included, and keeps what its entry, a
/// code address, reaches: the first steps of every writer.
pub fn keep(a: Allocator, program: target.FileProgram, format: Format) Error!union(enum) { linked: Linked, issue: target.LinkIssue } {
    const policy = program.target.filePolicy();
    const bound = switch (try binding.bind(a, program.image.fragments, program.objects, program.archives, policy.binding)) {
        .issue => |issue| return .{ .issue = issue },
        .bound => |b| b,
    };
    const requested = program.image.entry;
    if (requested.fragment >= bound.objects.len or requested.symbol >= bound.objects[requested.fragment].object.fragment.symbols.len) return error.InvalidImage;
    const value = bound.resolve(requested);
    if (value == .undefined_symbol) return .{ .issue = .{ .undefined_symbol = value.undefined_symbol } };
    if (value != .section) return error.InvalidImage;
    const entry = value.section;
    const f = bound.objects[entry.fragment].object.fragment;
    const r = f.symbols[entry.symbol].range().?;
    const s = f.sections[r.section];
    if (s.permissions != .code or r.offset >= s.bytes.len) return error.InvalidImage;
    return switch (try Layout.init(a, bound, entry, policy, program.target, format)) {
        .issue => |issue| .{ .issue = issue },
        .layout => |l| .{ .linked = .{ .bound = bound, .layout = l, .entry = value } },
    };
}

pub const Layout = struct {
    arch: Arch,
    format: Format,
    /// The largest page a kernel of the target runs with: each segment is aligned for it.
    page: usize,
    placed: [][]Placed,
    next_fixup: [][]usize,
    arrays: std.EnumArray(Array.Kind, std.ArrayList(SectionRef)) = .initFill(.empty),
    segments: []Segment,
    /// Each class's segment in `format`, if it has one: looked up for every fixup.
    segment_index: std.EnumArray(Class, ?usize),
    reserved: std.EnumArray(Class, Reserve) = .initFill(.{}),
    /// Each class's initialized sections and reserve, as offsets in its segment.
    ranges: std.EnumArray(Class, struct { start: usize = 0, end: usize = 0 }) = .initFill(.{}),
    tls: ?Tls = null,
    boundaries: std.EnumArray(target.Boundary, ?usize) = .initFill(null),
    /// Whether a live body has a PC-table row.
    pc_rows: bool = false,
    imports: std.ArrayList(Import) = .empty,
    import_index: image.NameMap(u32) = .empty,

    pub const Reach = union(enum) { layout: Layout, issue: target.LinkIssue };

    pub fn init(a: Allocator, bound: binding.Bound, entry: image.Ref, policy: target.FilePolicy, machine: target.Machine, format: Format) Error!Reach {
        var l: Layout = .{
            .arch = machine.target.arch,
            .format = format,
            .page = machine.target.maxSegmentAlignment(),
            .placed = try a.alloc([]Placed, bound.objects.len),
            .next_fixup = try a.alloc([]usize, bound.objects.len),
            .segments = try a.alloc(Segment, format.segments.len),
            .segment_index = .initFill(null),
        };
        for (l.segments, format.segments, 0..) |*seg, spec, k| {
            seg.* = .{ .present = !spec.optional };
            for (spec.classes) |class| {
                if (l.segment_index.get(class) == null) l.segment_index.set(class, k);
            }
        }
        const pointer = machine.pointerFixup();
        var queue: std.ArrayList(SectionRef) = .empty;
        // One table each for every object's sections and fixups, not two per object.
        var sections: usize = 0;
        var fixups: usize = 0;
        for (bound.objects) |m| {
            sections += m.object.fragment.sections.len;
            fixups += m.object.fragment.fixups.len;
        }
        var placed = try a.alloc(Placed, sections);
        var next_fixup = try a.alloc(usize, fixups);
        for (bound.objects, 0..) |m, fi| {
            const f = m.object.fragment;
            const ps = placed[0..f.sections.len];
            placed = placed[f.sections.len..];
            l.placed[fi] = ps;
            for (f.sections, ps) |s, *p| {
                const size = try add(s.bytes.len, s.zero_fill);
                if (s.storage == .thread_local and (!policy.static_tls or s.permissions != .writable)) return error.UnsupportedStorage;
                p.* = .{ .size = size, .backed = if (s.permissions == .writable) s.bytes.len else size };
            }
            l.next_fixup[fi] = next_fixup[0..f.fixups.len];
            next_fixup = next_fixup[f.fixups.len..];
            // Reverse insert, so each section's fixups retain input order.
            var i = f.fixups.len;
            while (i != 0) {
                i -= 1;
                const p = &ps[f.fixups[i].section];
                l.next_fixup[fi][i] = p.first_fixup;
                p.first_fixup = i;
            }
            for (f.sections, ps, 0..) |s, *p, si| {
                p.class = switch (s.permissions) {
                    .code => .code,
                    .writable => if (m.object.section(si).thread_descriptors) .thread_descriptors else .writable,
                    .read_only => if (format.relro and l.holdsPointer(f, fi, p.*, pointer)) .relro else .read_only,
                };
                if (m.discarded[si]) continue;
                const ref: SectionRef = .{ .fragment = fi, .section = si };
                if (m.object.section(si).array) |ordered| {
                    try l.arrays.getPtr(ordered.kind).append(a, ref);
                    try l.mark(a, &queue, ref);
                }
                if (!policy.gc or m.object.section(si).retain) try l.mark(a, &queue, ref);
            }
        }
        const entry_range = bound.objects[entry.fragment].object.fragment.symbols[entry.symbol].range().?;
        try l.mark(a, &queue, .{ .fragment = entry.fragment, .section = entry_range.section });
        var q: usize = 0;
        // A body's PC-table row is kept with its live code and keeps nothing alive itself.
        while (true) : (for (bound.objects, l.placed, 0..) |m, ps, fi| for (m.object.fragment.sections, ps, 0..) |s, p, si| {
            if (s.pc_table and !p.live and ps[0].live) try l.mark(a, &queue, .{ .fragment = fi, .section = si });
        }) {
            if (q == queue.items.len) break;
            while (q < queue.items.len) : (q += 1) {
                const ref = queue.items[q];
                const m = &bound.objects[ref.fragment];
                const f = m.object.fragment;
                const s = f.sections[ref.section];
                const p = &l.placed[ref.fragment][ref.section];
                if (m.object.section(ref.section).group) |group| {
                    for (m.object.sections, 0..) |meta, si| {
                        if (meta.group == group) try l.mark(a, &queue, .{ .fragment = ref.fragment, .section = si });
                    }
                }
                var ri = p.first_fixup;
                while (ri != no_fixup) : (ri = l.next_fixup[ref.fragment][ri]) {
                    const rel = f.fixups[ri];
                    const end = try add(rel.offset, try fieldWidth(l.arch, rel.kind));
                    if (end > p.size) return error.InvalidImage;
                    p.backed = @max(p.backed, end); // Fixups into BSS require file backing.
                    switch (bound.resolve(.{ .fragment = ref.fragment, .symbol = rel.symbol })) {
                        .section => |dest| {
                            const into = &bound.objects[dest.fragment].object;
                            // Generated code imports functions only, and the hash seed's word:
                            // never other data or thread-local storage of the runtime or libc.
                            if (m.object.sections.len == 0 and into.sections.len != 0 and f.symbols[rel.symbol].linkage == .imported and
                                !(image.NameContext{}).eql(f.symbols[rel.symbol].linkage.imported, @import("../image/symbols.zig").hash_seed) and
                                into.fragment.sections[into.fragment.symbols[dest.symbol].range().?.section].permissions != .code) return error.InvalidImage;
                            try l.markTarget(a, &queue, into, dest, rel, s.permissions);
                        },
                        .absolute, .synthetic => {},
                        .weak_zero => if (format.imports) {
                            const name = bound.qualify(symbolName(f.symbols[rel.symbol]).?);
                            if (policy.binding.importable(name)) try l.import(a, name, true);
                        },
                        .undefined_symbol => |name| if (format.imports and policy.binding.importable(name)) {
                            try l.import(a, name, false);
                        } else return .{ .issue = .{ .undefined_symbol = name } },
                        .absent => return error.InvalidImage,
                    }
                }
                const alignment = s.alignment.toByteUnits();
                const seg = l.segmentOf(p.class) orelse return error.InvalidImage;
                seg.present = true;
                seg.alignment = @max(seg.alignment, alignment);
                if (s.storage == .thread_local) {
                    if (l.tls == null) l.tls = .{};
                    l.tls.?.alignment = @max(l.tls.?.alignment, alignment);
                }
            }
        }
        return .{ .layout = l };
    }

    fn holdsPointer(l: *const Layout, f: image.Fragment, fi: usize, p: Placed, pointer: image.Kind) bool {
        var ri = p.first_fixup;
        while (ri != no_fixup) : (ri = l.next_fixup[fi][ri]) {
            if (f.fixups[ri].kind == pointer) return true;
        }
        return false;
    }

    fn import(l: *Layout, a: Allocator, name: image.Name, weak: bool) Error!void {
        const slot = try l.import_index.getOrPut(a, name);
        if (slot.found_existing) {
            // A strong reference anywhere makes the import strong.
            if (!weak) l.imports.items[slot.value_ptr.*].weak = false;
            return;
        }
        slot.value_ptr.* = @intCast(l.imports.items.len);
        try l.imports.append(a, .{ .name = name, .weak = weak });
    }

    /// The import a fixup names, where it names no definition: its index in `imports`.
    pub fn importOf(l: *const Layout, bound: binding.Bound, ref: image.Ref) ?u32 {
        const sym = bound.objects[ref.fragment].object.fragment.symbols[ref.symbol];
        const name = symbolName(sym) orelse return null;
        return l.import_index.get(bound.qualify(name));
    }

    /// The segment holding sections of `class`, if the format has one.
    pub fn segmentOf(l: *const Layout, class: Class) ?*Segment {
        return &l.segments[l.segmentIndex(class) orelse return null];
    }

    pub fn segmentIndex(l: *const Layout, class: Class) ?usize {
        return l.segment_index.get(class);
    }

    fn mark(l: *Layout, a: Allocator, queue: *std.ArrayList(SectionRef), ref: SectionRef) Error!void {
        const p = &l.placed[ref.fragment][ref.section];
        if (p.live) return;
        p.live = true;
        try queue.append(a, ref);
    }

    // PC32 in executable bytes can name a field-relative address or a
    // RIP-relative operand. For the latter the CPU adds the field width and
    // any trailing immediate (at most 4 more bytes). Retain the whole interval
    // so neither interpretation changes when pieces on either side are removed.
    fn targetWindow(r: image.Range, rel: image.Fixup, source: image.Permissions, size: usize) ?struct { usize, usize } {
        const raw = @as(i128, r.offset) + rel.addend;
        const bias: i128 = if (source == .code and rel.kind == reloc.Kind.rel32.tag()) 8 else 0;
        if (raw + bias < 0 or raw >= size) return null;
        const first: usize = @intCast(@max(0, raw));
        const last: usize = @intCast(@min(size - 1, raw + bias));
        // A sized symbol may describe several consecutive strings.
        return if (r.size == 0) .{ first, last } else .{ @min(first, r.offset), @max(last, r.offset + r.size - 1) };
    }

    fn markTarget(l: *Layout, a: Allocator, queue: *std.ArrayList(SectionRef), obj: *const input.Object, dest: image.Ref, rel: image.Fixup, source: image.Permissions) Error!void {
        const r = obj.fragment.symbols[dest.symbol].range().?;
        const s = obj.fragment.sections[r.section];
        const meta = obj.section(r.section);
        const p = &l.placed[dest.fragment][r.section];
        if (!p.live and s.permissions == .read_only and s.zero_fill == 0 and p.first_fixup == no_fixup and meta.group == null) {
            if (meta.string_unit) |unit| p.strings = try StringPieces.split(a, s.bytes, unit);
        }
        if (p.strings) |pieces| {
            if (targetWindow(r, rel, source, s.bytes.len)) |span| {
                const first, const last = span;
                pieces.retain(first, last);
            } else {
                // Not a reference to a string (e.g. a one-past-end label).
                // Keep the original section and its unmodified coordinates.
                p.strings = null;
            }
        }
        try l.mark(a, queue, .{ .fragment = dest.fragment, .section = r.section });
    }

    fn place(seg: *Segment, p: *Placed, alignment: usize) Error!void {
        p.offset = try alignUp(seg.size, alignment);
        if (p.strings) |pieces| {
            p.size = pieces.pack(alignment);
            p.backed = p.size;
        }
        seg.size = try add(p.offset, p.size);
        if (p.backed != 0) seg.backed = try add(p.offset, p.backed);
    }

    fn arrayLessThan(bound: binding.Bound, lhs: SectionRef, rhs: SectionRef) bool {
        const lp = bound.objects[lhs.fragment].object.section(lhs.section).array.?.priority;
        const rp = bound.objects[rhs.fragment].object.section(rhs.section).array.?.priority;
        // LLD places named priorities (even 65535) before unsuffixed arrays.
        return (if (lp) |p| @as(u17, p) else 65536) < (if (rp) |p| @as(u17, p) else 65536);
    }

    fn placeArrays(l: *Layout, seg: *Segment, bound: binding.Bound) Error!void {
        for (l.arrays.values, [_][2]target.Boundary{ .{ .init_start, .init_end }, .{ .fini_start, .fini_end } }) |list, ids| {
            if (list.items.len == 0) continue;
            std.mem.sort(SectionRef, list.items, bound, arrayLessThan); // stable within a priority
            seg.size = try alignUp(seg.size, 8);
            l.boundaries.set(ids[0], seg.size);
            for (list.items) |ref| {
                const s = bound.objects[ref.fragment].object.fragment.sections[ref.section];
                const p = &l.placed[ref.fragment][ref.section];
                if (s.permissions != .writable or s.storage != .ordinary or s.alignment.toByteUnits() > 8 or
                    p.size % 8 != 0 or p.backed != p.size) return error.InvalidImage;
                try place(seg, p, 8);
            }
            l.boundaries.set(ids[1], seg.size);
        }
    }

    fn placeTls(l: *Layout, seg: *Segment, bound: binding.Bound) Error!void {
        const tls = if (l.tls != null) &l.tls.? else return;
        tls.offset = try alignUp(seg.size, tls.alignment);
        seg.size = tls.offset;
        // One initialized prefix followed by zero-fill. Reserving all of it
        // in the RW LOAD avoids overlap with ordinary data or BSS.
        for ([_]bool{ true, false }) |backed| {
            for (bound.objects, l.placed) |m, ps| for (m.object.fragment.sections, ps) |s, *p| {
                if (p.live and s.storage == .thread_local and (p.backed != 0) == backed) {
                    try place(seg, p, s.alignment.toByteUnits());
                    if (backed) tls.backed = seg.backed - tls.offset;
                }
            };
        }
        tls.size = seg.size - tls.offset;
        tls.bias = switch (l.format.tls) {
            .template => 0,
            .thread_pointer => switch (l.arch) {
                // Variant II: the block ends at the thread pointer, aligned.
                .x86_64 => -@as(i64, @intCast(try alignUp(tls.size, tls.alignment))),
                // Variant I: the block follows the thread pointer's 16-byte control block, aligned.
                .arm64 => @intCast(try alignUp(16, tls.alignment)),
            },
        };
    }

    /// Places every live section, segment by segment from the format's base, after
    /// `headers` bytes at the start of the first, and each class's reserve after it.
    pub fn arrange(l: *Layout, bound: binding.Bound, headers: usize) Error!void {
        for (bound.objects, l.placed) |m, ps| for (m.object.fragment.sections, ps) |s, p| {
            if (p.live and s.pc_table) l.pc_rows = true;
        };
        for (l.format.segments, l.segments) |spec, *seg| for (spec.classes) |class| {
            if (l.reserved.get(class).size != 0) seg.present = true;
        };
        var file: usize = 0;
        var addr: usize = l.format.base;
        var first = true;
        for (l.format.segments, l.segments) |spec, *seg| {
            if (!seg.present) continue;
            if (first) {
                // The headers start the segment of read-only data.
                if (std.mem.indexOfScalar(Class, spec.classes, .read_only) == null) return error.InvalidImage;
                l.boundaries.set(.header, 0);
                seg.size = headers;
                seg.backed = headers;
                first = false;
            }
            const writable = std.mem.indexOfScalar(Class, spec.classes, .writable) != null;
            // Ordinary initialized data, arrays, the TLS template, then
            // ordinary BSS. A zero-fill tail stays out of the file.
            for ([_]bool{ true, false }) |backed| {
                if (!backed and writable) {
                    try l.placeArrays(seg, bound);
                    try l.placeTls(seg, bound);
                }
                for (spec.classes) |class| {
                    const start = seg.size;
                    for (bound.objects, l.placed) |m, ps| for (m.object.fragment.sections, ps, 0..) |s, *p, si| {
                        if (!p.live or p.class != class or s.storage != .ordinary or s.pc_table or
                            m.object.section(si).array != null or (p.backed != 0) != backed) continue;
                        try place(seg, p, s.alignment.toByteUnits());
                    };
                    if (!backed) continue;
                    // The PC table's rows, one after another in their code's order (`runtime/core/trace.h`).
                    if (class == .read_only and l.pc_rows) {
                        seg.size = try alignUp(seg.size, 4);
                        l.boundaries.set(.pc_start, seg.size);
                        for (bound.objects, l.placed) |m, ps| for (m.object.fragment.sections, ps) |s, *p| {
                            if (!p.live or !s.pc_table) continue;
                            if (s.permissions != .read_only or s.alignment.toByteUnits() != 4 or p.size != 16) return error.InvalidImage;
                            try place(seg, p, 4);
                        };
                        l.boundaries.set(.pc_end, seg.size);
                    }
                    const r = l.reserved.getPtr(class);
                    if (r.size != 0) {
                        seg.alignment = @max(seg.alignment, r.alignment);
                        r.offset = try alignUp(seg.size, r.alignment);
                        seg.size = try add(r.offset, r.size);
                        seg.backed = seg.size;
                    }
                    l.ranges.set(class, .{ .start = start, .end = seg.size });
                }
            }
            const load_alignment = @max(l.page, seg.alignment);
            if (l.format.whole_pages) {
                seg.file = try alignUp(file, load_alignment);
                seg.addr = try alignUp(addr, load_alignment);
                file = try add(seg.file, try alignUp(seg.backed, load_alignment));
                addr = try add(seg.addr, try alignUp(seg.size, load_alignment));
            } else {
                // A pure BSS load has no mapped file page; start its anonymous
                // mapping on an aligned page rather than at a file-page residue.
                seg.file = try alignUp(file, if (seg.backed == 0) load_alignment else seg.alignment);
                seg.addr = try add(try alignUp(addr, load_alignment), seg.file % load_alignment);
                file = try add(seg.file, seg.backed);
                addr = try add(seg.addr, seg.size);
            }
            if (addr > 0x8000_0000_0000) return error.InvalidImage;
        }
    }

    pub fn allocate(l: *Layout, a: Allocator) Error!void {
        for (l.segments) |*seg| {
            if (!seg.present) continue;
            seg.bytes = try a.alloc(u8, seg.backed);
            @memset(seg.bytes, 0);
        }
    }

    /// The address of a live section's byte `offset`, or of a writer's reserve.
    pub fn sectionAddress(l: *const Layout, p: Placed, offset: usize) usize {
        return l.segmentOf(p.class).?.addr + p.offset + offset;
    }

    pub fn reserveAddress(l: *const Layout, class: Class) usize {
        return l.segmentOf(class).?.addr + l.reserved.get(class).offset;
    }

    pub fn address(l: *const Layout, bound: binding.Bound, value: binding.Value) FileBinding {
        return switch (value) {
            .absent, .undefined_symbol => unreachable,
            .weak_zero => .weak_zero,
            .absolute => |v| .{ .address = v },
            .synthetic => |id| synthetic: {
                const boundary: target.Boundary = @fromBackingInt(@intCast(@backingInt(id)));
                const class: Class = switch (boundary) {
                    .pc_start, .pc_end, .header => .read_only,
                    else => .writable,
                };
                break :synthetic .{ .address = if (l.boundaries.get(boundary)) |offset| l.segmentOf(class).?.addr + offset else 0 };
            },
            .section => |ref| blk: {
                const f = bound.objects[ref.fragment].object.fragment;
                const r = f.symbols[ref.symbol].range().?;
                const s = f.sections[r.section];
                const p = l.placed[ref.fragment][r.section];
                const offset = p.offset + r.offset;
                if (s.storage == .thread_local) {
                    const tls = l.tls.?;
                    break :blk .{ .thread_offset = @as(i64, @intCast(offset - tls.offset)) + tls.bias };
                }
                break :blk .{ .address = l.segmentOf(p.class).?.addr + offset };
            },
        };
    }

    /// The address a fixup binds and the addend to apply: a reference into merged strings
    /// lands on its string's new place.
    pub fn relocationTarget(l: *const Layout, bound: binding.Bound, value: binding.Value, rel: image.Fixup) struct { FileBinding, i64 } {
        if (value == .section) {
            const ref = value.section;
            const r = bound.objects[ref.fragment].object.fragment.symbols[ref.symbol].range().?;
            const p = l.placed[ref.fragment][r.section];
            if (p.strings) |pieces| {
                const raw = @as(i128, r.offset) + rel.addend;
                const anchor: usize = @intCast(@max(0, raw));
                const addr = l.segmentOf(p.class).?.addr + p.offset + pieces.translate(anchor);
                return .{ .{ .address = addr }, @intCast(raw - anchor) };
            }
        }
        return .{ l.address(bound, value), rel.addend };
    }

    /// One fixup, as `fill` hands it to a writer: its field in the segment's bytes, the
    /// field's address, what it names and how it is encoded.
    pub const Field = struct {
        bytes: []u8,
        place: usize,
        /// The field's segment, and its offset there.
        segment: usize,
        at: usize,
        ref: image.Ref,
        value: binding.Value,
        rel: image.Fixup,
    };

    /// Copies each live section into its segment and applies its fixups: through
    /// `writer.apply(field)` where the writer has its own say, else by the architecture's
    /// encoding of the bound address.
    pub fn fill(l: *const Layout, bound: binding.Bound, writer: anytype) Error!void {
        for (bound.objects, l.placed, 0..) |m, ps, fi| {
            const f = m.object.fragment;
            for (f.sections, ps) |s, p| {
                if (!p.live) continue;
                const k = l.segmentIndex(p.class).?;
                const seg = &l.segments[k];
                if (p.strings) |pieces| {
                    pieces.copy(seg.bytes[p.offset..][0..p.backed], s.bytes);
                } else if (s.bytes.len != 0) {
                    @memcpy(seg.bytes[p.offset..][0..s.bytes.len], s.bytes);
                }
                var ri = p.first_fixup;
                while (ri != no_fixup) : (ri = l.next_fixup[fi][ri]) {
                    const rel = f.fixups[ri];
                    const at = p.offset + rel.offset;
                    const ref: image.Ref = .{ .fragment = fi, .symbol = rel.symbol };
                    const field: Field = .{
                        .bytes = seg.bytes[at..][0..try fieldWidth(l.arch, rel.kind)],
                        .place = seg.addr + at,
                        .segment = k,
                        .at = at,
                        .ref = ref,
                        .value = bound.resolve(ref),
                        .rel = rel,
                    };
                    if (try writer.apply(l, bound, field)) continue;
                    const value, const addend = l.relocationTarget(bound, field.value, rel);
                    applyArch(l.arch, field.bytes, field.place, value, addend, rel.kind) catch return error.UnsupportedFixup;
                }
            }
        }
    }

    /// Each symbol a table of the image's symbols names, in order: locals first by input,
    /// then each binding's definition, as `fill` placed it. A global that another
    /// definition overrode, and a symbol of a dead section, are left out.
    pub fn symbols(l: *const Layout, bound: binding.Bound, generated: usize, visitor: anytype) Error!void {
        for (bound.objects, l.placed, 0..) |member, ps, fi| {
            const obj = member.object;
            const f = obj.fragment;
            // Generated fragments put the body before its local helpers.
            const parent = if (fi < generated and f.symbols.len != 0) definitionName(f.symbols[0]) else null;
            for (f.symbols, 0..) |sym, si| {
                const props = obj.symbol(si);
                const name = definitionName(sym);
                const local = sym.linkage == .local or (sym.linkage == .imported and props.debug != null and sym.linkage.imported.spelling.len == 0);
                var kind: Symbol.Kind = .unspecified;
                if (props.debug) |original| {
                    kind = switch (original.kind) {
                        .unspecified => .unspecified,
                        .object => .object,
                        .function => .function,
                        .tls => .tls,
                    };
                } else if (name == null and sym.local_code == null) continue;
                const ref: image.Ref = .{ .fragment = fi, .symbol = si };
                var out: Symbol = .{ .name = undefined, .local = local, .weak = props.weak, .kind = kind, .at = undefined };
                if (sym.range()) |r| {
                    const p = ps[r.section];
                    if (!p.live) continue;
                    if (!local) {
                        const resolved = bound.resolve(ref);
                        if (resolved != .section or !std.meta.eql(resolved.section, ref)) continue;
                    }
                    const s = f.sections[r.section];
                    out.size = if (sym.local_code) |code| code.size orelse r.size else r.size;
                    const within = if (p.strings) |pieces| pieces.symbolOffset(r.offset, out.size) orelse continue else r.offset;
                    if (props.debug == null) out.kind = if (s.permissions == .code) .function else .object;
                    out.at = .{ .placed = .{
                        .class = p.class,
                        .address = l.sectionAddress(p, within),
                        .zero_fill = p.backed == 0,
                        .thread_offset = if (s.storage == .thread_local) p.offset + within - l.tls.?.offset else null,
                    } };
                } else if (props.value == .absolute) {
                    const v = props.value.absolute;
                    if (!local) {
                        const resolved = bound.resolve(ref);
                        if (resolved != .absolute or resolved.absolute != v) continue;
                    }
                    out.at = .{ .absolute = v };
                } else continue;
                out.name = if (props.debug) |original|
                    .{ .raw = original.name }
                else if (name) |named|
                    .{ .name = named }
                else if (parent) |named|
                    .{ .helper = .{ .parent = named, .role = sym.local_code.?.role, .symbol = si } }
                else
                    .{ .anonymous = .{ .role = sym.local_code.?.role, .fragment = fi, .symbol = si } };
                try visitor.symbol(out);
            }
        }
    }
};

/// A symbol `Layout.symbols` names.
pub const Symbol = struct {
    name: Name,
    local: bool,
    weak: bool,
    kind: Kind,
    size: usize = 0,
    at: union(enum) {
        placed: struct {
            class: Class,
            address: usize,
            zero_fill: bool,
            /// A thread-local's offset in the template.
            thread_offset: ?usize,
        },
        absolute: usize,
    },

    pub const Kind = enum { unspecified, object, function, tls };
    pub const Name = union(enum) {
        /// An input object's own spelling, as its format writes it.
        raw: [:0]const u8,
        name: image.Name,
        /// A generated body's helper: the body's name, its role and its symbol.
        helper: struct { parent: image.Name, role: []const u8, symbol: usize },
        anonymous: struct { role: []const u8, fragment: usize, symbol: usize },
    };
};

fn definitionName(sym: image.Symbol) ?image.Name {
    return switch (sym.linkage) {
        .global, .exported => |d| d.name,
        else => null,
    };
}

fn symbolName(sym: image.Symbol) ?image.Name {
    return switch (sym.linkage) {
        .local => null,
        .global, .exported => |d| d.name,
        .imported => |name| name,
    };
}

pub fn applyArch(arch: Arch, field: []u8, place: usize, value: FileBinding, addend: i64, kind: image.Kind) image.Error!void {
    return switch (arch) {
        .x86_64 => reloc.applyFile(field, place, value, addend, kind),
        .arm64 => arm64_reloc.applyFile(field, place, value, addend, kind),
    };
}

pub fn fieldWidth(arch: Arch, kind: image.Kind) Error!usize {
    return (switch (arch) {
        .x86_64 => reloc.fileWidth(kind),
        .arm64 => arm64_reloc.fileWidth(kind),
    }) orelse error.UnsupportedFixup;
}

pub fn add(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch error.InvalidImage;
}

pub fn alignUp(n: usize, alignment: usize) Error!usize {
    return (try add(n, alignment - 1)) & ~(alignment - 1);
}

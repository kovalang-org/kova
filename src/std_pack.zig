//! The installed standard library's development fragments. One mapped file per
//! form. The index holds offsets, not pointers; only selected entries are read.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const image = @import("native/image.zig");
const wire = @import("native/wire.zig");
const store = @import("store.zig");
const artifact = @import("std_artifact.zig");
const header = artifact.header;
const word = artifact.word;
const put = artifact.put;
const Plan = @import("core/plan.zig").Plan;

pub const Form = enum {
    hosted,
    written,

    fn stamp(form: Form) store.Key {
        var key = artifact.stamp("std code pack", "3");
        key.add(@tagName(form));
        key.add(&.{ 0, 0, 1 }); // no handoff or checking heap, development operators
        return key.finish();
    }
};

/// Union over the definition and everything reachable by relocation. The
/// planner needs these answers before it knows the final image form.
pub const Flags = packed struct(u32) {
    own_file: bool = false,
    seed: bool = false,
    simulated: bool = false,
    threaded: bool = false,
    c: u28 = 0,

    pub fn merge(f: *Flags, other: Flags) void {
        f.* = @bitCast(@as(u32, @bitCast(f.*)) | @as(u32, @bitCast(other)));
    }
};

const fp = @import("checker/fingerprints.zig");
const std_c = @import("std_c.zig");
// Embedded c.h can include host headers. Hash the resolved declarations
// once per library, without loading a header just for this check.
pub const HeaderHashes = artifact.HeaderHashes;
pub fn headerHashes(units: []const @import("checker.zig").Unit) !?HeaderHashes {
    var hashes: HeaderHashes = @splat(null);
    for (units) |unit| {
        const h = unit.c orelse continue;
        const i = std_c.moduleOf(h.shown) orelse return null;
        if (hashes[i] != null) continue;
        if (h.table == null or h.table.?.errors.len != 0) return null;
        hashes[i] = try fp.headerFingerprint(&h.table.?);
    }
    return hashes;
}

pub const Record = struct {
    name: []const u8,
    flags: Flags,
    modes: []const u8,
    body: u32,
};

pub const Pack = struct {
    bytes: []const u8,
    slots: usize,

    fn init(bytes: []const u8, form: Form) ?Pack {
        const slots = artifact.directoryCount(bytes, form.stamp()) orelse return null;
        if (slots == 0 or slots > (bytes.len - header) / 4) return null;
        return .{ .bytes = bytes, .slots = slots };
    }

    /// A name's slot starts from the hash it carries (`image.Name.hash`), so a lookup hashes nothing.
    pub fn lookup(pack: Pack, name: image.Name) ?Record {
        return pack.find(name.scope, name.spelling, name.hash);
    }

    fn find(pack: Pack, scope: []const u8, spelling: []const u8, hash: u64) ?Record {
        var i = hash % pack.slots;
        for (0..pack.slots) |_| {
            const at = word(pack.bytes, header + i * 4);
            if (at == 0 or at >= pack.bytes.len) return null;
            var r: wire.Reader = .{ .rest = pack.bytes[at..] };
            if (std.mem.eql(u8, r.bytes() catch return null, scope) and std.mem.eql(u8, r.bytes() catch return null, spelling)) {
                const flags: Flags = @bitCast(r.int(u32) catch return null);
                const modes = r.bytes() catch return null;
                const body = r.int(u32) catch return null;
                if (body >= pack.bytes.len) return null;
                return .{ .name = spelling, .flags = flags, .modes = modes, .body = body };
            }
            i = if (i + 1 == pack.slots) 0 else i + 1;
        }
        return null;
    }
};

pub const Installed = struct {
    maps: std.EnumArray(Form, ?Io.File.MemoryMap) = .initFill(null),
    packs: std.EnumArray(Form, ?Pack) = .initFill(null),

    pub fn open(a: A, io: Io, written: bool) Installed {
        var result: Installed = .{};
        const dir = std.process.executableDirPathAlloc(io, a) catch return result;
        for (std.enums.values(Form)) |form| {
            if (written and form == .hosted) continue;
            const input = artifact.open(a, io, dir, if (form == .written) "std-written.pack" else "std-hosted.pack") catch continue;
            defer input.file.close(io);
            var mm = input.file.createMemoryMap(io, .{ .len = input.size, .protection = .{ .read = true }, .populate = false }) catch continue;
            const pack = Pack.init(mm.memory, form) orelse {
                mm.destroy(io);
                continue;
            };
            result.maps.set(form, mm);
            result.packs.set(form, pack);
        }
        return result;
    }

    pub fn matchesHeaders(s: *const Installed, hashes: *const HeaderHashes) bool {
        for (s.packs.values) |item| if (item) |pack| {
            if (!artifact.matchesHeaders(pack.bytes, hashes)) return false;
        };
        return true;
    }

    // A run or test can turn out to need its own executable. Only skip
    // checking a function if it is available in either eventual form.
    pub fn function(s: *const Installed, id: ?[]const u8) ?Record {
        const name = id orelse return null;
        const hash = image.Name.hashOf(name);
        const record = s.packs.get(.written).?.find("kova", name, hash) orelse return null;
        if (s.packs.get(.hosted)) |other| _ = other.find("kova", name, hash) orelse return null;
        return record;
    }

    pub fn close(s: *Installed, io: Io) void {
        for (&s.maps.values) |*m| if (m.*) |*mm| mm.destroy(io);
    }
};

/// Defer the pack tail until the compiler has emitted its constants, so
/// objects named by both sources are defined just once. No other compiler
/// fragment can duplicate a definition here: a hit replaces emission.
pub const Link = struct {
    pack: Pack,
    queue: std.ArrayList(u32) = .empty,
    seen: image.NameMap(void) = .empty,

    pub fn request(l: *Link, a: A, name: image.Name) !bool {
        const r = l.pack.lookup(name) orelse return false;
        if (!(try l.seen.getOrPut(a, name)).found_existing) try l.queue.append(a, r.body);
        return true;
    }

    pub fn finish(l: *Link, a: A, out: *std.ArrayList(image.Fragment), constants: []const image.Fragment) !void {
        for (constants) |f| try l.seen.put(a, f.symbols[0].linkage.global.name, {});
        var i: usize = 0;
        while (i < l.queue.items.len) : (i += 1) {
            var reader: wire.Reader = .{ .rest = l.pack.bytes[l.queue.items[i]..] };
            var f = try reader.fragment(a);
            f.from_pack = true;
            try out.append(a, f);
            for (f.fixups) |fix| switch (f.symbols[fix.symbol].linkage) {
                .imported => |n| if (!l.seen.contains(n)) {
                    _ = try l.request(a, n);
                },
                else => {},
            };
        }
    }
};

const Entry = struct { flags: Flags = .{}, modes: []const u8 = &.{}, body_patch: usize = undefined };

pub fn encode(a: A, p: *const Plan, fragments: []const image.Fragment) ![]const u8 {
    var index: image.NameMap(usize) = .empty;
    const entries = try a.alloc(Entry, fragments.len);
    @memset(entries, .{});
    for (fragments, 0..) |f, i| {
        const name = f.symbols[0].linkage.global.name;
        try index.putNoClobber(a, name, i);
        for (f.symbols) |sym| std.debug.assert(sym.local_code == null);
    }
    for (p.entries.items) |job| {
        const e = &entries[index.get(job.name).?];
        const f = p.module.functionAt(job.function);
        if (f.c_call_mark == .thread_bound) e.flags.threaded = true;
        if (f.runtime == .os and std.mem.eql(u8, f.name, "sim_new")) e.flags.simulated = true;
        if (job.os) |op| if (@import("core/os.zig").binding(op)) |binding| {
            e.flags.own_file = binding.written_test;
        };
        if (p.module.hashing) |h| e.flags.seed = job.function == h.seed or job.function == h.bytes;
        if (f.body.facts) |facts| {
            const modes = try a.alloc(u8, f.params + 1);
            modes[0] = @backingInt(facts.template.signature.result.mode);
            for (modes[1..], 0..) |*m, i| m.* = @backingInt(facts.binding(facts.formal(@intCast(i))).type.mode);
            e.modes = modes;
        }
    }
    // Cycles (including recursive value recipes) share all image requirements.
    var changed = true;
    while (changed) {
        changed = false;
        for (fragments, entries) |f, *e| {
            const before: u32 = @bitCast(e.flags);
            for (f.fixups) |fix| switch (f.symbols[fix.symbol].linkage) {
                .imported => |n| {
                    if (index.get(n)) |i| {
                        e.flags.merge(entries[i].flags);
                    } else if (std.mem.startsWith(u8, n.scope, @import("native/symbols.zig").std_c_prefix)) {
                        const module = n.scope[@import("native/symbols.zig").std_c_prefix.len..];
                        for (@import("std_c.zig").modules, 0..) |m, i| if (std.mem.eql(u8, m, module)) {
                            e.flags.c |= @as(u28, 1) << @intCast(i);
                        };
                    }
                },
                else => {},
            };
            if (before != @as(u32, @bitCast(e.flags))) changed = true;
        }
    }
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const form: Form = if (p.hosted()) .hosted else .written;
    const slots = fragments.len * 2 + 1;
    var headers: HeaderHashes = @splat(null);
    for (p.module.c_headers) |h| headers[std_c.moduleOf(h.shown).?] = try fp.headerFingerprint(h.table);
    try artifact.writeHeader(w, form.stamp(), slots, &headers);
    try w.splatByteAll(0, slots * 4);
    // The checker probes declarations, not just the definitions the linker
    // will pull. Keep even colliding names out of the fragment pages.
    for (fragments, entries) |f, *e| {
        const n = f.symbols[0].linkage.global.name;
        var slot = n.hash % slots;
        while (word(out.written(), header + slot * 4) != 0) slot = (slot + 1) % slots;
        put(w.buffered(), header + slot * 4, w.end);
        try wire.putBytes(w, n.scope);
        try wire.putBytes(w, n.spelling);
        try w.writeInt(u32, @bitCast(e.flags), .little);
        try wire.putBytes(w, e.modes);
        e.body_patch = w.end;
        try w.writeInt(u32, 0, .little);
    }
    for (fragments, entries) |f, e| {
        put(w.buffered(), e.body_patch, w.end);
        try wire.writeFragment(w, f);
    }
    try artifact.finish(w);
    return out.written();
}

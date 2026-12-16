//! The installed standard library's development fragments. One mapped file per
//! form. The index holds offsets, not pointers; only selected entries are read.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const image = @import("image/image.zig");
const wire = @import("image/wire.zig");
const store = @import("store.zig");
const artifact = @import("std_artifact.zig");
const header = artifact.header;
const word = artifact.word;

pub const Form = enum {
    hosted,
    written,

    pub fn stamp(form: Form) store.Key {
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

    pub fn matchesHeaders(s: *const Installed, hashes: *const artifact.HeaderHashes) bool {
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

    pub fn opened(s: *const Installed) Opened {
        if (s.packs.get(.written) == null) return .none;
        return if (s.packs.get(.hosted) == null) .written else .both;
    }

    /// The packs a recorded build used, from this compiler's install, for a
    /// replay: a pack is an install input like the std prefix image. The
    /// mappings last as long as the process.
    pub fn reopen(a: A, io: Io, used: Opened) !?*const Installed {
        if (used == .none) return null;
        const s = try a.create(Installed);
        s.* = .open(a, io, used == .written);
        if (s.opened() != used) return error.MissingStdPack;
        return s;
    }
};

/// Which forms a build opened. Lookups depend on it: a function is linked
/// only when every open form has it.
pub const Opened = enum { none, written, both };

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

//! Fragment cache keys and result hashes, in the image builder's scope.
//! `frag FORM SYMBOL KEY HASH CODE DATA FIXUPS PC` hashes code, data, symbols
//! and fixups by name, and PC rows. `frag-order IMAGE FORM ORDINAL HASH` binds
//! every emitted fragment (including unkeyed fragments) to its zero-based
//! position before linking or selecting a hosted test's image. Emission lists
//! are numbered from one. Neither number is part of a cache key.
const std = @import("std");
const image = @import("../native/image.zig");
const plan = @import("../core/plan.zig");
const store = @import("../body_store.zig");
const C = @import("../checked.zig");
const fp = @import("../checker/fingerprints.zig");
const checks = @import("../result_hashes.zig");
const recipeKey = checks.recipeKey;
const digest = checks.digest;
const Blake3 = std.crypto.hash.Blake3;

pub var active: ?*State = null;

pub const State = struct {
    check: *checks.State = undefined,
    all_fragments: bool = false,
    qualify_images: bool = false,
    emitted_images: usize = 0,
    functions: image.NameMap(u32) = .empty,
    recipes: image.NameMap(fp.Body) = .empty,
    local_recipes: image.NameMap(fp.Body) = .empty,
    carried_recipes: image.NameMap(fp.Body) = .empty,
    image_key: ?store.Key = null,
    local_image_key: ?store.Key = null,
    carried_image_key: ?store.Key = null,
    operator_calls: image.NameMap([]const u32) = .empty,
};

pub fn prepareRecipes(p: *const plan.Plan) !void {
    const check = checks.active orelse return;
    const s = active.?;
    s.check = check;
    const keys = &s.check.keys.?;
    const names = &s.functions;
    names.clearRetainingCapacity();
    s.operator_calls.clearRetainingCapacity();
    s.image_key = null;
    try names.ensureTotalCapacity(s.check.a, @intCast(p.entries.items.len + p.exports.items.len + p.callbacks.items.len + p.closures.items.len + p.passes.items.len));
    for (p.entries.items) |e| if (p.module.functionAt(e.function).pack_flags == null) try names.put(s.check.a, e.name, e.function);
    for (p.exports.items) |e| try names.put(s.check.a, e.name, e.function);
    for (p.callbacks.items) |cb| switch (cb.target) {
        .kova => |target| try names.put(s.check.a, cb.name, target.function),
        .forward => {}, // C to C, no Kova body.
    };
    for (p.closures.items) |c| switch (c.binding) {
        inline .lexical, .named => |x| try names.put(s.check.a, c.name, x.function),
        .dynamic => {},
    };
    for (p.passes.items) |x| try names.put(s.check.a, x.name, x.function);
    for (p.tasks.items) |t| for (t.names) |n| try names.put(s.check.a, n, t.parent);
    s.local_image_key = null;
    s.carried_image_key = null;
    try planRecipes(s, p, keys, &s.recipes);
    if (s.check.local) |local| if (local != keys) try planRecipes(s, p, local, &s.local_recipes);
    if (s.check.carried) |carried| try planRecipes(s, p, carried, &s.carried_recipes);
}

fn planRecipes(s: *State, p: *const plan.Plan, keys: *const fp.Keys, recipes: *image.NameMap(fp.Body)) !void {
    recipes.clearRetainingCapacity();
    for (p.key_recipes.items) |r| if (!p.packedName(r.name)) try recipes.put(s.check.a, r.name, try recipeKey(keys, &.{r.ty}));
    for (p.clone_recipes.items) |r| if (r.body) |body| if (!p.packedName(r.name)) try recipes.put(s.check.a, r.name, try recipeKey(keys, &.{body.stored.source}));
    for (p.display_entries.items) |r| if (!p.packedName(r.name)) try recipes.put(s.check.a, r.name, try recipeKey(keys, &.{r.key.ty.source}));
    for (p.cleanup.steps.items) |step| {
        if (p.packedName(step.name)) continue;
        const args: []const C.Type = switch (step.body) {
            .drop, .boxed => |id| &.{p.cleanup.jobs.items[id].ty.source},
            .release, .leave_std => &.{},
        };
        try recipes.put(s.check.a, step.name, try recipeKey(keys, args));
    }
    for (p.visits.items) |visit| {
        const parent = switch (visit.operation) {
            .display => p.display_entries.items[visit.id].name,
            .equal, .hash => p.key_recipes.items[visit.id].name,
            .clone => p.clone_recipes.items[visit.id].name,
        };
        // A packed recursive stub always carries its visit.
        if (recipes.get(parent)) |key| try recipes.put(s.check.a, visit.name, key);
    }
    var witnesses = p.witness_index.iterator();
    while (witnesses.next()) |row| {
        const r = p.witness_tables.items[@backingInt(row.value_ptr.*)];
        if (p.packedName(r.name)) continue;
        const table = p.module.tables[row.key_ptr.*];
        const key = try recipeKey(keys, &.{ .ofNamed(table.iface), table.impl });
        try recipes.put(s.check.a, r.name, key);
        for (r.methods) |method| if (method) |m| try recipes.put(s.check.a, m.name, key);
    }
}

pub fn watchRecipe(name: image.Name) !?*checks.Scope {
    const check = checks.active orelse return null;
    return checks.watchReads(check, .{ .recipe = active.?.recipes.getPtr(name).? }, "recipe");
}

fn imageForm(p: *const plan.Plan) []const u8 {
    return if (p.library) "library" else if (p.system_link) "pic" else if (p.hosted()) "hosted" else "written";
}

fn eligible(keys: *const fp.Keys, body: *const fp.Body) bool {
    if (!body.publishable) return false;
    if (body.instance_of) |i| return keys.body(i).publishable;
    return true;
}

/// The unoptimised graph depends on declarations, not other bodies. Only a
/// graph without direct operator calls can publish under the early probe key.
/// Discover the rest here, including calls in generated code and operators
/// declined as leaves. Eligibility depends only on the operator's body.
pub fn noteOperators(p: *const plan.Plan, name: image.Name, g: *const @import("../core/graph.zig").Graph) !bool {
    if (checks.active == null) return false;
    const s = active.?;
    if (!s.check.dumping and s.check.store_handle == null) return false;
    var calls: std.ArrayList(u32) = .empty;
    for (g.insts.items) |inst| {
        if (inst.op != .call) continue;
        const callee = inst.op.call.callee;
        const i = @backingInt(callee);
        if (i >= p.entries.items.len) continue;
        const entry = p.entries.items[i];
        if (entry.dev_operator) try calls.append(s.check.a, entry.function);
    }
    if (calls.items.len == 0) return false;
    try s.operator_calls.put(s.check.a, name, calls.items);
    return true;
}

fn imageKey(base: store.Key, cached: *?store.Key, p: *const plan.Plan) store.Key {
    if (cached.*) |key| return key;
    var k = store.KeyBuilder.init(base, "fragment image", "1");
    k.add(imageForm(p));
    // `checks` is false only in release, which stores no fragments today; keyed so that can change.
    k.add(&.{ @intFromBool(p.handoff_entries != 0), @intFromBool(p.checked_heap), @intFromBool(p.optimise.dev_operators), @intFromBool(p.checks) });
    cached.* = k.finish();
    return cached.*.?;
}

/// The probe and the differential dump must agree on every input.
pub fn fragmentKey(s: *State, p: *const plan.Plan, own: image.Name) ?store.Key {
    const keys = &s.check.keys.?;
    return familyKey(s, keys, &s.recipes, &s.image_key, p, own);
}

/// Observe the actual world key on ordinary builds, without registering an alias.
fn observedFragmentKey(s: *State, p: *const plan.Plan, own: image.Name) ?store.Key {
    const keys = s.check.reportedKeys();
    if (keys == &s.check.keys.?) return fragmentKey(s, p, own);
    if (!allowed(s, own)) return null;
    return familyKey(s, keys, &s.local_recipes, &s.local_image_key, p, own);
}

/// The fragment's key in this build's world. The main family (an audit's
/// fine keys, sampled containment) must allow it too.
pub fn localFragmentKey(s: *State, p: *const plan.Plan, own: image.Name) !?store.Key {
    const local = s.check.local.?;
    const main = &s.check.keys.?;
    if (local == main) return fragmentKey(s, p, own);
    // Look the name up once for both families.
    const function = s.functions.get(own);
    const calls = s.operator_calls.get(own) orelse &.{};
    if (!allowedAs(s, own, function, calls)) return null;
    const key = keyOf(local, &s.local_recipes, &s.local_image_key, p, own, function, calls) orelse return null;
    // An audit's fine keys tell the next change's oracle what they published.
    if (!s.check.audit) return key;
    const w = s.check.world.?;
    if (function) |i| try w.alias(main.body(i).key, local.body(i).key);
    for (calls) |f| try w.alias(main.body(f).key, local.body(f).key);
    return key;
}

/// The key the previous world stored this fragment under, if the world
/// change carried every body it is keyed by.
pub fn carriedFragmentKey(s: *State, p: *const plan.Plan, own: image.Name) ?store.Key {
    const carried = s.check.carried orelse return null;
    if (!allowed(s, own)) return null;
    return familyKey(s, carried, &s.carried_recipes, &s.carried_image_key, p, own);
}

/// Containment vetoes and late eligibility live in the main family.
fn allowed(s: *State, own: image.Name) bool {
    return allowedAs(s, own, s.functions.get(own), s.operator_calls.get(own) orelse &.{});
}

fn allowedAs(s: *State, own: image.Name, function: ?u32, calls: []const u32) bool {
    const main = &s.check.keys.?;
    const body = if (function) |i| main.body(i) else s.recipes.getPtr(own) orelse return false;
    if (!eligible(main, body)) return false;
    for (calls) |f| if (!eligible(main, main.body(f))) return false;
    return true;
}

fn familyKey(s: *State, keys: *const fp.Keys, recipes: *image.NameMap(fp.Body), image_key: *?store.Key, p: *const plan.Plan, own: image.Name) ?store.Key {
    return keyOf(keys, recipes, image_key, p, own, s.functions.get(own), s.operator_calls.get(own) orelse &.{});
}

fn keyOf(keys: *const fp.Keys, recipes: *image.NameMap(fp.Body), image_key: *?store.Key, p: *const plan.Plan, own: image.Name, function: ?u32, calls: []const u32) ?store.Key {
    const body = if (function) |i| keys.body(i) else recipes.getPtr(own) orelse return null;
    if (!eligible(keys, body)) return null;
    var k = store.KeyBuilder.init(imageKey(keys.base, image_key, p), "fragment", "2");
    k.add(&body.key);
    k.add(own.scope);
    k.add(own.spelling);
    for (calls) |f| {
        const op = keys.body(f);
        if (!eligible(keys, op)) return null;
        k.add(&op.key);
    }
    return k.finish();
}

pub fn noteFragments(s: *State, p: *const plan.Plan, fragments: []const image.Fragment) !void {
    if (!s.check.dumping) return;
    const form = imageForm(p);
    // One build can emit the root and several cmd/ programs. Qualify the
    // differential's symbols before sorting mixes those images together.
    s.emitted_images += 1;
    const prefix = if (s.qualify_images) try std.fmt.allocPrint(s.check.a, "{d}:", .{s.emitted_images}) else "";
    if (s.check.prefix_diff) {
        try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "image\t{s}{s}\trelease={} system={} own-file={} handoffs={d} raw-pointers={}", .{ prefix, form, p.release, p.system_link, p.own_file, p.handoff_entries, p.test_raw_pointers }));
        for (p.roots, 0..) |root, i| {
            const f = p.module.functionAt(root);
            try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "root\t{s}{d}\t{s}\t{s}\t{s}", .{ prefix, i, f.file, f.identity orelse f.name, if (p.tests) @tagName(p.module.tests[i].io) else "program" }));
        }
        const std_c = @import("../std_c.zig");
        for (@import("../std_c_slots.zig").modules, std_c.called(p.module)) |name, used| {
            if (used) try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "std-c\t{s}{s}", .{ prefix, name }));
        }
        for (p.module.c_headers) |header| {
            for (header.names) |name| try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "c\t{s}{s}\t{s}", .{ prefix, header.shown, name }));
        }
    }
    for (fragments, 0..) |f, ordinal| {
        var code: Blake3 = .init(.{});
        var data: Blake3 = .init(.{});
        var pc: Blake3 = .init(.{});
        var fix: Blake3 = .init(.{});
        for (f.sections) |sec| {
            const h = if (sec.pc_table) &pc else if (sec.permissions == .code) &code else &data;
            var head: [96]u8 = undefined;
            h.update(std.fmt.bufPrint(&head, "{t}|{d}|{d}|{t}|", .{ sec.permissions, sec.alignment.toByteUnits(), sec.zero_fill, sec.storage }) catch unreachable);
            h.update(sec.bytes);
        }
        for (f.symbols) |sym| hashSymbol(&fix, sym);
        for (f.fixups) |x| {
            var buf: [96]u8 = undefined;
            fix.update(try std.fmt.bufPrint(&buf, "fixup|{d}|{d}|{d}|{d}|", .{ x.section, x.offset, @backingInt(x.kind), x.addend }));
            if (x.symbol < f.symbols.len) hashSymbol(&fix, f.symbols[x.symbol]);
        }
        const hc = digest(&code);
        const hd = digest(&data);
        const hf = digest(&fix);
        const hp = digest(&pc);
        var all: Blake3 = .init(.{});
        all.update(&hc);
        all.update(&hd);
        all.update(&hf);
        all.update(&hp);
        const payload = digest(&all);
        // Record the position before filtering out unkeyed or unnamed fragments.
        try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "frag-order\t{d}\t{s}\t{d}\t{x}", .{ s.emitted_images, form, ordinal, &payload }));

        const own = for (f.symbols) |sym| switch (sym.linkage) {
            .global, .exported => |d| break d.name,
            else => {},
        } else continue;
        const key = if (f.from_pack or s.check.prefix_diff) null else observedFragmentKey(s, p, own);
        if (key == null and !f.from_pack and !s.all_fragments) continue;
        const l = if (key) |k| try std.fmt.allocPrint(s.check.a, "{s}|{s}\t{x}", .{ own.scope, own.spelling, &k }) else try std.fmt.allocPrint(s.check.a, "{s}|{s}\t{s}:{s}:{s}|{s}", .{ own.scope, own.spelling, if (f.from_pack) "pack" else "raw", form, own.scope, own.spelling });
        try s.check.lines.append(s.check.a, try std.fmt.allocPrint(s.check.a, "frag\t{s}\t{s}{s}\t{x}\t{x}\t{x}\t{x}\t{x}", .{ form, prefix, l, &payload, &hc, &hd, &hf, &hp }));
    }
}

test "sorted fragment payload rows agree after a swap but order receipts differ" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: plan.Plan = .{
        .a = a,
        .module = .{ .types = .{}, .functions = .{}, .tests = &.{} },
        .convention = .sysv,
        .roots = &.{},
        .checked_heap = false,
        .system_link = false,
        .hosted_program = true,
        .optimise = .release,
    };
    const first: image.Fragment = .{
        .from_pack = true,
        .sections = &.{.{ .permissions = .code, .bytes = "body" }},
        .symbols = &.{.{ .linkage = .{ .global = .{ .name = .init("", "first"), .range = .{ .section = 0, .size = 4 } } } }},
    };
    var second = first;
    second.symbols = &.{.{ .linkage = .{ .global = .{ .name = .init("", "second"), .range = .{ .section = 0, .size = 4 } } } }};
    const helper: image.Fragment = .{ .sections = &.{.{ .permissions = .code, .bytes = "helper" }}, .symbols = &.{} };
    var left_check: checks.State = .{ .a = a, .dumping = true };
    var right_check = left_check;
    var left: State = .{ .check = &left_check };
    var right: State = .{ .check = &right_check };
    try noteFragments(&left, &p, &.{ first, second, helper });
    try noteFragments(&right, &p, &.{ second, helper, first });
    for ([_]*State{ &left, &right }) |s| {
        try std.testing.expectEqual(5, s.check.lines.items.len);
        std.mem.sort([]const u8, s.check.lines.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
    }
    for (left_check.lines.items[0..2], right_check.lines.items[0..2]) |lhs, rhs| {
        try std.testing.expect(std.mem.startsWith(u8, lhs, "frag\t"));
        try std.testing.expectEqualStrings(lhs, rhs);
    }
    const prefix = "frag-order\t1\thosted\t";
    for (left_check.lines.items[2..], right_check.lines.items[2..], 0..) |lhs, rhs, ordinal| {
        const slot = try std.fmt.allocPrint(a, "{s}{d}\t", .{ prefix, ordinal });
        try std.testing.expect(std.mem.startsWith(u8, lhs, slot));
        try std.testing.expect(std.mem.startsWith(u8, rhs, slot));
        try std.testing.expect(!std.mem.eql(u8, lhs, rhs));
    }
    // The unnamed helper moved from 2 to 1: the payload stayed the same.
    try std.testing.expectEqualStrings(left_check.lines.items[4][prefix.len + 2 ..], right_check.lines.items[3][prefix.len + 2 ..]);

    try noteFragments(&left, &p, &.{helper});
    try std.testing.expect(std.mem.startsWith(u8, left_check.lines.items[5], "frag-order\t2\thosted\t0\t"));
}

fn hashSymbol(h: *Blake3, sym: image.Symbol) void {
    var buf: [96]u8 = undefined;
    h.update(std.fmt.bufPrint(&buf, "sym|{t}|{s}|", .{ sym.storage, if (sym.local_code) |c| c.role else "" }) catch unreachable);
    switch (sym.linkage) {
        .local => |r| h.update(std.fmt.bufPrint(&buf, "L{d}:{d}:{d}", .{ r.section, r.offset, r.size }) catch unreachable),
        .global, .exported => |d| {
            h.update(std.fmt.bufPrint(&buf, "{s}{d}:{d}:{d}|", .{ if (sym.linkage == .global) "G" else "E", d.range.section, d.range.offset, d.range.size }) catch unreachable);
            h.update(d.name.scope);
            h.update("|");
            h.update(d.name.spelling);
        },
        .imported => |n| {
            h.update("I");
            h.update(n.scope);
            h.update("|");
            h.update(n.spelling);
        },
    }
    h.update(&.{0});
}

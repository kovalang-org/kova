#!/usr/bin/env python3
"""Pin checked expression tag access in core and the checked facts exporter, and the
lines of the files that import the MIR (`mir/mir.zig`) that pick out a store.

A store of a constant has no value operand (`Rules.zero_register`, `Rules.store_immediate`), so a store's operand 0 may be
its address: each listed line reads a store's operands only through `mir.memoryOperands`,
or reads none. A new one is listed once it does."""
import collections
from pathlib import Path
import re


# The paths it reads, from the repository root: `test.py fast` runs it after a change to one; any Zig file of the
# compiler may import the MIR.
READS = r'src/.*\.zig$'
TAG = re.compile(r'\.\s*kind\b(?!\s*=\s*[^=])|"kind"|@field\s*\(')
ALLOWED = {
    'core/action_audit.zig': collections.Counter({
        'return if (action.kind == .release_storage) .release else .none;': 1,
    }),
    'core/graph.zig': collections.Counter({
        # Only the fields of Graph.Rows, not checked expressions.
        'const list = &@field(r, field);': 1,
        'list.* = @field(g, field);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(g, field) = @field(r, field);': 1,
    }),
    'core/graph_receipt.zig': collections.Counter({
        # Serialize graph and plan rows, not checked expression tags.
        'try writeValue(w, @field(value, field));': 1,
        '.@"struct" => |info| inline for (info.field_names) |name| e.add(field, @field(value, name)),': 1,
    }),
    'mir/mir.zig': collections.Counter({
        # Only the fields of MIR Rows, not checked expressions.
        'const list = &@field(r, field);': 1,
        'list.* = @field(m, field);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(m, field) = @field(r, field);': 1,
    }),
    'mir/x86_64_env.zig': collections.Counter({
        # Map MIR and encoder tags, not checked expressions.
        'if (@backingInt(@field(M.Cond, name)) != @backingInt(@field(enc.Cond, x86_name))) @compileError("condition numbering: " ++ name);': 1,
        'inline else => |o| @field(enc.Alu, @tagName(o)),': 1,
        'inline else => |o| @field(enc.Shift, @tagName(o)),': 1,
        'inline else => |o| @field(enc.FloatWidth, @tagName(o)),': 1,
        'inline else => |o| @field(enc.FloatAlu, @tagName(o)),': 1,
    }),
    'core/opt_policy.zig': collections.Counter({
        # Set a named simplification flag, not a checked expression tag.
        '@field(parts.?, f) = true;': 1,
    }),
    'core/plan.zig': collections.Counter({
        'const payload: *const C.Expr.Kind = &x.kind;': 1,
        'if (action.kind == .drop and action.target == .temporary and action.target.temporary == id) return true;': 1,
        'if (action.kind == .drop) {': 1,
        'if (action.kind == .drop_remainder) {': 1,
        'try s.gap(.root, try std.fmt.allocPrint(s.plan.a, "cleanup action {s} on {s}", .{ @tagName(action.kind), @tagName(action.target) }));': 1,
    }),
    'core/translate.zig': collections.Counter({
        'const repr: @FieldType(V.Value, "repr") = switch (x.kind) {': 1,
        # Facts actions, not expression syntax.
        'while (rows.next(t.declaredTypes())) |row| switch (row[1].kind) {': 1,
        'switch (a.kind) {': 1,
        'return switch (a.kind) {': 1,
    }),
    'core/values.zig': collections.Counter({
        'return switch (a.kind) {': 1,
        'if (a.kind == .clear_live and a.target == .part) return a.target.part;': 1,
    }),
    'core/foreign.zig': collections.Counter({
        # C parameter declaration, not checked expression syntax.
        'for (sig.params, sig.kinds) |param, kind| switch (kind.kind) {': 1,
        'for (kinds, formals) |kind, ty| switch (kind.kind) {': 1,
    }),
    'core/abi/placement.zig': collections.Counter({
        # What a C ABI leaf holds, not checked expression syntax.
        'return switch (v.leaves[0].kind) {': 1,
    }),
    'core/c_entry.zig': collections.Counter({
        # How the export declaration passes a C parameter, not checked expression syntax.
        'out.* = switch (p.kind) {': 1,
        'const kind = if (p.kind == .string) "String" else try std.fmt.allocPrint(a, "{s}[]{s}", .{ if (p.kind == .mut_slice) "mut " else "", X.typeName(types, p.item) });': 1,
    }),
    'checker/facts.zig': collections.Counter({
        # Only the reusable builder tables named by Rows.
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(b, field) = @field(rows, field);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(rows, field) = @field(b, field);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(r, field).deinit(a);': 1,
        'const list = &@field(r, field);': 1,
        'inline for (@typeInfo(Rows).@"struct".field_names) |field| @field(b, field).deinit(b.rowAlloc());': 1,
        # Local evaluation, projection, and literal facts.
        # The second reads whether a returned local holds a nullable place (`?mut` name).
        'return switch (e.kind) {': 2,
        'if (output and b.writableResult()) switch (ptr.kind) {': 1,
        'const unwrap = ptr.kind == .payload or ptr.kind == .error_of;': 1,
        'try b.fresh.append(b.rowAlloc(), .{ .value = id, .kind = ptr.kind });': 1,
        'if (ptr.kind == .local) b.valueRow(id).setPlace(b.bindings.items[ptr.kind.local].place);': 1,
        'switch (ptr.kind) {': 3,
        'try b.ifOperands(w, ptr.kind.@"if");': 1,
        'else => try w.parts(ptr.kind),': 1,
        'const step: F.Projection.Step = switch (ptr.kind) {': 1,
        # A raw read's item stays a narrow read only behind an index that runs no code.
        'const raw_projection = raw_base != null and (step != .item or switch (ptr.kind.list_index.at.index.kind) {': 1,
        '} else if ((bin.op == .eq or bin.op == .ne) and (bin.lhs.kind == .null or bin.rhs.kind == .null)) {': 1,
        'const input: F.OccId = if (bin.lhs.kind == .null) @fromBackingInt(b.occurrences.items[@backingInt(first)].end) else first;': 1,
        # C declaration kind, not checked expression syntax.
        '.value => if (export_sig) |sig| switch (sig.kinds[i].kind) {': 1,
        # A read of a constant's storage through an inline projection or injection.
        'while (!operand.constant_array) operand = switch (operand.kind) {': 1,
        # New owner or static array at the evaluation itself.
        'if (value.kind != .array_lit) return false;': 1,
        'for (value.kind.array_lit) |item| if (b.ownsValue(item)) return false;': 1,
        'if (value.kind == .array_lit and (value.constant_array or value.kind.array_lit.len == 0)) return false;': 1,
        'return switch (value.kind) {': 1,
        # Facts action fields and test assertions, not expression syntax.
        'const kind: @FieldType(F.Action, "kind") = if (live) .set_live else .clear_live;': 1,
        'try std.testing.expectEqual(.drop, drop.kind);': 3,
        'try std.testing.expectEqual(.clear_live, actions.next(m.typeDecls()).?[1].kind);': 2,
        'try std.testing.expectEqual(.drop, action.kind);': 1,
        'if (action.kind == .drop and action.target == .temporary and action.target.temporary == object) dropped = true;': 1,
        'try std.testing.expectEqual(.drop, step.kind);': 1,
        'try std.testing.expectEqual(.clear_live, clear.kind);': 1,
        'try std.testing.expectEqual(.drop, result_drop.kind);': 1,
        'try std.testing.expectEqual(.drop, remainder.kind);': 1,
        'try std.testing.expectEqual(.set_live, action.kind);': 1,
        'try std.testing.expectEqual(.release_storage, release.kind);': 2,
        'while (actions.next(m.typeDecls())) |pair| try std.testing.expect(pair[1].kind != .release_storage);': 1,
        'const kind: @FieldType(F.Action, "kind") = if (edge.select == .home) .set_live else .clear_live;': 1,
        'try std.testing.expectEqual(kind, step.kind);': 1,
        'if (step.kind == .drop and step.target == .binding and step.target.binding == binding) {': 1,
        'if (step.kind != .drop or step.target != .temporary or step.target.temporary != root.value) continue;': 1,
        'try std.testing.expectEqual(.end_storage, after.kind);': 1,
        'if (action.kind != .drop) continue;': 1,
        'try std.testing.expectEqual(.end_storage, end.kind);': 1,
        'try std.testing.expectEqual(.set_live, update.kind);': 1,
        'try std.testing.expectEqual(.clear_live, actions.next(types).?[1].kind);': 1,
        'if (action.kind != .set_live) continue;': 1,
        'while (actions.next(m.typeDecls())) |row| if (row[1].kind != .end_storage) try owned.append(a, row[1]);': 1,
    }),
}

# A MIR store picked out of an instruction: a switch prong, a tag test, its payload.
STORE = re.compile(r'^[ \t]*(?:inline[ \t]+)?(?:\.\w+[ \t]*,[ \t]*)*\.store\b[ \t]*(?:,[ \t]*\.\w+[ \t]*)*,?[ \t]*(?:=>|$)'
                   r'|\.store\b[ \t]*(?:,[ \t]*\.\w+[ \t]*)*=>|\bop[ \t]*[!=]=[ \t]*\.store\b|\.store[ \t]*[!=]=|\b[oO]p\.store\b'
                   r'|\.store\b.*\bactiveTag\b|\bactiveTag\b.*\.store\b|\bOp,[ \t]*"store"', re.M)
STORE_READERS = {
    'mir/emit.zig': collections.Counter({
        '.load, .store => |mem| access: {': 1,
    }),
    'mir/emit_arm64.zig': collections.Counter({
        '.load, .store => |mem| if (mem.ty.isFloat())': 1,
        # A pair's two stores: their types and places; operands through `memoryOperands`.
        'if (second.block != first.block or first.op != .store or second.op != .store) return false;': 1,
        'const mems = [2]M.Memory{ first.op.store, second.op.store };': 1,
    }),
    'mir/frame.zig': collections.Counter({
        # Slot lifetimes and flag slots: the address and type alone.
        '.store, .load => |mem| if (mem.slot) |s| if (!m.slots[@backingInt(s)].bounded) {': 1,
        'const initializes = i.op == .store and mem.offset == 0 and mem.ty.bytes() == m.slots[k].size;': 1,
        'fn flagSlot(m: *const M.Func, mem: @FieldType(M.Op, "store")) bool {': 1,
        '.store => |mem| if (flagSlot(m, mem)) if (M.memoryOperands(i.op, m.uses(i)).value) |stored| {': 1,
        '.load, .store => |mem| {': 1,
    }),
    'mir/mir.zig': collections.Counter({
        # The accessor itself.
        '.load, .store => |mem| mem,': 1,
        # `Func.leaf`: the tag alone, no operand.
        '.parameter, .call_part, .copy, .div, .shift, .shift_imm, .imm, .lea, .lea_disp, .load, .store, .canonical, .alu, .alu_imm, .alu_shifted, .alu_mem, .alu_rmw, .mul, .mul_imm => {},': 1,
        'std.debug.assert(src.len == address or (op == .store and src.len == address + 1));': 1,
        '.store => |mem| {': 1,
        'i.op.store.ty = ty;': 1,
        # The graph's store, selected.
        '.store => |st| try selectMemory(m, g, defs, g.ty(st.value), st.pointer, null, st.value, null, frame),': 1,
        # The graph's store a read-modify-write writes (`rmwOf`): its pointer and value.
        '.store => |st| st,': 1,
        'try expectEqual(slot, rows[1].op.store.slot.?);': 1,
        'try expectEqual(8, rows[1].op.store.offset);': 1,
        'try expectEqual(9, rows[1].op.store.imm);': 1,
        'try expectEqual(.store, std.meta.activeTag(store.op));': 1,
    }),
    'core/opt/variant.zig': collections.Counter({
        # The graph's stores.
        '.store => |s| {': 1,
        '.store => |st| .{ st.pointer, 1 },': 1,
    }),
    'core/opt/inline.zig': collections.Counter({
        # The graph's stores: a caller's home accesses.
        '.store => |st| {': 1,
    }),
}


def accesses(code, pattern=TAG):
    # Search across line boundaries too: a formatted alias may split the dot
    # from its field name. Keep the matched source line and count duplicates.
    code = '\n'.join(line for line in code.splitlines() if not line.lstrip().startswith('//'))
    found = collections.Counter()
    seen = set()
    for tag in pattern.finditer(code):
        start = code.rfind('\n', 0, tag.start()) + 1
        end = code.find('\n', tag.end())
        if start not in seen:
            found[code[start:end if end >= 0 else len(code)].strip()] += 1
            seen.add(start)
    return found


def check(path, expected):
    found = accesses(path.read_text())
    extra, missing = found - expected, expected - found
    assert not extra and not missing, (path, 'unexpected', extra, 'unused allowance', missing)


if __name__ == '__main__':
    # Direct reads, aliases and field-name indirection must all count, even
    # when mixed with an allowed local read in the facts exporter.
    local = 'switch (ptr.kind) {'
    for forbidden in ('if (arg.kind == .local) {}',
                      'const tagged = (value.*)\n    .\n    kind;',
                      'const name = "kind";\nreturn @field(node, name);'):
        assert accesses(local + '\n' + forbidden) - accesses(local), forbidden
    src = Path(__file__).resolve().parents[1] / 'src'
    sources = sorted((src / 'core').glob('*.zig')) + sorted((src / 'mir').glob('*.zig')) + [
        src / 'checker/facts.zig', src / 'core/abi/placement.zig', src / 'driver/plan_receipt.zig',
    ]
    for source in sources:
        check(source, ALLOWED.get(source.relative_to(src).as_posix(), collections.Counter()))
    # Each way to pick out a store counts; an encoder's `.store` access does not.
    for picked in ('.store => |mem| try e.put(src[0]),', '.load,\n.store,\n=> {', 'if (i.op != .store) continue;',
                   'const ty = row.op.store.ty;', 'inline .store, .load => |mem| {}',
                   'if (std.meta.activeTag(i.op) == .store) {}', 'switch (i.op) { .store => |m| f(m), else => {} }',
                   'if (.store == i.op) {}', 'if (i.op == M.Op.store) {}'):
        assert accesses(picked, STORE), picked
    assert not accesses('try w.e.memory(.store, .b8, Reg.zr, Reg.sp, 0);\nif (how == .store) {}', STORE)
    for source in sorted(src.rglob('*.zig')):
        text = source.read_text()
        if source.name != 'mir.zig' and not re.search(r'@import\("[^"]*\bmir\.zig"\)', text):
            continue
        name = source.relative_to(src).as_posix()
        found, expected = accesses(text, STORE), STORE_READERS.get(name, collections.Counter())
        extra, missing = found - expected, expected - found
        assert not extra, (f'{name}: a MIR store is picked out at {list(extra)}. A store of a constant has no value '
                           'operand: read its operands only through `M.memoryOperands`, then list the line in '
                           "tools/core_lint.py's STORE_READERS")
        assert not missing, (name, 'unused STORE_READERS allowance', missing)
    print("core and checked facts: expression tag reads confined to named accesses; MIR stores' readers listed")

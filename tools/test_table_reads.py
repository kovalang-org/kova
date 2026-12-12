"""The direct-read lint and its mechanical fix agree on both sides of checking."""
import unittest

import table_reads as reads


class TableReads(unittest.TestCase):
    def migrate(self, name, source, lines):
        checker = name.startswith('checker/')
        self.assertCountEqual([n for n, _ in reads.findings(source, checker)], lines)
        path = reads.ROOT / 'src' / name
        fixed = reads.rewrite(source, checker, path)
        self.assertEqual(list(reads.findings(fixed, checker)), [])
        self.assertEqual(reads.rewrite(fixed, checker, path), fixed)
        return fixed

    def test_checker(self):
        fixed = self.migrate('checker/example.zig', '''fn example() void {
    const sig = &c.table.sigs[ids[k]];
    const t = c.table.types()[sig.owner.?];
    const name = &ts.list.items[i].name;
    const ct = c.table.consts.list[k];
    for (c.table.sigs[1..]) |s| use(s);
    const rows = c.table.types();
    use(rows[i]);
}''', [2, 3, 4, 5, 6, 8])
        self.assertIn('const sig = c.table.sigAt(ids[k]);', fixed)
        self.assertIn('c.table.typeAt(sig.owner.?).*', fixed)
        self.assertIn('&ts.typeAt(i).name', fixed)
        self.assertIn('c.table.consts.at(k).*', fixed)
        self.assertIn('c.table.allSigs()[1..]', fixed)
        self.assertIn('infoAt(rows, i).*', fixed)

    def test_checked_functions_before_module_assembly(self):
        fixed = self.migrate('checker/example.zig', '''fn visit(functions: []const C.Function) void {
    const source = m.functions.items[x.func].body;
    const f = &m.functions.items[i];
    use(functions[i]);
    for (module.functions) |g| use(g);
}''', [2, 3, 4, 5])
        self.assertIn('C.functionRow(m.functions.items, x.func).body', fixed)
        self.assertIn('const f = C.functionRow(m.functions.items, i);', fixed)
        self.assertIn('C.functionRow(functions, i).*', fixed)
        self.assertIn('module.allFunctions()', fixed)

    def test_walks_through_slices(self):
        fixed = self.migrate('checker/habits/example.zig', '''fn example(infos: []const TypeInfo) void {
    const rows = c.table.types();
    for (rows) |row| use(row);
    for (ids, infos) |id, info| use(id, info);
}''', [3, 4])
        self.assertIn('for (allInfos(rows))', fixed)
        self.assertIn('for (ids, allInfos(infos))', fixed)
        fixed = self.migrate('core/example.zig', '''fn example(decls: []const C.TypeDecl) void {
    const rows = p.module.typeDecls();
    for (rows[0..n]) |row| use(row);
    use(decls[i]);
    for (m.functions) |f| use(f);
}''', [3, 4, 5])
        self.assertIn('allDecls(rows)[0..n]', fixed)
        self.assertIn('declAt(decls, i).*', fixed)
        self.assertIn('m.allFunctions()', fixed)

    def test_checked_slices_keep_their_kind_in_the_checker(self):
        fixed = self.migrate('checker/example.zig', '''fn example(ts: []const C.TypeDecl) void {
    const rows = module.typeDecls();
    const funcs = m.functions.items;
    use(rows[i]);
    use(ts[i]);
    use(funcs[i]);
}''', [4, 5, 6])
        self.assertIn('declAt(rows, i).*', fixed)
        self.assertIn('declAt(ts, i).*', fixed)
        self.assertIn('C.functionRow(funcs, i).*', fixed)

    def test_export_adapter_helpers(self):
        self.assertRegex('src/c_exports.zig', reads.READS)
        self.migrate('c_exports.zig', '''fn typeName(types: []const C.TypeDecl, i: u32) []const u8 {
    return types[i].name;
}''', [2])

    def test_other_receivers_cannot_bypass_the_lint(self):
        for checker, code in [
            (True, 'fn walk(k: *const Consts) void { for (k.list) |c| use(c); }'),
            (False, 'fn walk(input: C.Module) void { for (input.types) |t| use(t); }'),
        ]:
            self.assertTrue(list(reads.findings(code, checker)), code)

    def test_lowering(self):
        fixed = self.migrate('core/example.zig', '''fn example() void {
    const facts = p.module.functions[i].body.facts;
    const types = p.module.types;
    const decl = &types[i];
}''', [2, 3, 4])
        self.assertIn('p.module.functionAt(i).body.facts', fixed)
        self.assertIn('p.module.typeDecls()', fixed)
        self.assertIn('const decl = declAt(types, i);', fixed)

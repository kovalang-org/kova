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
    const rows = c.table.types();
    use(rows[i]);
}''', [2, 3, 4, 5, 7])
        self.assertIn('const sig = c.table.sigAt(ids[k]);', fixed)
        self.assertIn('c.table.typeAt(sig.owner.?).*', fixed)
        self.assertIn('&ts.typeAt(i).name', fixed)
        self.assertIn('c.table.consts.at(k).*', fixed)
        self.assertIn('infoAt(rows, i).*', fixed)

    def test_checked_functions_before_module_assembly(self):
        fixed = self.migrate('checker/example.zig', '''fn visit(rows: *const C.Functions) void {
    const source = rows[x.func].body;
    const f = &rows[i];
    use(module.functions[i]);
}''', [2, 3, 4])
        self.assertIn('C.functionRow(rows, x.func).body', fixed)
        self.assertIn('const f = C.functionRow(rows, i);', fixed)
        self.assertIn('module.functionAt(i).*', fixed)

    def test_walks_and_ranges_require_a_choice_of_runs(self):
        for checker, source in [
            (True, '''fn example(infos: Infos) void {
    const rows = c.table.types();
    for (rows) |row| use(row);
    for (ids, infos) |id, info| use(id, info);
    for (c.table.sigs[1..]) |s| use(s);
}'''),
            (False, '''fn example(decls: C.Decls) void {
    const rows = p.module.typeDecls();
    for (rows[0..n]) |row| use(row);
    for (decls) |d| use(d);
    for (m.functions) |f| use(f);
}'''),
        ]:
            self.assertCountEqual([n for n, _ in reads.findings(source, checker)], [3, 4, 5])
            self.assertEqual(reads.rewrite(source, checker, reads.ROOT / 'example.zig'), source)

    def test_no_direct_indexing_of_either_run(self):
        for checker in (True, False):
            for expr in ('rows.local[i]', 'rows.frozen[i]', 'rows.local.items[i]'):
                self.assertTrue(list(reads.findings(expr, checker)), expr)

    def test_split_walks_cannot_bypass_the_read_hook(self):
        for checker in (True, False):
            for run in ('rows.frozen', 'rows.local', 'rows.local.items', 'rows.local[1..]',
                        'table.types().local', 'input.typeDecls().frozen'):
                code = f'for (ids, {run}) |id, row| use(id, row);'
                self.assertTrue(list(reads.findings(code, checker)), code)
            for expr in ('rows.local[1..][i]', 'rows.changed.getPtr(i)', 'rows.changed.?.get(i)',
                         'rows.changed.values()', 'rows.frozen.get(i)', 'rows.frozen.all()',
                         'rows.frozen.ptr[i]', 'table.signatureRows().get(i)'):
                self.assertTrue(list(reads.findings(expr, checker)), expr)

    def test_checked_views_keep_their_kind_in_the_checker(self):
        fixed = self.migrate('checker/example.zig', '''fn example(ts: C.Decls, infos: Infos) void {
    const rows = module.typeDecls();
    use(rows[i]);
    use(ts[i]);
    use(infos[i]);
}''', [3, 4, 5])
        self.assertIn('declAt(rows, i).*', fixed)
        self.assertIn('declAt(ts, i).*', fixed)
        self.assertIn('infoAt(infos, i).*', fixed)

    def test_export_adapter_helpers(self):
        self.assertRegex('src/c_exports.zig', reads.READS)
        self.migrate('c_exports.zig', '''fn typeName(types: C.Decls, i: u32) []const u8 {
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
    const types = p.module.typeDecls();
    const decl = &types[i];
}''', [2, 4])
        self.assertIn('p.module.functionAt(i).body.facts', fixed)
        self.assertIn('p.module.typeDecls()', fixed)
        self.assertIn('const decl = declAt(types, i);', fixed)

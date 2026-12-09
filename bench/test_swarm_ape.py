"""The real program's edits (ape.py) apply the same change in every language, each anchor where it must be, the same
way for the same seed; a drifted port fails; test counts are read from each tool's output; the report renders the
real program's section apart from the generated program's."""

from pathlib import Path
import sys
import unittest

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
import ape  # noqa: E402
from swarm_report import headline  # noqa: E402
import swarm_report  # noqa: E402

TESTS = {'go': lambda name: name.endswith('_test.go') or '/testdata/' in name,
         'rust': lambda name: name.endswith('_test.rs') or '/testdata/' in name,
         'kova': lambda name: name.endswith('.test.kova') or '/testdata/' in name}


def diff(before, after):
    return {name for name, text in after.items() if before[name] != text}


class EditsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tasks = [ape.Program().edits(seed) for seed in (64, 65)]

    def test_every_anchor_holds_in_every_language_along_a_task_and_its_split_edits(self):
        start = ape.Program()
        for edits in self.tasks:
            more = edits[-1][1].edits('split', ('leaf', 'core', 'signature'))
            for lang in ape.LANGS:
                for _, program in edits + more:
                    ape.check(program.sources(lang), lang, program.state)  # sources() checked it too
            self.assertEqual(sorted(kind for kind, _ in edits), sorted(ape.EDITS))
        for lang in ape.LANGS:
            self.assertEqual(start.sources(lang), ape.original(lang))

    def test_each_kind_edits_its_module_and_the_tests_that_check_it(self):
        where = {'leaf': {'board'}, 'core': {'task'}, 'signature': {'task', 'board', 'finish', 'set'}}
        for lang in ape.LANGS:
            before = ape.Program()
            for kind, program in self.tasks[0]:
                changed = diff(before.sources(lang), program.sources(lang))
                code = {name for name in changed if not TESTS[lang](name)}
                self.assertEqual(code, {ape.path(lang, role) for role in where[kind]}, (lang, kind))
                self.assertTrue(changed - code, f'{lang} {kind}: no test expectation changed')
                before = program

    def test_the_same_seed_gives_the_same_trees_and_tasks_differ(self):
        again = ape.Program().edits(64)
        for lang in ape.LANGS:
            self.assertEqual([p.sources(lang) for _, p in again], [p.sources(lang) for _, p in self.tasks[0]])
            self.assertNotEqual(self.tasks[0][-1][1].sources(lang), self.tasks[1][-1][1].sources(lang))
        self.assertEqual([s for _, s in ape.edit_states(64)], [p.state for _, p in self.tasks[0]])

    def test_the_tests_side_can_be_left_out(self):
        _, first = self.tasks[0][0]
        for lang in ape.LANGS:
            code = ape.apply(ape.original(lang), lang, ape.State(), first.state, expectations=False)
            self.assertTrue(code)
            self.assertFalse([name for name in code if TESTS[lang](name)])

    def test_a_drifted_port_fails_the_edit(self):
        files = ape.original('rust')
        name = ape.path('rust', 'set')
        files[name] = files[name].replace('task::join_ids(&path)', 'task::join_ids(&path[..])')
        state = ape.State(separator=True, arrow=42)
        with self.assertRaisesRegex(ValueError, 'occurs 0 times, expected 1'):
            ape.apply(files, 'rust', ape.State(), state)
        files = ape.original('kova')
        name = ape.path('kova', 'board_test')
        files[name] += '// all done; ape set\n'
        with self.assertRaisesRegex(ValueError, 'all done; ape set'):
            ape.check(files, 'kova', ape.State())


class CountTest(unittest.TestCase):
    def test_go_counts_the_packages_that_ran(self):
        packages = {'m/a': 3, 'm/b': 5}
        out = 'ok  \tm/a\t(cached)\n?   \tm\t[no test files]\nok  \tm/b\t0.104s\n'
        self.assertEqual(ape.tests_run('go', out, packages), (5, 8))
        with self.assertRaises(ValueError):
            ape.tests_run('go', 'ok  \tm/a\t(cached)\n', packages)

    def test_the_generated_program_counts_its_go_packages_from_its_module(self):
        from graph import Graph
        graph = Graph.seeded('1k', 1611, 3)
        packages = ape.go_tests(graph.sources('go'))
        self.assertEqual(sum(packages.values()), graph.test_count)
        self.assertIn('example.org/buildcompare', packages)  # the test that calls every module
        self.assertTrue(all(pkg.startswith('example.org/buildcompare') for pkg in packages))
        # After a leaf edit only the leaf's package runs again.
        leaf = graph.leaves[0].name
        out = ''.join(f'ok  \t{pkg}\t{"0.010s" if pkg.endswith("/" + leaf) else "(cached)"}\n' for pkg in packages)
        self.assertEqual(ape.tests_run('go', out, packages), (3, graph.test_count))

    def test_cargo_and_kova(self):
        self.assertEqual(ape.tests_run('rust', 'test result: ok. 102 passed; 0 failed; 0 ignored; 0 measured\n'),
                         (102, 102))
        self.assertEqual(ape.tests_run('kova', 'cached  x "y"\n102 tests: 102 passed, 0 failed, 30 cached\n'),
                         (72, 102))
        self.assertEqual(ape.tests_run('kova', '3 tests: 3 passed, 0 failed\n'), (3, 3))
        # The one-file program has one test, which kova test names in the singular.
        self.assertEqual(ape.tests_run('kova', '1 test: 1 passed, 0 failed, 1 cached\n'), (0, 1))
        for lang in 'rust', 'kova':
            with self.assertRaisesRegex(ValueError, 'printed'):
                ape.tests_run(lang, 'running 0 tests\n')

    def test_the_versions_size_as_their_readmes_count(self):
        sizes = {lang: ape.size(lang, ape.original(lang)) for lang in ape.LANGS}
        self.assertEqual(sizes, dict(go=dict(program=2910, tests=3700), rust=dict(program=3303, tests=5094),
                                     kova=dict(program=3566, tests=4088)))
        self.assertEqual({lang: ape.test_count(lang, ape.original(lang)) for lang in ape.LANGS},
                         dict(go=101, rust=102, kova=102))


def op(name, kind, wall=1, **extra):
    return dict(op=name, edit=0 if kind == 'first' else 1, kind=kind, wall_ns=wall * 10**9, user_us=10**6, sys_us=0,
                max_rss_kib=1, **extra)


def receipt():
    usage = dict(sources=dict(bytes=1, blocks=1), tool=dict(bytes=1, blocks=1))
    run = {'kova': (72, 102), 'go': (60, 101)}
    cells = []
    for lane in 'kova', 'go':
        ran, total = run[lane]
        ops = [op('test', 'first', tests_run=total, tests=total), op('test', 'leaf', tests_run=ran, tests=total)]
        phase = dict(tasks=[dict(end_ns=2 * 10**9, ops=ops)], wall_ns=2 * 10**9, peak_bytes=2**20,
                     process_peak_bytes=2**20)
        split = dict(kind='leaf', build=op('build', 'leaf'), test=op('test', 'leaf', 3, tests_run=ran, tests=total))
        if lane == 'go':
            split['tests_build'] = op('test', 'leaf', 2)
        cells.append(dict(lane=lane, size=ape.NAME, k=1, seed=1, loop='test', round=0, dev=phase,
                          release=dict(phase, tasks=[dict(end_ns=1, ops=[op('release', 'first')])]),
                          disk=dict(repo=usage, machine=dict(start=None, setup=None, dev=None, release=None),
                                    worktrees=[dict(dev=usage, release=usage)]), split=[split]))
    return dict(loop='test', lanes=['kova', 'go', 'rust'], sizes=[ape.NAME], widths=[1], cells=cells, lines={},
                ape=dict(lines=dict(go=dict(program=2910, tests=3700), kova=dict(program=3674, tests=4090),
                                    rust=dict(program=3298, tests=5094)),
                         tests=dict(go=101, kova=102, rust=102),
                         oracle=dict(kova=dict(dev='pass', release='pass'), go=dict(dev='pass', release='pass'),
                                     rust=dict(dev='fail', release='pass'))))


class ReportTest(unittest.TestCase):
    def test_the_real_program_has_its_own_section(self):
        text = swarm_report.real(receipt())
        self.assertIn('## The real program: ape', text)
        self.assertIn('Go 2,910 and 3,700 (101 tests)', text)
        self.assertIn('Rust: development fail, release pass', text)
        self.assertIn('Not timed, failing it: Rust.', text)
        self.assertIn('| Kova | 1 | 102 [102, 102] of 102 | 72 [72, 72] of 102 | — | — |', text)
        self.assertIn('| Go | 1 | 1.000 / 1.000 | 2.000 / 1.000 | 3.000 / 1.000 | 60 of 101 |', text)
        self.assertIn('| Kova | 1 | 1.000 / 1.000 | none: one command builds and runs | 3.000 / 1.000 | 72 of 102 |', text)

    def test_the_headline_stays_the_generated_programs(self):
        with self.assertRaisesRegex(SystemExit, 'generated program'):
            headline(receipt(), ape.NAME, 1)


if __name__ == '__main__':
    unittest.main()

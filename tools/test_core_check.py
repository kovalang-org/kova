"""Core agreement routing, containment, and deadlines without running Kova."""
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
import io
import json
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import core_casebook as book
import core_check
import core_computed
import core_programs


class Sections(unittest.TestCase):
    def test_paths_route_exact_fixtures(self):
        self.assertEqual(core_check.routed_sections(('tools/core_cases/record_success/deleted.kova',)), ('places', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('tools/core_cases/record_success_extra/main.kova',)), core_check.SMOKE)
        self.assertEqual(core_check.routed_sections(('bench/set/kova/src/main.kova',)), ('iteration', 'collections', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('bench/build_scale/gen.py',)), ('scale', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('tools/core_check.py',)), core_check.SMOKE)
        self.assertEqual(set(core_check.routed_sections(('tools/core_casebook.py',))), {'scale', 'iteration', 'workloads', 'collections',
                         *book.COMPUTED})
        self.assertEqual(set(core_check.routed_sections(('tools/core_computed.py',))), set(book.COMPUTED))
        self.assertEqual(set(core_check.routed_sections(('tools/core_programs.py',))), {*core_programs.SECTIONS, *core_check.SMOKE})

    def test_unregistered_core_route_paths_still_run_smoke(self):
        for path in ('tests/cases/native/dev_core_field_read/main.kova',
                     'tools/core_cases/new_fixture/main.kova', 'compiler/src/core/README.md'):
            with self.subTest(path=path):
                self.assertEqual(core_check.routed_sections((path,)), core_check.SMOKE)

    def test_registered_paths_exist(self):
        for name, spec in core_check.SECTIONS.items():
            for path in spec.paths:
                self.assertTrue((core_check.ROOT / path).exists(), (name, path))

    def pair(self, root):
        native, llvm = (root / role / 'kova' for role in ('native', 'reference'))
        for binary in (native, llvm):
            assets = binary.with_name('kova-runtime')
            assets.mkdir(parents=True)
            (assets / 'std-prefix.image').write_text('image')
            binary.write_text(binary.parent.name)
        self.enterContext(patch.dict(os.environ, KOVA_SELFHOST_RUNTIME_BIN=str(native.parent)))
        return core_check.Compilers(native, llvm, verify_lowered=True)

    def test_cli_selects_sections_and_bounds_worker_count(self):
        with (TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()),
              patch.object(core_check, 'run_sections', return_value=0) as run):
            pair = self.pair(Path(tmp).resolve())
            args = [str(pair.native), 'out', '--llvm-oracle', str(pair.llvm)]
            self.assertEqual(core_check.main([*args, '--sections', 'scalar,text,scalar', '--jobs', '2']), 0)
            run.assert_called_once_with(pair, Path('out').resolve(), ('text', 'scalar'), 2)
            run.reset_mock()
            self.assertEqual(core_check.main([*args, '--jobs', '3']), 0)
            run.assert_called_once_with(pair, Path('out').resolve(), tuple(core_check.SECTIONS), 3)

    def test_cli_requires_independent_compilers_and_assets(self):
        with TemporaryDirectory() as tmp, redirect_stderr(io.StringIO()), patch.object(core_check, 'run_sections') as run:
            pair = self.pair(Path(tmp))
            args = [str(pair.native), 'out']
            with self.assertRaises(SystemExit):
                core_check.main(args)
            alias = pair.llvm.with_name('alias')
            alias.hardlink_to(pair.native)
            pair.llvm.write_bytes(pair.native.read_bytes())
            for other in (alias, pair.llvm):
                with self.assertRaises(SystemExit):
                    core_check.main([*args, '--llvm-oracle', str(other)])
            pair.llvm.write_text('reference')
            with patch.dict(os.environ, KOVA_SELFHOST_RUNTIME_BIN=str(pair.llvm.parent)), self.assertRaises(SystemExit):
                core_check.main([*args, '--llvm-oracle', str(pair.llvm)])
            pair.llvm.with_name('kova-runtime').joinpath('std-prefix.image').write_bytes(b'')
            with self.assertRaises(SystemExit):
                core_check.main([*args, '--llvm-oracle', str(pair.llvm)])
            run.assert_not_called()

    def test_cli_own_llvm_uses_one_compiler_for_both_sides(self):
        with (TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()),
              patch.object(core_check, 'run_sections', return_value=0) as run):
            pair = self.pair(Path(tmp).resolve())
            args = [str(pair.native), 'out', '--own-llvm']
            self.assertEqual(core_check.main([*args, '--sections', 'scalar']), 0)
            run.assert_called_once_with(replace(pair, llvm=pair.native), Path('out').resolve(), ('scalar',), 1)
            run.reset_mock()
            with self.assertRaises(SystemExit):
                core_check.main([*args, '--llvm-oracle', str(pair.llvm)])
            with patch.dict(os.environ, KOVA_SELFHOST_RUNTIME_BIN=str(pair.llvm.parent)), self.assertRaises(SystemExit):
                core_check.main(args)
            run.assert_not_called()

    def test_reference_only_builds_fresh_llvm_images(self):
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
            root = Path(tmp)
            pair = self.pair(root)
            ir = root / core_check.IR_NAME
            env = dict(KOVA_INTERNAL_BACKEND_REPORT='out', KOVA_SELFHOST_RUNTIME_BIN='native',
                       KOVA_SELFHOST_STD_PREFIX='native', KOVA_INTERNAL_LLVM_CLANG='trap',
                       XDG_CACHE_HOME='native', ASAN_OPTIONS='detect_stack_use_after_return=1')

            def compile(argv, **kwargs):
                self.assertFalse(ir.exists())
                ir.write_text('module')
                return subprocess.CompletedProcess(argv, 0, b'', b'')

            with patch.object(subprocess, 'run', side_effect=compile) as run:
                for tests, command in ((False, '--internal-llvm'), (True, '--internal-llvm-tests')):
                    core_check.oracle(pair, root, 'program', env, tests=tests)
                    argv, = run.call_args.args
                    self.assertEqual(argv[:2], [pair.llvm, command])
                    self.assertNotIn('--internal-verify-lowered', argv)
                    self.assertEqual(run.call_args.kwargs['env'], dict(
                        KOVA_INTERNAL_LLVM_IR=ir.name, KOVA_INTERNAL_LLVM_CLANG=core_check.oracle_clang(),
                        XDG_CACHE_HOME=str(root / 'llvm-cache'), ASAN_OPTIONS=env['ASAN_OPTIONS']))
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, b'', b'')):
                with self.assertRaises(AssertionError):  # Last invocation's IR is not evidence.
                    core_check.oracle(pair, root, 'program', env)

    def test_dispatch_checks_command_and_refusals_even_on_zero_exit(self):
        pair = core_check.Compilers(Path('native'), Path('reference'), verify_lowered=True)
        result = subprocess.CompletedProcess([], 0, b'', b'')
        with patch.object(subprocess, 'run', return_value=result) as run, redirect_stdout(io.StringIO()):
            for command, llvm in (('build', True), ('--internal-llvm', False)):
                with self.assertRaisesRegex(ValueError, 'wrong compiler role'):
                    core_check.invoke([pair, command], cwd='.', llvm=llvm)
            run.assert_not_called()
            for command in ('build', 'run', 'test'):
                core_check.invoke([pair, command, 'program'], cwd='.')
                self.assertEqual(run.call_args.args[0], [pair.native, command, '--internal-verify-lowered', 'program'])
            result.stderr = b'package demo\nunported: missing command'
            for command, llvm in (('test', False), ('--internal-llvm-tests', True)):
                with self.assertRaisesRegex(AssertionError, 'unported:'):
                    core_check.invoke([pair, command], cwd='.', llvm=llvm)

    def test_cli_rejects_unknown_sections_before_starting(self):
        stderr = io.StringIO()
        with redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
            core_check.main(['kova', 'out', '--llvm-oracle', 'reference', '--sections', 'unknown'])
        self.assertEqual(raised.exception.code, 2)
        self.assertIn("unknown section(s): 'unknown'", stderr.getvalue())
        self.assertIn(', '.join(core_check.SECTIONS), stderr.getvalue())

    def test_section_failure_details_follow_worker_output(self):
        def fail(ctx):
            raise AssertionError('bad artifact')

        def complete(pending):
            failed, passed = pending
            yield failed
            print('last output from another section')
            yield passed

        specs = {'failed': core_check.Section(fail, ()), 'passed': core_check.Section(lambda ctx: None, ())}
        log = io.StringIO()
        with (TemporaryDirectory(dir='/var/tmp') as tmp,
              patch.object(core_check, 'SECTIONS', specs), patch.object(core_check, 'no_core_dumps'),
              patch.object(core_check, 'as_completed', complete), redirect_stdout(log), redirect_stderr(log)):
            self.assertEqual(core_check.run_sections(Path('kova'), Path(tmp) / 'out', tuple(specs), 2), 1)
        self.assertGreater(log.getvalue().index('AssertionError: bad artifact'),
                           log.getvalue().index('last output from another section'))

    def test_parallel_sections_do_not_share_output_or_environment(self):
        start = Barrier(2)

        def check(ctx):
            self.assertEqual(ctx.env['LC_ALL'], 'C')
            self.assertEqual(ctx.env['XDG_CACHE_HOME'], str(ctx.out / 'cache'))
            self.assertEqual(ctx.env['KOVA_INTERNAL_BACKEND_REPORT'], str(ctx.report))
            ctx.env[ctx.out.name] = 'local'
            (ctx.report / 'one.json').touch()
            start.wait(timeout=5)  # Both must be live at once.
            self.assertEqual(set(ctx.env).intersection(('section-a', 'section-b')), {ctx.out.name})

        specs = {name: core_check.Section(check, ()) for name in ('section-a', 'section-b')}
        with (TemporaryDirectory(dir='/var/tmp') as tmp,
              patch.dict(os.environ, LC_ALL='C'),
              patch.object(core_check, 'SECTIONS', specs), patch.object(core_check, 'no_core_dumps'),
              redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
            out = Path(tmp) / 'out'
            self.assertEqual(core_check.run_sections(Path('kova'), out, tuple(specs), 2), 0)
            self.assertEqual({p.relative_to(out).as_posix() for p in out.glob('*/reports/*.json')},
                             {f'{name}/reports/one.json' for name in specs})


class CasebookTests(unittest.TestCase):
    def test_exact_sequence_including_repeat_flags_and_test_names(self):
        pair = core_check.Compilers(Path('native'), Path('llvm'), True)
        actions = list(book.scale_actions(pair, Path('out')))
        self.assertEqual(len(actions), 14)
        self.assertEqual(actions[1], actions[4])

        def replay(rows):
            with book.expect('scale', actions):
                for row in rows:
                    result = subprocess.CompletedProcess(row.argv, row.status, row.stdout, row.stderr)
                    book.observe(result, {'cwd': row.cwd, 'input': row.stdin})
                    result.stderr = b''  # Later processing must not rewrite the observation.

        replay(actions)
        for bad in (actions[:-1], actions + actions[:1], [actions[1], *actions[1:]], actions[::-1]):
            with self.assertRaises(AssertionError):
                replay(bad)
        test = actions[2]
        for change in (dict(argv=test.argv[:2] + test.argv[3:]), dict(stdin=b'unexpected'), dict(status=-11),
                       dict(stdout=test.stdout.replace(b'm001', b'm000')), dict(stderr=test.stderr + b'in wrong frame\n')):
            with self.subTest(change=change), self.assertRaisesRegex(AssertionError, 'scale command 3'):
                replay([*actions[:2], replace(test, **change), *actions[3:]])

    def test_iteration_inventory_and_changed_fixtures(self):
        pair = core_check.Compilers(Path('native'), Path('llvm'), True)
        check = SimpleNamespace(kova=pair, out=Path('out'))
        plan = core_check.iteration_book(check)
        self.assertEqual((len(plan.actions), len(plan.reports), len(plan.copies)), (238, 103, 71))
        for bad in (plan.actions[:34] + plan.actions[35:], plan.actions + plan.actions[-1:]):
            with self.assertRaisesRegex(AssertionError, 'expected 238 commands'), book.expect('iteration', plan.actions):
                for row in bad:
                    book.observe(subprocess.CompletedProcess(row.argv, 0, row.stdout, row.stderr), {'cwd': row.cwd})
        with patch.object(core_check, 'ITERATION_OWNING', ()), self.assertRaisesRegex(AssertionError, 'changed iteration'):
            core_check.iteration_book(check)
        with patch.object(book, 'tree_digest', return_value='changed'), self.assertRaisesRegex(AssertionError, 'changed iteration'):
            core_check.iteration_book(check)

    def test_iteration_expected_panic_is_not_an_ordinary_pass(self):
        with TemporaryDirectory() as tmp:
            pair = core_check.Compilers(Path('native'), Path('llvm'), True)
            plan = core_check.iteration_book(core_check.Check(pair, Path(tmp) / 'check'))
            action = plan.actions[2]
            routes = action.cwd / 'routes'
            routes.mkdir(parents=True)
            record = dict(input=action.argv[-1], action='tests', tier='dev', runtime={'checked_heap': {}},
                          test_executions=[True, True], root_results=['pass', 'pass'])
            (routes / 'one.jsonl').write_text(json.dumps(record))
            with self.assertRaisesRegex(AssertionError, 'wrong iteration report'):
                plan.observe(action)

    def test_workloads_inventory_and_launch_contracts(self):
        pair = core_check.Compilers(Path('native'), Path('llvm'), True)
        plan = book.Workloads(pair, Path('out'), core_check.ROOT)
        self.assertEqual((len(plan.actions), len(plan.reports), len(plan.copies)), (98, 31, 9))
        with patch.object(book, 'tree_digest', return_value='changed'), self.assertRaisesRegex(AssertionError, 'changed workloads'):
            book.Workloads(pair, Path('out'), core_check.ROOT)
        for bad in (plan.actions[:-1], plan.actions + plan.actions[-1:]):
            with self.assertRaisesRegex(AssertionError, 'expected 98 commands'), book.expect('workloads', plan.actions):
                for row in bad:
                    book.observe(subprocess.CompletedProcess(row.argv, 0, b'', b''), {'cwd': row.cwd})

        def launch(row, output, **options):
            with book.expect('workloads', [row]):
                result = subprocess.CompletedProcess(row.argv, row.status, output, row.stderr)
                book.observe(result, dict(cwd=row.cwd, **options))

        full, empty = plan.actions[11:13]
        with open('/dev/null', 'wb') as sink, self.assertRaisesRegex(AssertionError, 'stdout sink'):
            launch(full, None, stdout=sink)
        with self.assertRaises(AssertionError):
            launch(empty, empty.stdout, env={'HOME': ''})
        with self.assertRaises(AssertionError):
            launch(plan.actions[31], plan.actions[31].stdout, env={'LOC_WORKERS': '1'})
        lines = plan.actions[22]
        launch(lines, b'317232048 123\n')
        for bad in (b'317232049 123\n', b'317232048\n', b'317232048 123\nextra\n'):
            with self.assertRaises(AssertionError):
                launch(lines, bad)

    def test_collections_inventory_and_cleanup_trace(self):
        pair = core_check.Compilers(Path('native'), Path('llvm'), True)
        plan = book.Collections(pair, Path('out'), core_check.ROOT)
        self.assertEqual((len(plan.actions), len(plan.reports), len(plan.copies)), (78, 39, 17))
        self.assertEqual([i for i, action in enumerate(plan.actions, 1) if action.status], [23, 24, 30, 32])
        with patch.object(book, 'tree_digest', return_value='changed'), self.assertRaisesRegex(AssertionError, 'changed collections'):
            book.Collections(pair, Path('out'), core_check.ROOT)
        for bad in (plan.actions[:-1], plan.actions + plan.actions[-1:]):
            with self.assertRaisesRegex(AssertionError, 'expected 78 commands'), book.expect('collections', plan.actions):
                for row in bad:
                    book.observe(subprocess.CompletedProcess(row.argv, row.status, row.stdout, row.stderr), {'cwd': row.cwd})
        tree = plan.actions[29]
        with self.assertRaisesRegex(AssertionError, 'collections command 1'), book.expect('collections', [tree]):
            wrong = tree.stderr.replace(b'assemble_tree', b'other_function')
            book.observe(subprocess.CompletedProcess(tree.argv, 1, b'', wrong), {'cwd': tree.cwd})

    def test_successful_wrong_product_rejected_by_both_checks(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            pair = core_check.Compilers(root / 'native', root / 'llvm', True)
            check = core_check.Check(pair, root / 'check')
            scale = list(book.scale_actions(pair, root))
            iteration = core_check.iteration_book(check).actions
            workloads = book.Workloads(pair, check.out, core_check.ROOT).actions
            collections = book.Collections(pair, check.out, core_check.ROOT).actions
            for section, (native, other) in [('scale', scale[4:6]), ('iteration', iteration[121:123]),
                                             ('workloads', workloads[-2:]), ('collections', collections[33:36:2])]:
                with self.subTest(section=section):
                    for action, output in ((native, b'1\n'), (other, other.stdout)):
                        action.cwd.mkdir()
                        exe = Path(action.argv[0])
                        exe.write_text(f"#!/bin/sh\nprintf '%s' '{output.decode()}'\n")
                        exe.chmod(0o755)
                    with patch.object(check, 'llvm_build', return_value=Path(other.argv[0])), self.assertRaises(AssertionError):
                        check.agree(section, Path(native.argv[0]))
                    with self.assertRaisesRegex(AssertionError, section + ' command 1'), book.expect(section, [native]):
                        result = check.execute(Path(native.argv[0]))
                        self.assertEqual(core_check.outcome(result), (0, b'1\n', b''))

    def test_package_and_extra_file_changes_are_not_accepted(self):
        with TemporaryDirectory() as tmp:
            out = Path(tmp)
            source = out / 'scale-10000'
            source.mkdir()
            (source / 'main.kova').write_text('fn main() {}')
            with self.assertRaisesRegex(AssertionError, 'changed scale package'):
                book.scale_source(source, 10_000)
            native = out / 'dev-scale-10000'
            native.mkdir()
            (native / 'scale').touch()
            (native / 'leftover').touch()
            with patch.object(book, 'scale_source'), self.assertRaisesRegex(AssertionError, 'leftover'):
                book.scale_files(out)

    def test_scale_report_must_match_the_command(self):
        with TemporaryDirectory() as tmp:
            reports = Path(tmp)
            record = dict(input='scale-10000', action='build', tier='dev')
            (reports / 'one.jsonl').write_text(json.dumps(record))
            self.assertEqual(book.scale_report(reports, set(), 'scale-10000', 'build'), record)
            for source, action in [('scale-100000', 'build'), ('scale-10000', 'tests')]:
                with self.assertRaisesRegex(AssertionError, 'wrong scale report'):
                    book.scale_report(reports, set(), source, action)
            with self.assertRaisesRegex(AssertionError, 'one new report'):
                book.scale_report(reports, set(reports.iterdir()), 'scale-10000', 'build')


    def fixture_books(self, out=Path('/out')):
        pair = core_check.Compilers(Path('/native'), Path('/llvm'), True)
        return {'scalar': book.Scalar(pair, out, core_check.ROOT),
                'numeric': book.Numeric(pair, out, core_check.ROOT, core_check.NUMERIC_TESTS),
                'layout': book.Layout(pair, out, core_check.ROOT),
                'places': core_check.places_book(SimpleNamespace(kova=pair, out=out)),
                'ownership': book.Ownership(pair, out, core_check.ROOT, core_check.OWNERSHIP_TESTS)}

    def test_fixture_books_inventory_and_changed_fixtures(self):
        books = self.fixture_books()
        self.assertEqual({name: (len(b.actions), len(b.reports), len(b.copies)) for name, b in books.items()},
                         {'scalar': (71, 15, 0), 'numeric': (84, 39, 1), 'layout': (93, 22, 1), 'places': (269, 120, 36), 'ownership': (184, 68, 7)})
        for name, b in books.items():
            self.assertTrue(any(f'{name} source=' in line and f'commands={len(b.actions)} ' in line for line in book.receipts()))
        with patch.object(book, 'tree_digest', return_value='changed'):
            with self.assertRaisesRegex(AssertionError, 'changed scalar'):
                self.fixture_books()
            with self.assertRaisesRegex(AssertionError, 'changed ownership'):
                book.Ownership(core_check.Compilers(Path('/native'), Path('/llvm'), True), Path('/out'), core_check.ROOT,
                               core_check.OWNERSHIP_TESTS)

    def test_fixture_books_refuse_every_wrong_result(self):
        limits = {'wide-wide_layout': b'has a value of more than 2 GiB', 'wide-wide_frame': b'needs a stack frame of more than 2 GiB'}
        for name, b in self.fixture_books().items():
            native = b''
            for action in b.actions:
                output, errors = action.stdout, action.stderr
                if not isinstance(errors, re.Pattern):
                    native = errors if errors else native
                elif name == 'ownership' and not native:
                    source = Path(action.argv[-1])
                    link = b'c.h:2:10: error[c-link]: the linker finds no `%b`, which `c.h` declares\n\n1 error\n'
                    errors = b.fixture(source, source)[1] + link % b'route_undefined_symbol'
                    with self.assertRaises(AssertionError), book.expect(name, [action]):  # Another function is missing.
                        book.observe(subprocess.CompletedProcess(action.argv, 1, b'', errors.replace(b'route_', b'other_')),
                                     {'cwd': action.cwd})
                elif name == 'layout':
                    source = Path(action.argv[-1])
                    errors = b.fixture(source, source)[1] + b'src/main.kova:1:1: error[target-limit]: `big` ' + limits[action.cwd.name] + b' of storage\n'
                else:  # The native product's whole trace; the LLVM product's frames are free.
                    errors = native
                rows = [(output + b'1\n', errors, action.status), (output, b'x' + errors, action.status),
                        (output, errors, 0 if action.status else 1)]
                with book.expect(name, [action]):  # The control: the stated result itself passes.
                    book.observe(subprocess.CompletedProcess(action.argv, action.status, output, errors), {'cwd': action.cwd})
                for stdout, stderr, status in rows:
                    with self.assertRaises(AssertionError), book.expect(name, [action]):
                        book.observe(subprocess.CompletedProcess(action.argv, status, stdout, stderr), {'cwd': action.cwd})

    def computed(self):
        for section, makers in {**core_computed.SECTIONS, **core_programs.SECTIONS}.items():
            for make in makers:
                yield section, make()

    def test_computed_programs_are_pinned(self):
        self.assertFalse(core_computed.SECTIONS.keys() & core_programs.SECTIONS.keys())
        found = {}
        for section, program in self.computed():
            found.setdefault(section, set()).add(program.name)
            with self.subTest(program=program.name):
                self.assertIn(book.computed_receipt(section, program), book.receipts())
                self.assertNotEqual(program.faulty(), program.source)
                first = replace(program.launches[0], stdout=b'?', args=('?',))
                for changed in (dict(source=program.faulty()), dict(launches=(first, *program.launches[1:])), dict(host='int main;'),
                                dict(reached=frozenset({'node99'})), dict(flags=('--release',)), dict(files=(('a', 'b'),))):
                    with self.assertRaisesRegex(AssertionError, 'changed computed program'):
                        book.computed_receipt(section, replace(program, **changed))
        self.assertEqual(found, {s: set(programs) for s, programs in book.COMPUTED.items()})

    def test_computed_programs_refuse_every_wrong_result(self):
        for _, program in self.computed():
            for launch in program.launches:
                for tier, llvm in (('dev', False), ('dev', True), ('release', False), ('release', True)):
                    with self.subTest(program=program.name, args=launch.args, tier=tier, llvm=llvm):
                        self.refuses_wrong_results(program, launch, tier, llvm)

    def refuses_wrong_results(self, program, launch, tier, llvm):
        dev, traced = tier == 'dev', launch.trace or b''
        status, stdout, stderr = launch.status, launch.stdout, launch.stderr + (traced if dev else b'')
        if program.tests and not dev:
            stdout = core_computed.FRAMES.sub(b'', core_check.comparable_test_output(stdout, error_traces=False))
        if launch.panic:
            status, stderr = -6, f'panic: {launch.panic}\n'.encode() + (traced if dev and not llvm else b'')
        elif launch.fault:
            access = launch.fault.split(' ', 1)
            status, stderr = 1, f'==1==ERROR: AddressSanitizer: {access[0]} on address 0x1 at pc 0x2\n{access[1]} at 0x1\n'.encode()

        def verify(*result):
            core_computed.verify(program, launch, *result, tier=tier, llvm=llvm)

        verify(status, stdout, stderr)  # The control.
        wrong = [(status, stdout + b'0\n', stderr), (0 if status else 1, stdout, stderr)]
        if not launch.fault:  # A sanitizer's report has addresses in it.
            wrong.append((status, stdout, b'x' + stderr[1:] + b'?'))
        if lines := stdout.splitlines(keepends=True):
            middle = len(lines) // 2
            wrong += [(status, b''.join([*lines[:middle], b'?' + lines[middle], *lines[middle + 1:]]), stderr),
                      (status, b''.join(lines[:-1]), stderr)]
        if launch.panic or launch.fault:
            wrong.append((status, stdout, stderr.replace(b' ', b' another ', 1) if launch.panic else stderr.replace(b'size ', b'size 1')))
        if traced and dev and not (launch.panic and llvm):  # One place of the route is another line's, or missing.
            place, column = stderr.rstrip(b'\n').rsplit(b':', 1)
            wrong += [(status, stdout, place + b'1:' + column + b'\n'), (status, stdout, stderr[:stderr.rstrip(b'\n').rindex(b'\n') + 1])]
        for result in wrong:
            with self.assertRaises(core_computed.Refusal):
                verify(*result)

    def test_computed_reach_must_be_exact(self):
        program = next(p for _, p in self.computed() if p.reached is not None)
        keys = [f'fn:main:{name}' for name in sorted(program.reached)]
        core_computed.verify_reached(program, [*keys, 'fn:main:other'])
        for wrong in (keys[1:], [*keys, 'fn:main:node98']):
            with self.assertRaises(core_computed.Refusal):
                core_computed.verify_reached(program, wrong)


class CompilerOutputTests(unittest.TestCase):
    def test_test_images_compares_results_without_the_package_banner(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            source, out, report = (root / name for name in ('source', 'out', 'report'))
            for directory in (source, out, report):
                directory.mkdir()
            (source / 'kova.toml').write_text('name = "pack"\nversion = "0.1.0"\n')
            agreement = Mock()
            check = SimpleNamespace(kova='kova', out=out, env={}, report=report, test_agreement=agreement)

            def run(argv, **kwargs):
                row = report / f'{len(list(report.iterdir()))}.json'
                row.write_text(json.dumps({'test_executions': [True]}))
                return subprocess.CompletedProcess(argv, 0, b'1 test: 1 passed, 0 failed\n',
                                                   f'package pack at {source}\n'.encode())

            with (patch.object(core_check, 'ROOT', root),
                  patch.object(core_check.subprocess, 'run', side_effect=run),
                  redirect_stdout(io.StringIO())):
                core_check.test_images(check, [('source', 1)])
            self.assertEqual(agreement.call_count, 4)
            self.assertTrue(all(not c.args[2].stderr for c in agreement.call_args_list))

    def test_run_kova_keeps_banner_like_program_stderr_for_a_standalone_file(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp).resolve()
            stderr = f'package demo at {path}\n'.encode()
            (path / 'demo.kova').touch()
            argv = ['kova', 'run', path, '--', '--help']
            with patch.object(core_check, 'run_command', return_value=subprocess.CompletedProcess(argv, 0, b'', stderr)):
                self.assertEqual(core_check.run_kova(argv, cwd=path.parent).stderr, stderr)


class OpaqueCallTests(unittest.TestCase):
    def test_only_a_call_through_a_meaningless_label_counts(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / core_check.LINK_MAP).write_text('kova.1 malloc\nkova.7 memmove\n')
            opaque = '  %1 = call ptr @kova.7(ptr %a, ptr %b, i64 9)\n'
            for ir, accepted in ((opaque, True), ('', False), ('declare ptr @kova.7(ptr, ptr, i64)\n', False),
                                 (opaque.replace('kova.7', 'kova.77'), False),
                                 (opaque + '  call ptr @memmove(ptr %a, ptr %b, i64 9)\n', False),
                                 (opaque + '  call void @llvm.memmove.p0.p0.i64(ptr %a, ptr %b, i64 9, i1 false)\n', False)):
                (path / core_check.IR_NAME).write_text(ir)
                with self.subTest(ir=ir):
                    if accepted:
                        core_check.opaque_calls(path, 'memmove')
                    else:
                        with self.assertRaises(AssertionError):
                            core_check.opaque_calls(path, 'memmove')
            (path / core_check.IR_NAME).write_text(opaque)
            with self.assertRaisesRegex(AssertionError, 'no opaque call of memset'):
                core_check.opaque_calls(path, 'memmove', 'memset')


class CoreDeadlineTests(unittest.TestCase):
    def test_oracle_deadline_tracks_load_without_retry(self):
        # Stop before the oracle reads an IR file. A timed-out command is still
        # a failure, and must not be run again even if the host was busy.
        path = Path(self.enterContext(TemporaryDirectory()))
        for base, load, deadline in ((15, 5, 15), (15, 25, 37.5), (60, 25, 150), (180, 25, 300)):
            with (self.subTest(base=base, load=load),
                  patch.object(core_check.os, 'getloadavg', return_value=(load, 0, 0)),
                  patch.object(core_check.os, 'sched_getaffinity', return_value=set(range(10))),
                  patch.object(core_check.subprocess, 'run', side_effect=subprocess.TimeoutExpired('kova', deadline)) as run):
                with self.assertRaises(subprocess.TimeoutExpired):
                    core_check.oracle('kova', path, path / 'demo.kova', {}, timeout=base)
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs['timeout'], deadline)

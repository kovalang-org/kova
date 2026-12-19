"""Core agreement routing, containment, and deadlines without running Kova."""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from threading import Barrier
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import core_check


class Sections(unittest.TestCase):
    def test_paths_route_exact_fixtures(self):
        self.assertEqual(core_check.routed_sections(('tools/core_cases/record_success/deleted.kova',)), ('places', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('tools/core_cases/record_success_extra/main.kova',)), core_check.SMOKE)
        self.assertEqual(core_check.routed_sections(('bench/set/kova/src/main.kova',)), ('iteration', 'collections', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('bench/build_scale/gen.py',)), ('scale', *core_check.SMOKE))
        self.assertEqual(core_check.routed_sections(('tools/core_check.py',)), core_check.SMOKE)

    def test_unregistered_core_route_paths_still_run_smoke(self):
        for path in ('tests/cases/native/dev_core_field_read/main.kova',
                     'tools/core_cases/new_fixture/main.kova', 'src/core/README.md'):
            with self.subTest(path=path):
                self.assertEqual(core_check.routed_sections((path,)), core_check.SMOKE)

    def test_registered_paths_exist(self):
        for name, spec in core_check.SECTIONS.items():
            for path in spec.paths:
                self.assertTrue((core_check.ROOT / path).exists(), (name, path))

    def test_cli_selects_sections_and_bounds_worker_count(self):
        with patch.object(core_check, 'run_sections', return_value=0) as run:
            self.assertEqual(core_check.main(['kova', 'out', '--sections', 'scalar,text,scalar', '--jobs', '2']), 0)
            run.assert_called_once_with(Path('kova').resolve(), Path('out').resolve(), ('text', 'scalar'), 2)

    def test_cli_without_a_filter_selects_every_section(self):
        with patch.object(core_check, 'run_sections', return_value=0) as run:
            self.assertEqual(core_check.main(['kova', 'out', '--jobs', '3', '--llvm-oracle', 'zig-kova']), 0)
            pair = core_check.Compilers(Path('kova').resolve(), Path('zig-kova').resolve())
            run.assert_called_once_with(pair, Path('out').resolve(), tuple(core_check.SECTIONS), 3)

    def test_reference_only_builds_llvm_images(self):
        with TemporaryDirectory() as tmp, patch.object(core_check, 'run_kova') as run:
            root = Path(tmp)
            pair = core_check.Compilers(Path('native'), Path('reference'))
            self.assertEqual(os.fspath(pair), 'native')
            (root / core_check.IR_NAME).write_text('module')
            for tests, command in ((False, '--internal-llvm'), (True, '--internal-llvm-tests')):
                core_check.oracle(pair, root, 'program', {'KOVA_INTERNAL_BACKEND_REPORT': 'out'}, tests=tests)
                self.assertEqual(run.call_args.args[0][:2], [Path('reference'), command])
                self.assertNotIn('KOVA_INTERNAL_BACKEND_REPORT', run.call_args.kwargs['env'])

    def test_cli_rejects_unknown_sections_before_starting(self):
        stderr = io.StringIO()
        with redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
            core_check.main(['kova', 'out', '--sections', 'unknown'])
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


class CoreDeadlineTests(unittest.TestCase):
    def test_oracle_deadline_tracks_load_without_retry(self):
        # Stop before the oracle reads an IR file. A timed-out command is still
        # a failure, and must not be run again even if the host was busy.
        path = Path.cwd()
        for base, load, deadline in ((15, 5, 15), (15, 25, 37.5), (60, 25, 150), (180, 25, 300)):
            with (self.subTest(base=base, load=load),
                  patch.object(core_check.os, 'getloadavg', return_value=(load, 0, 0)),
                  patch.object(core_check.os, 'sched_getaffinity', return_value=set(range(10))),
                  patch.object(core_check.subprocess, 'run', side_effect=subprocess.TimeoutExpired('kova', deadline)) as run):
                with self.assertRaises(subprocess.TimeoutExpired):
                    core_check.oracle('kova', path, path / 'demo.kova', {}, timeout=base)
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs['timeout'], deadline)

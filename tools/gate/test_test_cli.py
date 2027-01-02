"""Test routing, plans, saved passes, and the initial committed checks."""

from argparse import Namespace
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from dataclasses import dataclass, field
import fcntl
from functools import cache, partial
import io
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import threading
import time
import unittest
from unittest.mock import patch

import json

from batch import (STAGES, Gate, RetryFailed, Slots, Step, configure, dispatch, execute,
                   host_slots, kova_check, not_here as batch_not_here, plan, print_plan, python_tests, routing,
                   sample_lines, target_cases, target_lane)

t = routing()
import verdicts  # noqa: E402
from target_cases import NATIVE, REUSE  # noqa: E402 (on the path routing() sets)

sys.path.append(str(REUSE.parent))
import reuse  # noqa: E402


@dataclass(frozen=True)
class Diff:
    """A `test.Changes` without git: paths, and the changed lines of some."""
    paths: tuple
    edits: dict = field(default_factory=dict)
    base: str = 'b' * 40
    worktree: bool = True

    def lines(self, path):
        return self.edits.get(path, [])


def steps(diff, **kwargs):
    _, planned, notes, _ = t.fast_plan(diff, **kwargs)
    return {s.name: s for s in planned}, notes


def doc_snapshot_cases(paths):
    return {name for name, path in paths.items()
            if (path / 'docs.txt').is_file() or (path / 'expected-doc.txt').is_file()}


def suggesting_cases():
    """The cases with a message that suggests names of std."""
    return {path.parent.name for path in (t.ROOT / 'tests/cases').glob('*/*/expected*.txt') if '  std: `' in path.read_text()}


def whole(names):
    """`names` as the filter parts that select those cases alone."""
    return {'=' + name for name in names}


def setUpModule():
    """No command reuses a store, whatever reuse.USED_BY names: the plans expected here don't change with it."""
    unittest.addModuleCleanup(setattr, reuse, 'USED_BY', reuse.USED_BY)
    reuse.USED_BY = ()
    # These plans all read the same corpus. Keep temporary checkouts live.
    root, catalogue = t.ROOT, t.case_paths
    paths = catalogue(root)
    unittest.enterModuleContext(patch.object(t, 'case_paths', lambda r: paths if r == root else catalogue(r)))
    targets = target_cases()
    unittest.enterModuleContext(patch.object(targets, 'case_shape', cache(targets.case_shape)))


class Routing(unittest.TestCase):
    def test_reader_archive_fast_check_tracks_its_sources_and_archives(self):
        for path in ('vendor/aro/aro.zig', 'src/c_table/kova_cread.h', 'tools/check_cread_archive.py',
                     'tools/cread.py', 'vendor/cread/linux-x86_64/libkova_cread.a'):
            with self.subTest(path=path):
                self.assertIn('cread-archive', steps(Diff((path,)))[0])

    def test_compiler_refuses_missing_mixed_or_shadowed_reader(self):
        for host in ('linux-x86_64', 'linux-arm64', 'macos-arm64'):
            self.check_reader(host)

    def check_reader(self, host):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            load = partial(t.cread.compiler_env, root, host)
            source = t.ROOT / 'vendor/cread' / host
            reader = root / 'vendor/cread' / host
            reader.mkdir(parents=True)
            for name in ('kova_cread.h', 'libkova_cread.a'):
                with self.assertRaisesRegex(SystemExit, name):
                    load()
                (reader / name).write_bytes(b'not the pinned version')
                with self.assertRaisesRegex(SystemExit, name):
                    load()
                shutil.copyfile(source / name, reader / name)
            # The compiler's `c.h` includes the header's source, which must be the pinned one.
            self.assertEqual((t.ROOT / 'src/c_table/kova_cread.h').read_bytes(), (source / 'kova_cread.h').read_bytes())
            with patch.object(shutil, 'which', return_value='/usr/bin/clang'):
                driver = 'clang' if host == 'linux-x86_64' else 'cc'
                self.assertEqual(load()['CC'], f'{driver} -L{reader}')
                self.assertEqual(load(env={'CC': 'cc', 'LIBRARY_PATH': '/other'})['CC'], f'cc -L{reader}')
            with patch.object(shutil, 'which', return_value=None):
                env = load()
            self.assertEqual(env['CPATH'], str(reader))
            self.assertEqual(env['CC'], f'cc -L{reader}')
            self.assertEqual(t.cread.release_env(root, host), env)
            inherited = t.cread.compiler_env(root, host, env={'CPATH': '/other'})
            self.assertEqual(inherited['CPATH'], f'{reader}:/other')
            with self.assertRaisesRegex(SystemExit, 'CC'):
                t.cread.compiler_env(root, host, env={'CC': 'cc -L/other'})
            for suffix in ('so', 'dylib', 'tbd'):
                shadow = reader / f'libkova_cread.{suffix}'
                shadow.touch()
                with self.assertRaisesRegex(SystemExit, 'shadowing'):
                    load()
                shadow.unlink()

    def test_each_route_matches_its_paths_only(self):
        cases = {
            'tests/cases/programs/hello/expected.txt': {'case'},
            'tests/probes/static-io/probe.sh': {'native probe', 'probe tools and fixtures'},
            'lib/std/fs/fs.kova': {'std', 'link or std I/O'},
            'lib/std/io.kova': {'std', 'link or std I/O'},
            'lib/std/io_extra.kova': {'std'},
            'lib/std/tls/handshake.kova': {'std', 'crypto, x509 or tls', 'TLS'},
            'lib/std/x509/names.kova': {'std', 'crypto, x509 or tls', 'certificates'},
            'lib/std/http/client.kova': {'std', 'HTTP client', 'simulated HTTP runs'},
            'lib/std/http/serve.kova': {'std', 'simulated HTTP runs'},
            'lib/std/random/random.kova': {'std', 'simulated HTTP runs'},
            'lib/std/regex/regex.kova': {'std', 'regex'},
            'lib/runtime/core.c': {'runtime'},
            'tests/probes/static-runtime/layout.h': {'native probe', 'probe tools and fixtures', 'probe C hosts'},
            'tests/probes/compile_c.py': {'probe tools and fixtures', 'probe C hosts'},
            'src/native/static_link.kova': {'code generation or std', 'lowering, optimiser or native',
                                                     'link or std I/O'},
            'src/host/temp.kova': {'lowering, optimiser or native'},
            'src/host/host.c': {'lowering, optimiser or native', "the compiler's C"},
            'src/hosted/os/linux/code.h': {'lowering, optimiser or native', "the compiler's C"},
            'src/hosted/pages.test.h': {'lowering, optimiser or native'},
            'src/checker/numeric.kova': {'checker', 'move, view or spawn rules'},
            'src/checker/reads.kova': {'checker', 'move, view or spawn rules', 'checker tables'},
            'src/checker/reads_more.kova': {'checker', 'move, view or spawn rules'},
            'src/tables/answers.kova': {'checker', 'move, view or spawn rules', 'checker tables'},
            'src/cells/cells.kova': {'checker', 'move, view or spawn rules', 'checker tables'},
            'src/abi/testdata/sysv.txt': {
                'code generation or std', 'lowering, optimiser or native', 'C calling convention',
                'arm64 instruction vectors and C ABI tables'},
            'tools/runtime_layout.py': {'tools'},
            'bench/lox/kova/src/main.kova': {'bench'},
            'tools/gate/README.md': set(),
            'tools/gate/batch.py': {'gate tools'},
            'tools/collect_musl.zig': set(),
            'lib/std/API.txt': {'std'},
            'vendor/aro/README.md': set(),
            'bench/results/latest.json.gz': {'bench'},
            'design/memory.md': set(),
            'docs/ownership.md': {'docs', 'doc lookup and search'},
            'docs/nested/ownership.md': {'docs'},
            'tools/check_docs.py': {'docs', 'tools'},
            'tools/check_docs_integration.py': {'docs', 'tools'},
            'tools/test_check_docs.py': {'docs', 'tools'},
            'src/mir/emit_arm64.kova': {'code generation or std', 'lowering, optimiser or native', 'arm64 code', 'generated code'},
            'tools/gate/check_cases.py': {'case runner', 'gate tools'},
            'tests/targets/linux-arm64.txt': {'arm64 case lane'},
            'tools/target_cases.py': {'arm64 case lane', 'programs for a browser', 'tools'},
            'tests/targets/browser-wasm.txt': {'programs for a browser'},
        }
        for path, whys in cases.items():
            if path.startswith('lib/'):
                whys = whys | {'library, runtime or vendored source'}
            if path.startswith('src/'):
                whys = whys | {'compiler package', 'compiler implementation'}
            if path.startswith('lib/std/') and path.endswith('.kova'):
                whys = whys | {'std source', 'std names', 'doc lookup and search'}
            if path.startswith('lib/std/'):
                whys = whys | {'code generation or std'}
            with self.subTest(path=path):
                self.assertEqual({route.why for route, _ in t.matches(Diff((path,)))}, whys)

    def test_line_routes_need_a_matching_changed_line(self):
        path = 'lib/std/os/os.kova'
        quiet = {route.why for route, _ in t.matches(Diff((path,), {path: ['    let x = 1']}))}
        self.assertEqual(quiet, {'library, runtime or vendored source', 'code generation or std', 'std', 'std source', 'std names', 'doc lookup and search', 'generated code'})
        loud = {route.why for route, _ in t.matches(Diff((path,), {path: ['pub fn open() void {', 'c fn f() {']}))}
        self.assertEqual(loud, quiet | {'std public signature', 'std c fn'})
        imports = {route.why for route, _ in t.matches(Diff((path,), {path: ['import std::json']}))}
        self.assertEqual(imports, quiet | {'browser std imports'})

    def test_what_fast_leaves_to_main_names_a_lane_main_runs_after_that_change(self):
        for route in t.ROUTES:
            for check in route.hand:
                with self.subTest(route=route.why, check=check):
                    lane = re.search(r"main's (\S+) lane", t.HAND[check][1])[1]
                    self.assertIn(lane, {*t.GATE_ALWAYS, *route.gate})
                    if check in t.ROUTED_MODES:  # the lane adds the route's routed cases (main_cases)
                        self.assertTrue(route.cases or route.case_globs)
                        # full adds them unexpanded, whatever changed
                        self.assertFalse([name for name in route.cases if '\\' in name])

    def test_gate_lanes_name_their_reasons_and_full_takes_all(self):
        lanes = t.gate_lanes(Diff(('src/opt/a.kova', 'src/opt/b.kova', 'docs.md')))
        self.assertEqual(lanes, {'native-probes': ['lowering, optimiser or native (src/opt/a.kova, +1 more)'],
                                 'value-fuzz': ['compiler implementation (src/opt/a.kova, +1 more)'],
                                 'source-fuzz': ['compiler implementation (src/opt/a.kova, +1 more)']})
        self.assertEqual(t.gate_lanes(Diff(('README.md',))), {})
        self.assertEqual(set(t.gate_lanes(None, full=True)), {*t.GATE_TRIGGERED, *t.FULL_ONLY})
        for route in t.ROUTES:
            self.assertLessEqual(route.gate, set(t.GATE_TRIGGERED), route.why)

    def test_editor_and_server_changes_run_both_session_profiles(self):
        for path in ('tools/lsp/sessions.py', 'src/lsp/server.kova', 'src/lsp_worker.kova'):
            diff = Diff((path,))
            self.assertIn('lsp', steps(diff)[0])
            self.assertIn('lsp', t.gate_lanes(diff))

    def test_kova_behavior_routes_cover_the_corresponding_contracts(self):
        for path, contract in (
            ('checker/rules_moves.kova', 'move, view or spawn rules'), ('checker/rules_operators.kova', 'value walks'),
            ('check_report.kova', 'front end'), ('apply.kova', 'front end'), ('parser/expr.kova', 'front end'),
            ('init.kova', 'package initialization'), ('add.kova', 'Git dependencies'),
            ('command_line.kova', 'CLI output contract'), ('command_line.kova', 'command line and package lookup'),
            ('doc_search.kova', 'doc lookup and search'), ('abi/placement.kova', 'C calling convention'),
            ('mir/emit_arm64.kova', 'arm64 code'), ('native_link.kova', 'link or std I/O'), ('link/elf.kova', 'arm64 code'),
            ('target/target.kova', 'arm64 code'), ('host/c_tools.kova', 'lowering, optimiser or native'),
            ('c_build/cross.kova', 'C object cache'), ('library_outputs.kova', 'library symbols'),
            ('library_outputs.kova', 'build outputs'),
        ):
            with self.subTest(path=path, contract=contract):
                self.assertIn(contract, {route.why for route, _ in t.matches(Diff(('src/' + path,)))})
        for path in ('src/new/generated.inc', 'c.h', 'kova.toml'):
            self.assertIn('value-fuzz', t.gate_lanes(Diff((path,))))
        for path in ('src/abi/new.kova', 'src/core/c_entries.kova'):
            self.assertLessEqual({'c-hosts', 'c-calls', 'scalar'}, set(t.routed_sections((path,))))

    def test_python_suites_only_for_their_routes(self):
        self.assertEqual(t.python_suites(Diff(('bench/bench.py', 'bench/README.md'))),
                         {'bench': ['bench (bench/bench.py, +1 more)']})
        self.assertEqual(t.python_suites(Diff(('src/opt/a.kova', 'README.md'))), {})
        # The tools' test compares these tables with what Clang does.
        self.assertEqual(set(t.python_suites(Diff(('src/abi/testdata/sysv.txt',)))), {'tools'})
        self.assertEqual(t.python_suites(Diff(('tests/probes/static-io/probe.sh',))),
                         {'tests/probes': ['probe tools and fixtures (tests/probes/static-io/probe.sh)']})
        self.assertEqual(t.python_suites(Diff(('.github/workflows/tests.yml',))),
                         {'tools/gate': ['CI workflow (.github/workflows/tests.yml)']})
        self.assertEqual(t.python_suites(Diff(('tools/soundness/fuzz.py',))),
                         {'tools/soundness': ['soundness tools (tools/soundness/fuzz.py)']})
        self.assertIn('tools/selfhost', t.python_suites(Diff(('tools/selfhost/oracle.py',))))
        self.assertEqual(set(t.python_suites(None, full=True)),
                         {*t.GATE_PYTHON, 'tools/soundness', 'tools/selfhost', 'tests/probes', 'bench'})
        for route in t.ROUTES:
            for folder in route.python:
                self.assertTrue(list((t.ROOT / folder).glob('test_*.py')), folder)


class Fast(unittest.TestCase):
    def assert_reader(self, step):
        self.assertIn(f"-L{t.ROOT / 'vendor/cread' / t.host_target()}", step.env['CC'])

    def setUp(self):
        # A shared host's plan, wherever the tests run: commands queue in heavy.sh.
        self.enterContext(patch.object(t, 'SHARED_HOST', True))

    def test_case_edits_check_the_independent_baseline(self):
        changed = Diff(('tests/cases/security/err_der_std_only/src/declarations.kova',))
        for only in (None, 'cases'):
            planned, _ = steps(changed, only=only, filters=['=err_der_std_only'])
            self.assertIn('selfhost-units', planned)
        self.assertEqual(set(steps(Diff(()), only='selfhost-units')[0]), {'selfhost-units'})

    def test_compiler_package_routes_build_tests_and_formatter_comparison(self):
        planned, _ = steps(Diff(('src/parser/parser.kova',)), only='selfhost')
        self.assertEqual(planned['compiler-build'].after, ())
        self.assertEqual(planned['compiler-tests'].after, ('compiler-build',))
        self.assertEqual(planned['selfhost'].after, ('compiler-build',))
        argv = planned['selfhost'].argv
        self.assertTrue(argv[2].endswith('/tools/selfhost/formatter_smoke.py'))
        self.assertEqual(argv[3::2], ['--formatter', '--scratch'])
        harness, _ = steps(Diff(('tools/selfhost/oracle.py',)), only='selfhost')
        self.assertIn('selfhost-units', harness)
        self.assertNotIn('compiler-tests', harness)
        unrelated, _ = steps(Diff(('design/memory.md',)))
        self.assertTrue({'compiler-build', 'selfhost-units', 'selfhost'}.isdisjoint(unrelated))

    @patch.dict(os.environ, KOVA_TOOL_LINKER_DIR='')
    def test_focused_builds_ignore_unselected_cli_and_case_routes(self):
        diff = Diff(('src/seam/body_receipt.kova', 'src/seam/body_receipt.test.kova',
                     'tools/cli_smoke.py'))
        planned, _ = steps(diff, only='selfhost')
        self.assertEqual(set(planned), {'selfhost-units', 'compiler-build', 'compiler-tests', 'selfhost'})
        self.assertIn('<scratch>/bootstrap/dev/bin/kova', planned['compiler-build'].argv)
        self.assertEqual(planned['compiler-tests'].argv[-2:], ['test', str(t.COMPILER_SCRATCH / 'compiler')])
        self.assertIn(str(t.COMPILER_SCRATCH / 'compiler-out/kova_format'), planned['selfhost'].argv)
        self.assertEqual(steps(diff, only='core')[0], {})
        self.assertEqual(set(steps(diff, only='cli-smoke')[0]), {'cli-smoke'})
        ratchet, _ = steps(diff, only='command-ratchet', filters=['=hello'])
        self.assertEqual(set(ratchet), {'command-ratchet'})

    def test_command_ratchet_checks_the_bootstrapped_compiler_alone(self):
        diff = Diff(('src/checker/array_lengths.kova',))
        planned, _ = steps(diff, only='command-ratchet')
        self.assertEqual(set(planned), {'command-ratchet'})
        ratchet = planned['command-ratchet']
        kova = '<scratch>/bootstrap/dev/bin/kova'
        self.assertEqual(ratchet.argv[3:], [kova, '--scratch', '<scratch>'])
        self.assertEqual(ratchet.env['KOVA_SELFHOST_STD_PREFIX'], f'{kova}-runtime/std-prefix.image')
        self.assertTrue(t.needs_bootstrap(planned.values()))
        with patch.object(t, 'command_ratchet', return_value=set()), self.assertRaisesRegex(ValueError, 'empty'):
            steps(diff, only='command-ratchet')
        with patch.object(t, 'X86_LINUX', False), self.assertRaisesRegex(ValueError, "x86-64 Linux's"):
            steps(diff, only='command-ratchet')

    def test_checker_keeps_focused_tests_and_routed_cases(self):
        path = 'src/checker/rules_moves.kova'
        planned, _ = steps(Diff((path, 'tests/cases/programs/hello/src/main.kova')))
        self.assertNotIn('command-ratchet', planned)
        self.assertEqual(planned['compiler-tests'].argv[8:], ['src/checker'])
        self.assertIn('cases', planned)
        self.assertIn('check', planned)
        for shared in ('c.h', 'kova.toml', 'tools/std_demand.txt'):
            tests = steps(Diff((path, shared)))[0]['compiler-tests']
            self.assertEqual(tests.argv[-2], 'test')

    def test_the_reuse_lane_runs_once_a_command_reuses(self):
        for path in ('src/opt/a.kova', 'tools/incremental/kit/src/low/low.kova'):
            self.assertNotIn('reuse', steps(Diff((path,)))[0])
            with patch.object(t, 'reuse_lanes', return_value=['a lane']):
                planned = steps(Diff((path,)))[0]
            self.assertEqual(planned['reuse'].argv[-4:], ['receipts', 'directed', 'arriving-tests', '--commands=check,build'])
            with patch.object(t, 'reuse_lanes', return_value=['a lane']):
                broad = steps(Diff((path,)), only='reuse')[0]['reuse']
            self.assertEqual(broad.argv[-len(t.REUSE_QUICK):], list(t.REUSE_QUICK))
            self.assertTrue(t.needs_bootstrap([planned['reuse']]))
        planned, notes = steps(Diff(()), only='reuse')
        self.assertEqual(planned, {})
        self.assertIn('not run: reuse: no command reuses a store yet (USED_BY in tools/incremental/reuse.py)', notes)

    def test_the_order_lane_runs_with_its_own_tooling(self):
        for path in ('tools/incremental/kit/src/low/low.kova', 'tools/incremental/orders.py'):
            planned = steps(Diff((path,)))[0]
            self.assertEqual(planned['orders'].argv[-len(t.ORDERS_QUICK):], list(t.ORDERS_QUICK))
            self.assertTrue(t.needs_bootstrap([planned['orders']]))
        self.assertNotIn('orders', steps(Diff(('lib/std/list.kova',)))[0])

    def test_whole_package_check_sees_files_beside_the_manifest(self):
        for path in ('stray.test.kova', 'js.js'):
            with self.subTest(path=path):
                self.assertIn('compiler-check', steps(Diff((path,)))[0])
        self.assertNotIn('compiler-check', steps(Diff(('examples/hello.kova',)))[0])

    def test_a_mir_change_runs_the_package_and_core_checks(self):
        changed = Diff(('src/mir/allocate.kova',))
        # Both compilers named: which one `fast` picks turns on how many test files src/mir has.
        checks = {'compiler-check', 'compiler-build', 'compiler-tests', 'facts-witnesses', 'core', 'probes', 'std-pack-diff'}
        planned, notes = steps(changed, compiler_mode='release')
        self.assertEqual(set(planned) - set(t.LINTS), checks | {'record-cost'})
        self.assertLessEqual(set(t.PACK_SAMPLE), t.case_paths(t.ROOT).keys())
        planned, notes = steps(changed, compiler_mode='development')
        self.assertEqual(set(planned) - set(t.LINTS), checks)
        self.assertTrue(all(n.startswith(('not run: ', 'development compiler: ')) for n in notes), notes)
        # Its Python suites are tools/selfhost's own; a change to the compiler runs none.
        self.assertEqual(t.python_suites(changed), {})
        self.assertIn('selfhost-units', steps(Diff(('tools/selfhost/oracle.py',)))[0])
        build, tests, core = planned['compiler-build'], planned['compiler-tests'], planned['core']
        self.assertEqual((build.after, tests.after), ((), ('compiler-build',)))
        kova = '<scratch>/bootstrap/dev/bin/kova'
        self.assertEqual(planned['compiler-check'].argv[-4:], [kova, 'check', '--release', '.'])
        self.assertEqual(build.argv[:4], [t.HEAVY, 'candidate', '--', kova])
        for step in (build, tests):
            self.assert_reader(step)
        # The same copy of the compiler each run, so the build and pass caches hit; the pass cache unless cold.
        self.assertEqual(build.argv[-2:], [f"--out-dir={t.COMPILER_SCRATCH / 'compiler-out'}",
                                           str(t.COMPILER_SCRATCH / 'compiler/cmd/kova_format')])
        routed = [t.HEAVY, 'candidate', '--', sys.executable, '-B', str(t.ROOT / 'tools/selfhost/routing.py'), kova,
                  str(t.COMPILER_SCRATCH / 'compiler'), 'src/mir']
        self.assertEqual(tests.argv, routed)
        self.assertEqual(steps(changed, cold=True)[0]['compiler-tests'].argv, [*routed, '--no-cache'])
        self.assertEqual(core.argv[core.argv.index('tools/core_check.py') + 1:][:3], [kova, '<scratch>/core', '--own-llvm'])

    def test_the_formatter_comparison_runs_for_what_the_formatter_reads(self):
        for path in ('src/lexer/lexer.kova', 'src/parser/expr.kova', 'src/ast/ast.kova',
                     'src/doc/doc.kova', 'cmd/kova_format/main.kova', 'tools/selfhost/oracle.py'):
            with self.subTest(path=path):
                self.assertIn('selfhost', steps(Diff((path,)))[0])
        for path in ('src/core/graph.kova', 'src/checker/x.kova', 'kova.toml'):
            with self.subTest(path=path):
                self.assertNotIn('selfhost', steps(Diff((path,)))[0])

    def test_linker_only_for_compiler_tools(self):
        with (patch.dict('os.environ', KOVA_TOOL_LINKER_DIR='', CC='cc'),
              patch.object(sys, 'platform', 'linux'), patch.object(shutil, 'which', return_value='/bin/ld.lld')):
            plan, _ = steps(Diff(('src/checker/expr.kova', 'tests/probes/c-library-linkers/probe.sh')),
                            filters=('=err_c_lib', '=err_c_link', '=export_fn_values'))
            for name in ('cases', 'probes'):
                self.assertFalse({'CC', 'PATH'}.intersection(plan[name].env or {}))
            for name in ('compiler-build', 'compiler-tests'):
                self.assertTrue(plan[name].env['CC'].endswith(' -fuse-ld=lld'))

    def test_tool_linker_override_and_visible_fallback(self):
        t.seed_build.seed.report_fallback.cache_clear()
        with (TemporaryDirectory() as tmp, patch.dict('os.environ', PATH=tmp, CC='cc', KOVA_TOOL_LINKER_DIR=''),
              patch.object(sys, 'platform', 'linux')):
            with redirect_stderr(io.StringIO()) as log:
                original = t.package_environment(t.ROOT)
                self.assertEqual(t.package_environment(t.ROOT), original)
            self.assertEqual(log.getvalue().count('ld.lld'), 1)
            (Path(tmp) / 'ld').symlink_to(sys.executable)
            with patch.dict('os.environ', KOVA_TOOL_LINKER_DIR=tmp, PATH='/bin'):
                tool = t.package_environment(t.ROOT)
            self.assertEqual(tool, dict(original, PATH=f'{tmp}:/bin'))

    def test_a_parser_change_runs_the_formatter_comparison(self):
        parser = Diff(('src/parser/expr.kova',))
        self.assertIn('selfhost', steps(parser)[0])
        mixed = Diff((*parser.paths, 'src/native_link.kova'))
        self.assertEqual(set(steps(mixed, only='compiler-tests')[0]), {'compiler-build', 'compiler-tests'})

    def test_mirror_copies_the_tree_and_keeps_its_outputs(self):
        with TemporaryDirectory() as tmp:
            source, target = Path(tmp, 'source'), Path(tmp, 'target')
            (source / 'src').mkdir(parents=True)
            (source / 'src/a.kova').write_text('a\n')
            (source / 'kova-out').mkdir()
            (source / 'lib').mkdir()  # the checkout's, not the package's
            (target / 'src').mkdir(parents=True)
            (target / 'src/gone.kova').write_text('removed from the source\n')
            (target / 'kova-out').mkdir()
            (target / 'kova-out/cache').write_text('kept\n')
            t.mirror(source, target)
            self.assertEqual(sorted(str(p.relative_to(target)) for p in target.rglob('*')),
                             ['kova-out', 'kova-out/cache', 'src', 'src/a.kova'])
            self.assertEqual((target / 'src/a.kova').stat().st_mtime, (source / 'src/a.kova').stat().st_mtime)

    def test_compiler_build_fails_on_a_rewritten_source(self):
        self.assertIsNotNone(steps(Diff(('src/core/graph.kova',)))[0]['compiler-build'].validate)
        with TemporaryDirectory() as tmp:
            source, target = Path(tmp, 'checkout'), Path(tmp, 'copy')
            for name in ('src/a.kova', 'src/b.test.kova', 'cmd/c/main.kova'):
                (source / name).parent.mkdir(parents=True, exist_ok=True)
                (source / name).write_text('let x = 1\n')
            t.mirror(source, target)
            (target / 'kova-out').mkdir()
            (target / 'kova-out/gen.kova').write_text('not a source\n')
            self.assertEqual(t.rewritten(source, target), [])
            (target / 'src/b.test.kova').write_text('let x: i64 = 1\n')
            (target / 'cmd/c/main.kova').write_text('let x = 1\n')  # written again, unchanged
            self.assertEqual(t.rewritten(source, target),
                             ['a development build rewrites 1 committed file (commit what `kova check` '
                              'writes at the repository root): src/b.test.kova'])

    def test_front_end_changes_check_the_changed_and_routed_cases_and_a_sample_by_hand(self):
        def staged(step):
            names = []
            with patch.object(t, 'stage_cases', side_effect=lambda paths, dest, picked: names.extend(picked)):
                step.prepare()
            return names

        note = ("not run: kova check beyond the changed and routed cases: main's kova-check lane checks every case; "
                '--only check runs a sample of every subject here')
        for path in ('src/checker/expr.kova', 'src/parser/expr.kova', 'src/lexer/lexer.kova',
                     'src/ast/ast.kova', 'src/doc/doc.kova', 'src/diag/diag.kova',
                     'src/check_report.kova', 'src/fixes.kova'):
            with self.subTest(path=path):
                planned, notes = steps(Diff((path,)))
                self.assertNotIn('cases', planned)
                self.assertTrue({'check', 'difftest', 'value-fuzz'}.isdisjoint(planned))
                self.assertIn(note, notes)
        self.assertNotIn('cases', steps(Diff(('src/native/emit.kova',)))[0])
        planned, notes = steps(Diff(('src/parser/expr.kova', 'tests/cases/programs/hello/src/main.kova')),
                               filters=['wordfreq'])
        command = planned['check'].argv
        self.assertEqual(command[:3], [t.HEAVY, 'cases', '--'])
        self.assertEqual(command[7:9], ['<scratch>/check-cases', '--mode=check'])
        self.assertEqual(planned['cases'].why, 'cases: =hello, wordfreq')
        paths = t.case_paths(t.ROOT)
        self.assertEqual(staged(planned['check']), sorted({'hello'} | t.select(paths, ['wordfreq'])))
        self.assertIn(note, notes)
        # By hand: a sample of every subject, a small share of the corpus.
        checker, notes = steps(Diff(('src/checker/expr.kova',)), only='check')
        self.assertEqual(list(checker), ['check'])
        self.assertNotIn(note, notes)
        sample = t.target_sample(paths.keys(), paths, t.CHECK_SAMPLE_PER_SUBJECT)
        self.assertEqual(staged(checker['check']), sorted(sample))
        self.assertEqual({paths[name].parent.name for name in sample}, {path.parent.name for path in paths.values()})
        self.assertLess(len(sample), len(paths) // 4)

    def test_check_sweep_excludes_files_outside_the_check_path(self):
        for path in ('src/doc_command.kova', 'src/parser_extra.kova', 'src/link/elf.kova'):
            with self.subTest(path=path):
                self.assertNotIn('check', steps(Diff((path,)))[0])

    def test_doc_search_changes_run_every_doc_snapshot_case(self):
        paths = t.case_paths(t.ROOT)
        snapshots = doc_snapshot_cases(paths)
        self.assertLessEqual({'doc_c_marks', 'doc_lookup', 'path_matches', 'stream_read_exact'}, snapshots)
        for path in ('src/doc_command.kova', 'src/doc_search.kova', 'src/doc_topics.kova',
                     'src/doc_api.kova', 'docs/ownership.md',
                     'lib/std/list.kova', 'lib/std/ascii/ascii.kova'):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)))
                selected = snapshots | (suggesting_cases() if path.startswith(('lib/std/', 'src/doc_search')) else set())
                expected = whole(selected)
                if path.startswith('lib/std/'):
                    expected = expected | {'err_internals', 'err_module_names'}
                self.assertIn('cases', planned)
                self.assertEqual(planned['cases'].why, 'cases: ' + ', '.join(sorted(expected)))
                if not path.startswith('lib/std/'):  # whole names: never a longer name that contains one
                    self.assertEqual(t.select(paths, sorted(expected)), selected)

    def test_doc_search_ignores_other_text(self):
        self.assertNotIn('cases', steps(Diff(('src/doc/doc.kova',)))[0])
        for path in ('docs/nested/ownership.md', 'docs/notes.txt', 'design/doc.md'):
            with self.subTest(path=path):
                self.assertNotIn('cases', steps(Diff((path,)))[0])
        planned, _ = steps(Diff(('lib/std/crypto/VENDOR.md',)))
        self.assertEqual(planned['cases'].why, 'cases: err_internals, err_module_names')
        planned, _ = steps(Diff(('tests/cases/doc/doc_deps/repos/json/1.0.0/src/json.kova',)))
        self.assertEqual(planned['cases'].why, 'cases: =doc_deps')

    def test_a_snapshot_edited_without_its_macos_form_is_noted(self):
        both = [f'tests/cases/c-abi/err_c_structs/expected{form}.txt' for form in ('', '-macos')]
        note = 'expected.txt changed but not expected-macos.txt, which only a Mac checks: err_c_structs'
        self.assertIn(note, steps(Diff((both[0], 'tests/cases/memory/err_views/expected.txt')))[1])
        self.assertFalse([n for n in steps(Diff(tuple(both)))[1] if n.startswith('expected.txt')])

    def test_std_source_routes_the_cases_whose_snapshots_name_its_lines(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            for case, file, text in (
                    ('panics', 'expected.txt', '  std/fs/fs.kova:52:19 in fs::FileReader.open (try)'),
                    ('panics_more', 'expected.txt', 'std/fs/fs.kova is named, not a line of it'),
                    ('mac', 'expected-macos.txt', 'note: (std/fs/fs.kova:7)'),
                    ('io', 'expected.txt', 'std/io.kova:1:1 and std/fs/fs.kova_other:1'),
                    ('input', 'runs.txt', 'std/fs/fs.kova:1')):
                (root / 'tests/cases/errors' / case).mkdir(parents=True)
                (root / 'tests/cases/errors' / case / file).write_text(text + '\n')
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            with patch.object(t, 'ROOT', root):
                fs = steps(Diff(('lib/std/fs/fs.kova',)))[0]['cases'].why
                both = steps(Diff(('lib/std/fs/fs.kova', 'lib/std/io.kova')))[0]['cases'].why
                other = steps(Diff(('lib/std/list.kova',)))[0]['cases'].why
        self.assertEqual(fs, 'cases: =mac, =panics, err_internals, err_module_names')
        self.assertEqual(both, 'cases: =io, =mac, =panics, err_internals, err_module_names')
        self.assertEqual(other, 'cases: err_internals, err_module_names')

    def test_the_names_of_std_route_the_cases_that_suggest_some(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            for case, text in (('err_suggests', "  std: `stack::is_low`  `pub fn is_low() bool`"),
                               ('err_empty', '  fix: search the standard library with `kova doc --search cell`'),
                               ('err_other', 'fix: a name of std: `is_low`')):
                (root / 'tests/cases/errors' / case).mkdir(parents=True)
                (root / 'tests/cases/errors' / case / 'expected.txt').write_text(text + '\n')
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            with patch.object(t, 'ROOT', root):
                path = 'lib/std/csv/write.kova'
                private = ['// pub fn write_cell()', 'fn write_cell() {']
                why = steps(Diff((path,), {path: private}))[0]['cases'].why
                public = steps(Diff((path,), {path: ['pub fn write_cell() {']}))[0]['cases'].why
        self.assertEqual(why, 'cases: =err_suggests, err_internals, err_module_names')
        self.assertEqual(public, 'cases: =err_empty, =err_suggests, err_internals, err_module_names')

    def test_checker_routes_diagnostic_codes_in_edits_including_assertions(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            for case, text in (('err_nan', 'error[other]: first\nerror[not-finite]: use its name'),
                               ('err_nan_more', 'error[other]: not-finite'),
                               ('unused', 'warning[unused-name]: unused')):
                path = root / 'tests/cases/errors' / case
                path.mkdir(parents=True)
                (path / 'expected.txt').write_text(text + '\n')
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            edits = {'src/checker/walk.test.kova': ['testing::expect(report.name == "not-finite")'],
                     'src/checker/helpers.kova': ['// error("other")', 'warn("unused-name")'],
                     'src/parser/parse.kova': ['error("other")']}
            with patch.object(t, 'ROOT', root):
                why = steps(Diff(tuple(edits), edits), only='cases')[0]['cases'].why
                paths = (*edits, 'tests/cases/errors/unused/expected.txt', 'tests/cases/errors/gone/expected.txt')
                self.assertEqual(steps(Diff(paths, edits), only='cases')[0]['cases'].why, why)
                self.assertNotIn('cases', steps(Diff(tuple(edits)), only='cases')[0])
        self.assertEqual(why, 'cases: =err_nan, =unused')

    def test_checker_routes_lookup_changes_without_an_edited_diagnostic(self):
        for file, line, cases in (
            ('rules_calls', 'let binding: ?String = c.input.scope.binding(found)',
             ('err_type_module_dot', 'err_print_streams')),
            ('rules_c_names', 'if sig.variadic || sig.convention {', ('err_c_fn_pointers',)),
            ('walk_generics_constants', 'return null', ('err_operators',)),
        ):
            with self.subTest(file=file):
                path = f'src/checker/{file}.kova'
                plan, _ = steps(Diff((path,), {path: [line]}), only='cases')
                self.assertIn('cases', plan)
                selected = plan['cases'].why.removeprefix('cases: ').split(', ')
                for case in cases:
                    self.assertIn('=' + case, selected)

    def test_checker_counts_reports_per_snapshot_and_implementation_file(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            source = root / 'src/checker'
            source.mkdir(parents=True)
            (source / 'one.kova').write_text('err("first")\nerr("first")\nerr("second")\n// err("third")\n')
            (source / 'two.kova').write_text('err("third")\n')
            (source / 'one.test.kova').write_text('expect("first", "second", "third")\n')
            case = root / 'tests/cases/errors/near'
            case.mkdir(parents=True)
            for snapshot in ('expected.txt', 'expected-macos.txt'):
                (case / snapshot).write_text('error[first]\n' * 18 + 'error[second]\nwarning[third]\n')
            edits = {str(p.relative_to(root)): ['return null'] for p in source.iterdir()}
            with patch.object(t, 'ROOT', root):
                diff = Diff(tuple(edits), edits)
                self.assertNotIn('cases', steps(diff, only='cases')[0])
                (source / 'two.kova').write_text('err("third")\nerr("second")\nerr("first")\n')
                self.assertEqual(steps(diff, only='cases')[0]['cases'].why, 'cases: =near')
                comment = Diff(('src/checker/two.kova',), {'src/checker/two.kova': ['// notes']})
                self.assertNotIn('cases', steps(comment, only='cases')[0])

    def test_checker_explains_heavy_matches_for_added_removed_and_renamed_files(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            for i in range(21):
                case = root / f'tests/cases/errors/example_{i}'
                case.mkdir(parents=True)
                (case / 'expected.txt').write_text('error[common]\n' * (20 if i == 0 else 1))
            old, new = 'src/checker/old.kova', 'src/checker/new.kova'
            (root / new).parent.mkdir(parents=True)
            line = 'err("common")'
            (root / new).write_text(line)
            for paths in ((old,), (new,), (old, new)):
                with self.subTest(paths=paths), patch.object(t, 'ROOT', root), \
                        patch.object(t, 'snapshot_matches', wraps=t.snapshot_matches) as scan:
                    plan, notes = steps(Diff(paths, {p: [line] for p in paths}), only='cases')
                    scan.assert_called_once()
                    self.assertEqual(plan['cases'].why, 'cases: =example_0')
                    self.assertTrue(any(paths[0] in note and '20' in note and 'example_0' in note for note in notes), notes)

    def test_checker_skips_broad_codes_but_keeps_specific_matches_in_the_same_case(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            for i in range(21):
                path = root / 'tests/cases/errors' / f'err_{i}'
                path.mkdir(parents=True)
                extra = 'warning[specific]: twice\n' * 21 if i == 0 else ''
                (path / 'expected.txt').write_text('error[common]: wrong type\n' + extra)
            edits = {'src/checker/helpers.kova': ['report("common")', 'warn("specific")']}
            with patch.object(t, 'ROOT', root):
                why = steps(Diff(tuple(edits), edits), only='cases')[0]['cases'].why
        self.assertEqual(why, 'cases: =err_0')

    def test_checker_routes_all_cannot_check_cases_only_when_a_diagnostic_is_named(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            for code in ('common', 'cannot-check'):
                for i in range(21):
                    path = root / 'tests/cases/errors' / f'{code}_{i:02}'
                    path.mkdir(parents=True)
                    (path / 'expected.txt').write_text(f'error[{code}]: unsupported\n')
            source = 'src/checker/helpers.kova'
            with patch.object(t, 'ROOT', root):
                expected = 'cases: ' + ', '.join(f'=cannot-check_{i:02}' for i in range(21))
                for line in ('report("common")', '    "new-refusal",'):
                    edit = Diff((source,), {source: [line]})
                    self.assertEqual(steps(edit, only='cases')[0]['cases'].why, expected)
                sibling = 'src/checked/helpers.kova'
                other = Diff((sibling,), {sibling: ['report("common")']})
                self.assertNotIn('cases', steps(other, only='cases')[0])
                snapshot = 'tests/cases/errors/new_case/expected.txt'
                (root / snapshot).parent.mkdir()
                (root / snapshot).write_text('error[fresh]: unsupported\n')
                added = Diff((source, snapshot), {source: ['report("fresh")']})
                self.assertEqual(steps(added, only='cases')[0]['cases'].why, expected + ', =new_case')
                wording = Diff((source,), {source: ['write("unsupported")', '// report("common")']})
                self.assertNotIn('cases', steps(wording, only='cases')[0])

    def test_http_and_random_route_program_runs_on_simulated_worlds(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            for case in ('crawler', 'crawler_live', 'world', 'test_only'):
                path = root / 'tests/cases/programs' / case
                (path / 'src').mkdir(parents=True)
                (path / 'expected.txt').touch()
                if case != 'test_only':
                    (path / 'runs.txt').touch()
                if case != 'world':
                    (path / 'src/site.kova').write_text('import std::http\n')
                if case != 'crawler_live':
                    (path / 'src/main.kova').write_text('let sim = testing::World.new(seed)\n')
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            with patch.object(t, 'ROOT', root):
                for name in ('http/serve', 'random/random', 'csv/write'):
                    why = steps(Diff((f'lib/std/{name}.kova',)), only='cases')[0]['cases'].why
                    expected = '' if name == 'csv/write' else '=crawler, '
                    self.assertEqual(why, f'cases: {expected}err_internals, err_module_names')

    def test_a_renamed_std_file_routes_the_cases_that_name_its_old_path(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            git = init_repo(root)
            (root / 'lib/std').mkdir(parents=True)
            (root / 'lib/std/old.kova').write_text('pub fn f() {\n    panic("stop")\n}\n')
            (root / 'tests/cases/errors/traced').mkdir(parents=True)
            (root / 'tests/cases/errors/traced/expected.txt').write_text('| panic: stop at std/old.kova:2:5\n')
            git('add', '-A')
            git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'std')
            base = git('rev-parse', 'HEAD').strip()
            git('mv', 'lib/std/old.kova', 'lib/std/new.kova')
            git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'rename')
            (root / 'vendor').symlink_to(t.ROOT / 'vendor')
            with patch.object(t, 'ROOT', root), patch.object(t, 'git', git):
                changed = t.changes(base, worktree=False, end='HEAD')
                self.assertEqual(changed.paths, ('lib/std/new.kova', 'lib/std/old.kova'))
                cases = steps(changed)[0]['cases'].why
        self.assertEqual(cases, 'cases: =traced, err_internals, err_module_names')

    def test_cli_output_routes_one_smoke_not_the_heavy_lanes(self):
        for path in ('cmd/kova/main.kova', 'src/diag/diag.kova', 'src/core/backend_report.kova',
                     'src/test_command.kova', 'src/build_outputs.kova', 'src/target_route.kova',
                     'tools/kova_output.py', 'tools/gate/extras.py', 'tools/incremental/link_edits.py'):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)))
                self.assertNotIn('docs', planned)
                self.assertIn('tools/cli_smoke.py', planned['cli-smoke'].argv)
                self.assertNotIn('difftest', planned)
                self.assertNotIn('value-fuzz', planned)
        for path in ('src/checker/members.kova', 'src/parser/expr.kova', 'lib/std/time/time.kova', 'README.md'):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)))
                self.assertNotIn('cli-smoke', planned)

    def test_std_source_lints_the_local_docs_and_checks_target_needs(self):
        path = 'lib/std/path/path.kova'
        planned, _ = steps(Diff((path,), {path: ['// `NUL.txt`']}))
        self.assertIn('compiler-check', planned)
        self.assertEqual(planned['compiler-tests'].argv[8:], ['src/std_needs.test.kova'])
        self.assertEqual(planned['std-docs'].cwd, t.ROOT / 'lib/std')
        self.assertEqual(planned['std-docs'].argv[-3:], ['<scratch>/bootstrap/dev/bin/kova', 'doc', '--lint'])

    def test_std_sources_check_in_report_mode_with_only_the_compiler(self):
        diff = Diff(('lib/std/ascii/ascii.kova', 'lib/std/flags/flags.kova'))
        planned, _ = steps(diff, only='std-check')
        self.assertEqual(list(planned), ['std-check'])
        self.assertEqual(planned['std-check'].argv[3:],
                         ['<scratch>/bootstrap/dev/bin/kova', 'check', '--release', '--std=lib/std', 'lib/std'])
        other = Diff(('lib/std/API.txt', 'tests/example.kova'))
        self.assertNotIn('std-check', steps(other)[0])
        self.assertEqual(steps(other, only='std-check')[0], {})

    def test_filter_inference_from_cases_std_runtime_and_export(self):
        os_kova = 'lib/std/os/os.kova'
        planned, notes = steps(Diff(('tests/cases/programs/hello/runs.txt', 'tests/cases/tooling/err_cleanup/a.kova', 'lib/runtime/io.c',
                                     os_kova), {os_kova: ['c fn f() {']}), filters=['tasks'])
        self.assertEqual(list(planned), ['doc-links', 'runtime-layout', 'windows-c', 'probe-c', 'runtime-conformance',
                                         'selfhost-units', 'facts-witnesses', 'compiler-check', 'compiler-build', 'compiler-tests', 'std-check',
                                         'std-docs', 'cases', 'checked-heap', 'linux-arm64', 'browser-wasm', 'api', 'core', 'probes', 'std-pack-diff'])
        expected = whole(doc_snapshot_cases(t.case_paths(t.ROOT)) | suggesting_cases() | {'err_cleanup', 'hello'}) | {
            'c_library', 'cabi', 'err_internals', 'err_module_names', 'export', 'tasks',
        }
        self.assertEqual(planned['cases'].why, 'cases: ' + ', '.join(sorted(expected)))
        self.assertEqual(planned['cases'].argv[:3], [t.HEAVY, 'cases', '--'])
        self.assertIn(f'--jobs={t.CASE_JOBS}', planned['cases'].argv)
        self.assertEqual([note.split(':')[1] for note in notes],
                         [' the documentation examples', ' linux-arm64 over every case', ' checked-heap over the routed cases',
                          ' sanitized-runtime over the routed cases', ' written-static over the routed cases',
                          " the runtime's C suite for arm64 Linux and macOS", ' broad compiler checks', ' planned test files'])

    def test_compiler_and_python_check_share_the_candidate(self):
        changed = Diff(('src/checker/rules_moves.kova', 'tools/gate/check_cases.py'))
        planned, _ = steps(changed)
        for name in ('compiler-build', 'compiler-tests', 'check'):
            self.assertIn('<scratch>/bootstrap/dev/bin/kova', planned[name].argv)
        self.assertIn(t.CHECK_RUNNER, planned['check'].argv)

    def test_case_modes_run_the_python_runner_on_the_compiler_their_targets_need(self):
        planned, _ = steps(Diff(()), filters=['=hello'], only='cases')
        self.assertNotIn('build', planned)
        self.assertIn(t.CHECK_RUNNER, planned['cases'].argv)
        self.assertIn('--mode=ordinary', planned['cases'].argv)
        for mode in t.SUPPLEMENTAL:
            with self.subTest(mode=mode):
                planned, _ = steps(Diff(()), filters=['=hello'], only=mode)
                self.assertNotIn('build', planned)
                self.assertIn(t.CHECK_RUNNER, planned[mode].argv)
                self.assertIn('--mode=' + mode, planned[mode].argv)
                self.assertIn('<scratch>/bootstrap/dev/bin/kova', planned[mode].argv)
        planned, _ = steps(Diff(()), filters=['=c_zero_width_bitfield_disputed'], only='cases')
        self.assertNotIn('build', planned)
        self.assertIn('<scratch>/bootstrap/dev/bin/kova', planned['cases'].argv)
        planned, _ = steps(Diff(()), filters=['=other_target'], only='cases')
        self.assertIn('<scratch>/bootstrap/target/bin/kova', planned['cases'].argv)

    def test_mixed_edits_use_the_local_linux_kits_and_python_runner(self):
        compiler = 'src/checker/rules_moves.kova'
        with patch.object(t.shutil, 'which', return_value='/usr/bin/qemu-aarch64-static'):
            planned, _ = steps(Diff((compiler, 'tests/cases/collections/chunks/runs.txt')))
            core, _ = steps(Diff((compiler, 'tests/cases/programs/hello/runs.txt')))
        self.assertIn('--own-llvm', core['core'].argv)  # hello is one of the core sections' programs
        self.assertIn('<scratch>/bootstrap/dev/bin/kova', core['linux-arm64'].argv)
        self.assertNotIn('build', planned)
        arm = planned['linux-arm64']
        self.assertIn(t.CHECK_RUNNER, arm.argv)
        self.assertIn('<scratch>/bootstrap/dev/bin/kova', arm.argv)
        self.assertEqual(arm.env, {'KOVA_INTERNAL_RUNNER': 'qemu-aarch64-static'})

    def test_focused_commands_run_the_bootstrapped_compiler(self):
        changed = Diff(('lib/std/ascii/ascii.kova', 'src/native_link.kova',
                        'tests/probes/static-io/probe.sh'))
        for mode in ('std-check', 'value-fuzz', 'docs', 'difftest', 'check', 'c-table-parity', 'probes'):
            with self.subTest(mode=mode):
                planned, _ = steps(changed, only=mode)
                self.assertIn('<scratch>/bootstrap/dev/bin/kova', ' '.join(map(str, planned[mode].argv)))
                self.assertNotIn('build', planned)
                self.assertEqual(planned[mode].threaded, mode == 'probes')

    def test_table_parity_runs_for_its_own_harness_on_every_host(self):
        self.assertIn('c-table-parity', steps(Diff(('tools/selfhost/c_table_parity.py',)))[0])
        for host in ('linux-x86_64', 'linux-arm64', 'macos-arm64'):
            with self.subTest(host=host), patch.multiple(t, X86_LINUX=host == 'linux-x86_64', host_target=lambda: host):
                plan, _ = steps(Diff(()), only='c-table-parity')
                self.assertEqual(list(plan), ['c-table-parity'])
                self.assertIn(str(t.fast_kova(Path('<scratch>'))), plan['c-table-parity'].argv)
                validate = plan['c-table-parity'].validate
                self.assertFalse(validate([f'c-table-parity: {host}: 2 tables, 0 different; target check matched']))
                self.assertTrue(validate([]))

    def test_difftest_runs_the_development_compiler_directly(self):
        planned, _ = steps(Diff(()), only='difftest')
        self.assertEqual(list(planned), ['difftest'])
        self.assertEqual(planned['difftest'].argv, [
            *t.queued('test'), sys.executable, '-B', 'tools/difftest.py', '<scratch>/bootstrap/dev/bin/kova',
            '--seeds=0..127', '--output=<scratch>/difftest/failures'])
        self.assertTrue(planned['difftest'].validate([]))

    def test_updates_only_explicitly_filtered_cases(self):
        planned, _ = steps(Diff(('tests/cases/programs/hello/runs.txt',)),
                           filters=['wanted'], only='cases', update=True)
        self.assertEqual(list(planned), ['cases'])
        self.assertEqual(planned['cases'].why, 'cases: wanted')  # not the edited case

        changed = Diff(('tests/cases/programs/hello/runs.txt',))
        planned, _ = steps(changed, filters=['=chunks'], only='cases', update=True)
        self.assertEqual(list(planned), ['cases'])
        self.assertIn(t.CHECK_RUNNER, planned['cases'].argv)
        self.assertIn('--update', planned['cases'].argv)
        self.assertIn('--filter==chunks', planned['cases'].argv)
        planned, _ = steps(changed, filters=['=other_target'], only='cases', update=True)
        self.assertNotIn('build', planned)
        self.assertIn('<scratch>/bootstrap/target/bin/kova', planned['cases'].argv)
        self.assertIn(t.CHECK_RUNNER, planned['cases'].argv)
        planned, _ = steps(changed, only='cases')
        self.assertNotIn('--update', planned['cases'].argv)

    def test_arm64_lane_runs_the_touched_cases_under_qemu_a_sample_by_hand_or_says_not_run(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            paths = {name: root / name for name in ('main_plain', 'known', 'touched', 'other')}
            for path in paths.values():
                path.mkdir()
                (path / 'expected.txt').write_text('run: main\nexit: 0\n')
            with patch.object(t, 'case_paths', return_value=paths), \
                    patch.object(t, 'pass_sample', return_value={'main_plain'}), \
                    patch.object(t.shutil, 'which', return_value='/usr/bin/qemu-aarch64-static'):
                codegen = Diff(('src/core/a.kova', 'tests/cases/programs/touched/main.kova'))
                planned, notes = steps(codegen, filters=['oth'], scratch=root)
                step = planned['linux-arm64']
                self.assertEqual(step.env, {'KOVA_INTERNAL_RUNNER': 'qemu-aarch64-static'})
                self.assertIn('--target=linux-arm64', step.argv)
                # The touched cases and those --filter adds; the rest is main's.
                self.assertTrue(step.why.endswith(': other, touched'), step.why)
                note = ("not run: linux-arm64 over every case: main's linux-arm64 lane runs every case on "
                        'arm64 Linux; --only linux-arm64 runs a sample under qemu (every case after a change to how '
                        'arm64 programs are built or judged) here')
                self.assertIn(note, notes)
                # By hand: the fixed sample plus changed cases.
                sampled, notes = steps(codegen, only='linux-arm64', scratch=root)
                self.assertTrue(sampled['linux-arm64'].why.endswith(': main_plain, touched'), sampled['linux-arm64'].why)
                self.assertNotIn(note, notes)
                for path in ('src/native/arm64/encode.kova', 'src/core/a.kova'):
                    with self.subTest(path=path):
                        planned, notes = steps(Diff((path,)), scratch=root)
                        self.assertNotIn('linux-arm64', planned)
                        self.assertIn(note, notes)
                for path in ('src/image/wire.kova', 'src/c_build/system_link.kova'):
                    with self.subTest(path=path):
                        diff = Diff((path,))
                        planned, notes = steps(diff, filters=['oth'], scratch=root)
                        self.assertTrue(planned['linux-arm64'].why.endswith(': other'), planned['linux-arm64'].why)
                        self.assertIn(note, notes)
                        sampled, _ = steps(diff, only='linux-arm64', scratch=root)
                        self.assertTrue(sampled['linux-arm64'].why.endswith(': main_plain'), sampled['linux-arm64'].why)
                # The lane's own tooling: the sample; by hand, every case.
                for path in ('tools/target_cases.py', 'tests/targets/linux-arm64.txt'):
                    with self.subTest(path=path):
                        planned, notes = steps(Diff((path,)), scratch=root)
                        self.assertTrue(planned['linux-arm64'].why.endswith(': main_plain'), planned['linux-arm64'].why)
                        self.assertIn(note, notes)
                for path in ('src/native/arm64/encode.kova', 'tools/target_cases.py'):
                    with self.subTest(path=path):
                        corpus, _ = steps(Diff((path,)), only='linux-arm64', scratch=root)
                        self.assertIn('tests/cases', corpus['linux-arm64'].argv)
                        self.assertTrue(corpus['linux-arm64'].why.endswith(': every case'))
                self.assertNotIn('linux-arm64', steps(Diff(('src/checker/views.kova',)), filters=['oth'])[0])
                # A case change alone: no other case's outcome can change.
                alone, _ = steps(Diff(('tests/cases/programs/touched/main.kova',)), scratch=root)
                self.assertIn(t.CHECK_RUNNER, alone['linux-arm64'].argv)
                self.assertTrue(alone['linux-arm64'].why.endswith(': touched'), alone['linux-arm64'].why)
                self.assertTrue(alone['linux-arm64'].why.startswith('case ('), alone['linux-arm64'].why)
            with patch.object(t.shutil, 'which', return_value=None):
                missing, _ = steps(Diff(('src/core/a.kova',)), filters=['hello'])
            self.assertEqual(missing['linux-arm64'].run(), (True, 'not run: no qemu-aarch64-static on the PATH'))

    def test_codegen_leaves_the_bug_hunts_and_samples_to_main_and_runs_changed_probes(self):
        diff = Diff(('src/native/emit.kova', 'tests/probes/static-io/probe.sh', 'src/checker/views.kova'))
        planned, notes = steps(diff)
        self.assertEqual(list(planned), ['doc-links', 'checker-size', 'compiler-c-names', 'py-probes', 'facts-witnesses', 'compiler-check', 'compiler-build', 'compiler-tests', 'record-cost', 'mixed-fuzz', 'probes', 'std-pack-diff'])
        self.assertLessEqual({'native-probes', 'value-fuzz'}, t.gate_lanes(diff).keys())
        self.assertLessEqual({'difftest', 'kova-check', 'linux-arm64'}, set(t.GATE_ALWAYS))
        self.assertIn('--filter=static-io', planned['probes'].argv)
        self.assertEqual([note.split(':')[1] for note in notes if note.startswith('not run: ')],
                         [' the documentation examples', ' kova check beyond the changed and routed cases',
                          ' linux-arm64 over every case', ' broad compiler checks'])

    def test_runtime_conformance_tracks_the_target_inputs(self):
        for path in ('src/target/target.kova', 'tools/macos_target.py', 'tools/build_runtime.py',
                     'vendor/runtime/x86_64-linux-musl.tar.xz', 'vendor/runtime/aarch64-linux-musl.tar.xz'):
            self.assertIn('runtime-conformance', t.gate_lanes(Diff((path,))), path)

    def test_runtime_changes_run_strict_c_hosts_and_walk_growth_oom(self):
        for path, pages in ('lib/runtime/core/core.h', ['browser-wasm']), ('lib/runtime/os/linux/sys.h', []):
            with self.subTest(path=path):
                planned, notes = steps(Diff((path,)))
                self.assertNotIn('probes', planned)  # main's runtime-probes lane runs them
                self.assertLessEqual({'runtime-probes', 'sanitized-runtime', 'written-static', 'runtime-conformance'},
                                     t.gate_lanes(Diff((path,))).keys())
                # The routed C ABI cases' modes are main's: its checking-heap and sanitized-runtime lanes add them, its
                # written-static lane runs every executable case.
                self.assertFalse(set(t.SUPPLEMENTAL) & set(planned))
                self.assertEqual(t.main_cases(Diff((path,))),
                                 {'checked-heap': sorted(t.C_ABI), 'sanitized-runtime': sorted(t.C_ABI)})
                self.assertIn("not run: checked-heap over the routed cases: main's checking-heap lane runs them; "
                              '--only checked-heap runs it here', notes)
                self.assertIn("not run: sanitized-runtime over the routed cases: main's sanitized-runtime lane runs "
                              'them; --only sanitized-runtime runs it here', notes)
                self.assertIn("not run: written-static over the routed cases: main's written-static lane runs every "
                              'executable case; --only written-static runs it here', notes)
                self.assertEqual(list(steps(Diff((path,)), only='written-static')[0]), ['written-static'])
                self.assertEqual(planned['runtime-layout'].argv[-1:], [str(t.ROOT / 'tools/runtime_layout.py')])
                # The probes' C hosts compile, nothing runs: a renamed entry they bind fails here, not in main.
                self.assertEqual(planned['probe-c'].argv[-1:], [str(t.ROOT / 'tests/probes/compile_c.py')])
                # This machine's, and the browser's, which shares these files: the build compiles the runtime for the others, and main's runtime-conformance
                # lane runs the suite on each CI machine; by hand, the others too.
                argv = planned['runtime-conformance'].argv
                self.assertEqual(argv[argv.index(str(t.ROOT / 'tools/runtime_conformance.py')) + 1:], ['host', *pages])
                self.assertIn("not run: the runtime's C suite for arm64 Linux and macOS: main's runtime-conformance "
                              'lane runs it on each CI machine; --only runtime-conformance runs it for both (under qemu, '
                              'built only with an SDK) here', notes)
                self.assertEqual(steps(Diff((path,)), only='runtime-conformance')[0]['runtime-conformance'].argv[-4:],
                                 ['host', 'aarch64-linux-musl', 'aarch64-macos', 'browser-wasm'])
        # The browser's own files, which the host's suite never compiles, and what builds it.
        for path in ('tools/build_runtime.py', 'lib/runtime/os/browser/heap.h', 'lib/runtime/os/browser_test.c', 'lib/runtime/arch/wasm/fill.h',
                     'tools/runtime_browser.mjs', 'tools/wasm_run.mjs', 'tools/std_c_test.c',
                     'lib/std/crypto/hash.h'):
            self.assertEqual(steps(Diff((path,)))[0]['runtime-conformance'].argv[-2:], ['host', 'browser-wasm'], path)

    def test_walk_growth_oom_probe_runs_in_main_on_walk_changes(self):
        for path in ('src/core/walk.kova', 'src/opt/memory.kova', 'src/checker/format.kova',
                     'src/checker/operators.kova'):
            with self.subTest(path=path):
                plan, _ = steps(Diff((path,)))
                if 'probes' in plan:
                    self.assertNotIn('value-walk-growth-oom', plan['probes'].why)
                self.assertIn('runtime-probes', t.gate_lanes(Diff((path,))))

    def test_generated_code_probes_follow_lowering_and_std(self):
        for path in ('src/core/interpolate.kova', 'src/core/verify.kova', 'src/opt/known_inputs.kova',
                     'src/mir/allocate.kova', 'lib/std/string.kova', 'lib/std/mem/mem.kova'):
            with self.subTest(path=path):
                plan, _ = steps(Diff((path,)), only='probes')
                filters = next(arg for arg in plan['probes'].argv if arg.startswith('--filter='))
                self.assertLessEqual({'allocator-family', 'frame-sharing', 'selection-sub-offset', 'wasm-operators'},
                                     set(filters.removeprefix('--filter=').split(',')))

    def test_generated_code_route_accounts_for_probes_of_the_output(self):
        # Ignore platform comments that mention objdump. Heap probes define an interposer in C,
        # sometimes inside the script that runs it.
        observes = re.compile(r'(?m)^(?!\s*#).*\b(?:objdump|KOVA_INTERNAL_OPT_REPORT)\b'
                              r'|^void \*?(?:__wrap_)?(?:malloc|calloc|realloc|free)\(')
        root = t.ROOT / 'tests/probes'
        observers = {path.relative_to(root).parts[0] for path in root.glob('*/**/*')
                     if path.suffix in {'.sh', '.py', '.c'} and observes.search(path.read_text())}
        found = {name for name in observers if t.routable_probe(name)}
        routed = next(route.probes for route in t.ROUTES if route.why == 'generated code')
        # The crypto and password hash lanes check wipes and allocation. Leave Android's eight builds
        # to scheduled runs and direct changes: they cost 8 s wall and 8 CPU-s with the NDK.
        self.assertEqual(found - set(routed), {'android-ndk', 'crypto-key-wipe', 'password-kdf'})

    def test_probe_inputs_follow_the_expanded_selection(self):
        def plan(*names):
            diff = Diff(tuple(f'tests/probes/{name}/probe.sh' for name in names))
            return steps(diff, only='probes')[0]

        with patch.object(shutil, 'which', side_effect=lambda name, *_: self.assertNotEqual(name, 'zig')):
            cache = Diff(('tests/probes/test-pass-cache/test-pass-cache.py',))
            plain, _ = steps(cache, only='probes')
            self.assertEqual(list(plain), ['probes'])
            self.assertEqual(plain['probes'].argv[-3:], ['<scratch>/bootstrap/dev/bin/kova',
                                                       '--filter=test-pass-cache', '--tier=full'])
            mixed = plan('cli-build-outputs', 'paired-test-io', 'main-parameters')
            self.assertIn('<scratch>/bootstrap/target/bin/kova', mixed['probes'].argv)
            self.assertEqual(list(mixed), ['probes'])
            self.assertTrue(mixed['probes'].threaded)
            hosts = plan('cpu-parallelism', 'hosted-cleanup')
            self.assertEqual(list(hosts), ['probes'])
            self.assertEqual(hosts['probes'].argv[-3:], ['<scratch>/bootstrap/dev/bin/kova',
                                                       '--filter=cpu-parallelism,hosted-cleanup', '--tier=full'])
            consumer, notes = steps(Diff(('tests/probes/c-library-linkers/probe.sh',)), only='probes')
            self.assertTrue(any(note.startswith('not run: external Zig interoperability') for note in notes))
            self.assertEqual(list(consumer), ['probes'])
            both = plan('static-heap')  # Also matches static-heap-kept.
            self.assertEqual(list(both), ['probes'])
            self.assertTrue(both['probes'].threaded)

    def test_darwin_probes_and_mixed_cases_use_the_compiler_with_mac_support(self):
        diff = Diff(('tests/probes/cli-build-outputs/probe.sh', 'tests/probes/static-macho-zero-fill/probe.sh'))
        with patch.object(t.shutil, 'which', return_value=None):
            planned, _ = steps(diff, filters=['=other_target', '=chunks'])
        for name in ('cases', 'probes'):
            self.assertIn('<scratch>/bootstrap/target/bin/kova', planned[name].argv)

    def test_missing_mac_keeps_linux_probes_and_cross_platform_refusals(self):
        diff = Diff(tuple(f'tests/probes/{name}/probe.sh' for name in
                          ('cli-build-outputs', 'static-macho-zero-fill', 'static-io')))
        planned, notes = steps(diff, filters=['=other_target', '=c_other_target_build'],
                               no_darwin='no Mac')
        self.assertIn('--filter=static-io', planned['probes'].argv)
        self.assertIn('not run: probes cli-build-outputs, static-macho-zero-fill: no Mac', notes)
        self.assertIn('not run: cases other_target: no Mac', notes)
        self.assertEqual(set(planned['cases'].validate.args[1]), {'c_other_target_build'})
        self.assertIn('<scratch>/bootstrap/dev/bin/kova', planned['cases'].argv)

    def test_a_probe_runs_in_fast_for_its_own_files_and_the_compilers_c_main_runs_it_for_the_rest(self):
        for path in ('src/c_objects.kova', 'src/c_build/system_link.kova', 'src/program_receipt.kova',
                     'src/host/include_trace.kova', 'src/host/host.h', 'src/host/os/linux/include_trace.h',
                     'src/host/os/absent/include_trace.h'):
            with self.subTest(path=path):
                argv = steps(Diff((path,)))[0]['probes'].argv
                filters = next(arg.removeprefix('--filter=') for arg in argv if arg.startswith('--filter='))
                self.assertIn('warm-object-cache-system', filters.split(','))
                self.assertIn('native-probes', t.gate_lanes(Diff((path,))))
        for path in ('src/abi/sysv.kova', 'cmd/kova/main.kova',
                     'src/build_outputs.kova', 'src/package.kova', 'src/add.kova',
                     'src/native/emit.kova', 'src/image/wire.kova', 'src/host/process.kova'):
            with self.subTest(path=path):
                self.assertNotIn('probes', steps(Diff((path,)))[0])
                self.assertIn('native-probes', t.gate_lanes(Diff((path,))))
        for route in t.ROUTES:
            # Those of the tables only read the source, a page's take seconds, those of the C are its only tests from
            # outside, and the Windows lane's programs are built nowhere else on Linux. The index probe checks
            # that its writer and the tools reading the rows agree on the layout.
            if route.probes and route.why not in ('checker tables', 'check index', 'how a page is made', 'C object cache', 'browser std',
                                                  'browser std imports', "the compiler's C", 'Windows programs', 'generated code'):
                self.assertTrue(route.paths.startswith('tests/'), route.why)
        for path in ('src/checker/index_rows.kova', 'src/checker/index_draft.kova', 'src/index/index.kova',
                     'tools/incremental/index_dump.py'):
            with self.subTest(path=path):
                self.assertIn('--filter=check-index-file', steps(Diff((path,)))[0]['probes'].argv)
        for path in ('src/tables/answers.kova', 'src/cells/cells.kova', 'src/checker/reads.kova'):
            with self.subTest(path=path):
                argv = steps(Diff((path,)))[0]['probes'].argv
                self.assertTrue({'--filter=private-tables,whole-answers'} & set(argv), argv)
        for path in ('src/host/host.c', 'src/host/os/linux/spawn.h', 'src/hosted/core/enter.h'):
            with self.subTest(path=path):
                planned = steps(Diff((path,)))[0]
                self.assertIn('py-tools', planned)
                self.assertNotIn('warm-object-cache', ' '.join(planned['probes'].argv))
                self.assertTrue(any('compiler-crash' in arg and 'launch-state' in arg for arg in planned['probes'].argv))
        for path in ('tools/windows_lane.py', 'tools/windows_new/src/main.kova', 'tools/windows_check.c'):
            with self.subTest(path=path):
                self.assertIn('--filter=windows-image', steps(Diff((path,)))[0]['probes'].argv)
        self.assertNotIn('probes', steps(Diff(('tools/windows_run.py',)))[0])

    def test_a_change_to_how_a_page_is_made_runs_its_probes_and_a_sample(self):
        for path in ('src/wasm/emit.kova', 'src/link/wasm/link.kova'):
            with self.subTest(path=path), patch.object(t.shutil, 'which', return_value='/usr/bin/tool'), \
                    patch.object(t, 'run_env', return_value={}):
                planned, _ = steps(Diff((path,)))
                filters = next(arg for arg in planned['probes'].argv if arg.startswith('--filter='))
                self.assertLessEqual({'page-c', 'page-modules', 'page-words', 'wasm-operators'},
                                     set(filters.removeprefix('--filter=').split(',')))
                self.assertIn('browser-wasm', planned)
                self.assertIn('native-probes', t.gate_lanes(Diff((path,))))

    def test_link_and_std_io_changes_leave_the_runtime_modes_to_main(self):
        for path in ('src/native/static_link.kova', 'lib/std/net/net.kova'):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)), filters=['hello'])
                self.assertTrue(set(t.SUPPLEMENTAL).isdisjoint(planned), list(planned))
                self.assertLessEqual({'sanitized-runtime', 'written-static'}, t.gate_lanes(Diff((path,))).keys())

    def test_deleted_probe_is_not_routed_but_deleted_fixture_of_a_live_probe_is(self):
        planned, _ = steps(Diff(('tests/probes/retired/probe.sh',
                                 'tests/probes/static-io/removed-fixture.kova')))
        self.assertIn('--filter=static-io', planned['probes'].argv)

    def test_an_opt_in_probe_is_not_routed(self):
        scripts = {'tests/probes/manual/probe.sh': '# opt-in: manual\ntrue\n',
                   'tests/probes/automatic/probe.sh': 'true\n'}
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            for name, script in scripts.items():
                path = root / name
                path.parent.mkdir(parents=True)
                path.write_text(script)
            with patch.object(t, 'ROOT', root):
                planned, _ = steps(Diff((*scripts, 'tests/probes/manual/gen.py')))
        self.assertIn('--filter=automatic', planned['probes'].argv)

    def test_editing_a_shared_source_runs_the_strict_written_probe(self):
        for case, probe in (
                ('generics/dev_generic_function_value', 'generic-code-value'),
                ('memory/dev_nested_view_error_union', 'nested-view-error-union'),
                ('memory/dev_nullable_writable_place', 'nullable-writable-place')):
            with self.subTest(case=case):
                planned, _ = steps(Diff((f'tests/cases/{case}/main.kova',)))
                self.assertEqual(planned['cases'].why, 'cases: =' + case.split('/')[1])
                self.assertIn('--filter=' + probe, planned['probes'].argv)

    def test_never_the_batch_gate_or_a_release_build(self):
        planned, _ = steps(Diff(tuple(f'{p}x' for p in ('lib/std/', 'lib/runtime/',
                                                         'src/lower/', 'src/checker/',
                                                         'tests/cases/programs/hello/'))))
        for step in planned.values():
            text = ' '.join(map(str, step.argv or []))
            self.assertNotIn('batch.py', text)
            self.assertNotIn('--compile-sweep', text)

    def test_only_runs_one_check(self):
        diff = Diff(('src/lower/a.kova', 'tests/cases/programs/hello/x'))
        self.assertEqual(list(steps(diff, only='cases')[0]), ['selfhost-units', 'cases'])
        self.assertEqual(list(steps(diff, only='difftest')[0]), ['difftest'])
        self.assertEqual(list(steps(diff, only='value-fuzz')[0]), ['value-fuzz'])
        check, _ = steps(diff, only='check')
        self.assertEqual(list(check), ['check'])
        self.assertEqual(check['check'].argv[:3], [t.HEAVY, 'cases', '--'])
        planned, notes = steps(diff, only='probes')
        self.assertEqual((planned, notes), ({}, ['no native probes routed: no remaining probe has changed files']))

    def test_core_source_runs_the_smoke_sections(self):
        diff = Diff(('src/target_route.kova',))
        self.assertEqual(steps(diff)[0]['core'].why, 'sections: scalar, discovery')
        self.assertEqual(list(steps(diff, only='core')[0]), ['core'])

    def test_containment_tooling_has_its_lane(self):
        for path in ('tools/gate/case_containment.c', 'tools/gate/case_watch.py',
                     'tools/gate/check_containment.py', 'tools/gate/check_cases.py', 'tools/gate/case_program.py'):
            self.assertRegex(path, t.LANE_PATHS['case-containment'])

    def test_core_case_runs_its_section_and_smoke(self):
        diff = Diff(('tests/cases/native/dev_core_projected_take/src/main.kova',))
        all_steps, _ = steps(diff)
        core_steps, _ = steps(diff, only='core')
        self.assertEqual(list(core_steps), ['core'])
        self.assertEqual(core_steps['core'].why, 'sections: ownership, scalar, discovery')
        self.assertEqual(all_steps['core'].why, core_steps['core'].why)

    def test_unrelated_change_routes_no_core_sections_even_with_only(self):
        diff = Diff(('tests/cases/tooling/unrelated/main.kova',))
        self.assertNotIn('core', steps(diff)[0])
        self.assertEqual(steps(diff, only='core'), ({}, ['no core sections routed by changed paths']))

    def test_probe_c_edits_run_the_probe_python_suite(self):
        for script in ('compile_c.py', 'test_compile_c.py'):
            diff = Diff((f'tests/probes/{script}',))
            self.assertIn('py-probes', steps(diff)[0])
        plan, _ = steps(Diff(()), only='probe-c')
        self.assertEqual(list(plan), ['probe-c'])
        self.assertEqual(plan['probe-c'].passing, (0, 125))

    @patch.object(t, 'X86_LINUX', True)
    def test_fast_runs_paired_tools_tests_or_the_whole_suite(self):
        diff = Diff(('tools/test.py', 'tools/doc_links.py', 'tools/test_doc_links.py', 'tools/private_refs.py'))
        planned, _ = steps(diff)
        self.assertEqual(planned['py-gate'].argv, [*t.batch.UNITTESTS, 'test_test_cli.py'])
        self.assertEqual(planned['py-tools'].argv, [*t.batch.UNITTESTS, 'test_doc_links.py', 'test_private_refs.py'])
        self.assertEqual(steps(diff, only='py-tools')[0]['py-tools'].argv, t.batch.UNITTESTS)
        self.assertEqual(steps(Diff(('tools/build_runtime.py',)))[0]['py-gate'].argv, t.batch.UNITTESTS)
        unknown = Diff((*diff.paths, 'tools/new.py', 'tools/gate/test_removed.py'))
        for name in ('py-gate', 'py-tools'):
            self.assertEqual(steps(unknown)[0][name].argv, t.batch.UNITTESTS)

    @patch.object(t, 'X86_LINUX', True)
    def test_fast_pairs_soundness_scripts_but_not_shared_inputs(self):
        def argv(*names, only=None):
            diff = Diff(tuple('tools/soundness/' + name for name in names))
            return steps(diff, only=only)[0]['py-soundness'].argv

        self.assertEqual(argv('source_fuzz.py'), [*t.batch.UNITTESTS, 'test_source_fuzz.py'])
        self.assertEqual(argv('value_fuzz.py', 'test_mixed.py'),
                         [*t.batch.UNITTESTS, 'test_mixed.py', 'test_value_fuzz.py'])
        self.assertEqual(argv('source_fuzz.py', only='py-soundness'), t.batch.UNITTESTS)
        for shared in ('fuzz.py', 'state_fuzz.py', 'driver.py', 'state_kit/example.kova', 'test_removed.py'):
            with self.subTest(shared):
                self.assertEqual(argv('source_fuzz.py', shared), t.batch.UNITTESTS)
        # Adding a sibling test doesn't make a shared module safe to run alone.
        with patch.object(Path, 'is_file', return_value=True):
            self.assertEqual(argv('driver.py', 'test_driver.py'), t.batch.UNITTESTS)
            self.assertEqual(argv('new.py', 'test_new.py'), t.batch.UNITTESTS)

    def test_a_tools_change_runs_the_python_tests_alone(self):
        planned, notes = steps(Diff(('tools/gate/batch.py', 'tools/difftest.py')))
        self.assertEqual(list(planned), ['doc-links', 'py-gate', 'py-tools'])
        self.assertEqual([s.cwd for s in planned.values()], [t.ROOT, t.ROOT / 'tools/gate', t.ROOT / 'tools'])
        self.assertEqual(notes, [])

    def test_the_self_checking_programs_run_in_fast_for_generator_changes_in_main_for_compiler_changes(self):
        for path in ('tools/soundness/value_fuzz.py', 'tools/soundness/declines/x/decline.txt'):
            with self.subTest(path):
                self.assertIn('value-fuzz', steps(Diff((path,)))[0])
        for path in (*(f'src/{area}/a.kova' for area in ('lower', 'opt', 'native', 'checker')),
                     'lib/std/a.kova'):
            with self.subTest(path):
                self.assertNotIn('value-fuzz', steps(Diff((path,)))[0])
                self.assertIn('value-fuzz', t.gate_lanes(Diff((path,))))
        self.assertNotIn('value-fuzz', steps(Diff(('tools/soundness/fuzz.py',)))[0])

    def test_damaged_source_files_run_in_fast_for_mutator_changes_in_main_for_compiler_changes(self):
        path = 'tools/soundness/source_fuzz.py'
        validate = steps(Diff((path,)))[0]['source-fuzz'].validate
        self.assertTrue(validate(['source-fuzz: seeds 0..4: 5 passed, 0 failed']))
        n = t.FAST_SOURCE_COUNT
        self.assertFalse(validate([f'source-fuzz: seeds 0..{n - 1}: {n} passed, 0 failed']))
        self.assertIn('source-fuzz', t.gate_lanes(Diff((path,))))
        for path in ('src/lexer/a.kova', 'src/parser/a.kova', 'src/checker/a.kova'):
            with self.subTest(path):
                self.assertNotIn('source-fuzz', steps(Diff((path,)))[0])
                self.assertIn('source-fuzz', t.gate_lanes(Diff((path,))))
        self.assertNotIn('source-fuzz', steps(Diff(('tools/soundness/fuzz.py',)))[0])
        self.assertEqual(list(steps(Diff(('src/lexer/a.kova',)), only='source-fuzz')[0]), ['source-fuzz'])

    def test_a_few_functions_of_many_features_run_in_fast_for_generator_and_checker_changes(self):
        for path in ('tools/soundness/mixed.py', 'tools/soundness/mixed_lets.py', 'src/parser/a.kova', 'src/checker/a.kova'):
            with self.subTest(path):
                self.assertIn('mixed-fuzz', steps(Diff((path,)))[0])
                self.assertNotIn('mixed-fuzz', t.gate_lanes(Diff((path,))))
        self.assertNotIn('mixed-fuzz', steps(Diff(('src/opt/a.kova',)))[0])

    def test_the_tables_the_tools_tests_check_run_them(self):
        for path in ('src/abi/arm_encode.test.kova', 'src/abi/testdata/sysv.txt', 'THIRD_PARTY_NOTICES.md',
                     'LICENSE', 'kova.toml', 'lib/std/regex/LICENSE-GO', 'lib/std/notice.txt', 'vendor/another/a.c',
                     'tools/release/licenses/linux/GPL-2.0', 'tools/release/notices.sha256'):
            with self.subTest(path=path):
                self.assertEqual(steps(Diff((path,)))[0]['py-tools'].argv, t.batch.UNITTESTS)

    def test_the_host_queue_test_runs_alone_after_a_change_to_the_queue(self):
        planned, _ = steps(Diff(('tools/gate/batch.py',)))
        self.assertEqual(planned['py-gate'].env[t.HEAVY_QUEUE_TEST], 'routed')  # test_heavy.py skips it
        self.assertNotIn('heavy-queue', planned)
        for path in ('tools/heavy.sh', 'tools/gate/check_heavy.py', 'tools/gate/test_heavy.py'):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)))
                self.assertEqual(planned['heavy-queue'].argv[-1], str(t.ROOT / 'tools/gate/check_heavy.py'))
        self.assertEqual(list(steps(Diff(('README.md',)), only='heavy-queue')[0]), ['heavy-queue'])

    def test_a_bench_change_runs_the_bench_python_tests_alone(self):
        planned, notes = steps(Diff(('bench/bench.py',)))
        self.assertEqual((list(planned), notes), (['doc-links', 'py-bench'], []))
        step = planned['py-bench']
        self.assertEqual((step.cwd, step.argv), (t.ROOT / 'bench', t.batch.UNITTESTS))
        self.assertEqual(t.short(step), 'unittest in bench')

    def test_markdown_change_runs_the_unwrap_and_link_checks_alone(self):
        # A README's links are checked as well as its prose, never by a build.
        planned, notes = steps(Diff(('bench/README.md',)))
        self.assertEqual((list(planned), notes), (['markdown', 'doc-links', 'py-bench'], []))
        self.assertEqual(t.short(planned['doc-links']), 'tools/doc_links.py --check')
        planned, notes = steps(Diff(('tools/gate/README.md', 'design/gone.md')))
        self.assertEqual((list(planned), notes), (['markdown', 'doc-links'], []))
        self.assertEqual(planned['markdown'].argv[-2:], ['--check', 'tools/gate/README.md'])
        self.assertEqual(t.short(planned['markdown']),
                         'tools/unwrap_md.py --check tools/gate/README.md')

    def test_docs_guide_change_runs_snapshots_and_docs_verifier(self):
        planned, notes = steps(Diff(('docs/ownership.md',)))
        self.assertEqual((list(planned), notes), (['doc-links', 'cases', 'docs'], [notes[-1]]))
        self.assertIn('tools/check_docs.py', planned['docs'].argv[5])

    def test_supplemental_checks_stage_only_the_exact_touched_and_routed_executable_cases(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            paths = {name: root / name for name in ('touched', 'touched_neighbor', 'routed_example', 'err_example',
                                                    'cabi_example')}
            for name, path in paths.items():
                path.mkdir()
                (path / 'expected.txt').write_text('error[x]\n' if name.startswith('err_') else 'pass  main.test.kova "test"\n')
            diff = Diff(('lib/runtime/io.c', 'src/lower/a.kova', 'tests/cases/programs/touched/main.kova'))
            with patch.object(t, 'case_paths', return_value=paths):
                # The runtime's modes by hand: main's lanes run them; the case change still runs checked-heap.
                planned, _ = steps(diff, filters=['routed', 'err_'], scratch=root)
                self.assertEqual([mode for mode in t.SUPPLEMENTAL if mode in planned], ['checked-heap'])
                for mode in t.SUPPLEMENTAL:
                    planned, _ = steps(diff, filters=['routed', 'err_'], only=mode, scratch=root)
                    self.assertEqual(planned[mode].argv[:3], t.queued('test'))
                    self.assertIn(f'--mode={mode}', planned[mode].argv)
                    planned[mode].prepare()
                    self.assertEqual({p.name for p in (root / 'supplemental-cases').iterdir()},
                                     {'touched', 'routed_example', 'cabi_example'})
                    shutil.rmtree(root / 'supplemental-cases')
                # A case change alone: checked-heap over its cases and those --filter adds.
                planned, _ = steps(Diff(diff.paths[2:]), filters=['routed', 'err_'], scratch=root)
                self.assertEqual([mode for mode in t.SUPPLEMENTAL if mode in planned], ['checked-heap'])
                planned['checked-heap'].prepare()
                self.assertEqual({p.name for p in (root / 'supplemental-cases').iterdir()}, {'touched', 'routed_example'})
                unscoped, _ = steps(Diff(('src/lower/a.kova',)))
                self.assertFalse(set(t.SUPPLEMENTAL) & set(unscoped), unscoped)

    def dry_run(self, verbose):
        args = Namespace(update=False, no_cache=False, compiler_mode=None,
                         base='main', dry_run=True, filter=['hello'], only=None, verbose=verbose)
        out = io.StringIO()
        with (patch('subprocess.call', side_effect=AssertionError('ran')),
              patch.object(t, 'git', return_value='base\n'),
              patch.object(t, 'worktree_tree', return_value=('tree', None)),
              patch.object(t, 'changes', return_value=Diff(('src/opt/a.kova',))),
              patch.object(t, 'target', return_value='worktree'),
              patch.object(t, 'pass_sample', return_value={'main_plain'}),
              patch.object(t, 'case_paths', return_value={'hello': Path('hello'), 'main_plain': Path('main_plain')}),
              patch.object(t.shutil, 'which', return_value='/usr/bin/qemu-aarch64-static'), redirect_stdout(out)):
            self.assertEqual(t.fast(args), 0)
        return out.getvalue()

    def test_dry_run_prints_the_plan_and_runs_nothing(self):
        tests = len(list((t.ROOT / 'src/opt').glob('*.test.kova')))
        probes = next(route.probes for route in t.ROUTES if route.why == 'generated code')
        self.assertEqual(self.dry_run(False).splitlines(), [
            'fast (dry run)  bbbbbbbbbbbb→worktree (1 file: code generation or std, compiler package, compiler implementation, lowering, optimiser or native, generated code)',
            '  step private-refs: tools/private_refs.py --strict (1 changed file)',
            '  step doc-links: tools/doc_links.py --check (reads src/opt/a.kova)',
            '  step compiler-c-names: tools/compiler_c_names.py (reads src/opt/a.kova)',
            "  step facts-witnesses: tools/facts_check.py witnesses '<scratch>/bootstrap/dev/bin/kova' '<scratch>/facts-witnesses' (compiler package (src/opt/a.kova))",
            "  step compiler-check: '<scratch>/bootstrap/dev/bin/kova' check --release . (compiler package (src/opt/a.kova))",
            f"  step compiler-build: '<scratch>/bootstrap/dev/bin/kova' build --out-dir={t.ROOT}/kova-out/fast-compiler/compiler-out {t.ROOT}/kova-out/fast-compiler/compiler/cmd/kova_format (development build of the formatter)",
            "  step compiler-tests: tools/selfhost/routing.py '<scratch>/bootstrap/dev/bin/kova' kova-out/fast-compiler/compiler src/opt (compiler package (src/opt/a.kova))",
            "  step cases: tools/gate/check_cases.py '<scratch>/bootstrap/dev/bin/kova' '<scratch>/ordinary-cases' --mode=ordinary --jobs=3 '--report=<scratch>/cases.jsonl' (cases: hello)",
            "  step linux-arm64: tools/gate/check_cases.py '<scratch>/bootstrap/dev/bin/kova' '<scratch>/linux-arm64-cases' --mode=written-static --target=linux-arm64 --jobs=3 '--report=<scratch>/linux-arm64.jsonl' (code generation or std (src/opt/a.kova): hello)",
            f"  step probes: tests/probes/run.py '--timings=<scratch>/probes.tsv' '<scratch>/bootstrap/dev/bin/kova' --filter={','.join(probes)} --tier=full (probes: {', '.join(probes)})",
            "  step std-pack-diff: tools/gate/check_cases.py '<scratch>/bootstrap/dev/bin/kova' '<scratch>/std-pack-diff-cases' --mode=check --jobs=3 '--report=<scratch>/std-pack-diff.jsonl' (lowering, optimiser or native (src/opt/a.kova): hello)",
            '  prerequisite bootstrap: verified Kova seed → development compiler',
            "  note: not run: the documentation examples: main's check-docs lane compiles them; --only docs runs them here",
            "  note: not run: linux-arm64 over every case: main's linux-arm64 lane runs every case on arm64 Linux; --only linux-arm64 runs a sample under qemu (every case after a change to how arm64 programs are built or judged) here",
            "  note: not run: broad compiler checks: main's compiler-package lane runs the command comparison and inventory sweep and all package tests; use --only command-ratchet or --only compiler-tests",
            f'  note: development compiler: planned test files: {tests}, case passes: 2 (release at 16 files or 64 passes)',
            '  note: not run: record-cost: its limits are for a release build of the compiler; --only record-cost makes one',
        ])

    def test_verbose_dry_run_prints_paths_and_whole_commands(self):
        text = self.dry_run(True)
        self.assertIn('fast (dry run): 1 changed path(s)', text)
        self.assertIn('  src/opt/a.kova\n', text)
        self.assertIn('route: lowering, optimiser or native (src/opt/a.kova)', text)
        self.assertIn(f"step cases: $H cases -- {sys.executable} -B {t.CHECK_RUNNER} '<scratch>/bootstrap/dev/bin/kova'", text)
        self.assertNotIn('step difftest:', text)


# Runs a lint with an audit hook and writes, one a line, every file it opened.
OPENED = """
import os, runpy, sys
script, out = sys.argv[1:3]
opened = set()
sys.addaudithook(lambda event, args: opened.add(os.path.abspath(os.fsdecode(args[0])))
                 if event == 'open' and isinstance(args[0], (str, bytes, os.PathLike)) else None)
sys.argv = [script, *sys.argv[3:]]
sys.path.insert(0, os.path.dirname(script))
try:
    runpy.run_path(script, run_name='__main__')
except SystemExit:
    pass
finally:
    names = sorted(opened)
    with open(out, 'w') as file:
        file.write('\\n'.join(names))
"""
# Lints whose run compiles C, too slow for a unit test from a cold cache: their READS go unaudited here;
# main's python-tests lane runs them over the whole tree.
COMPILES = {'std-c-names', 'heap-names', 'windows-c', 'runtime-layout'}


class Lints(unittest.TestCase):
    """Each lint declares what it reads; fast runs it after a change to any of that, and to nothing else."""

    def test_each_lint_reads_only_what_it_declares(self):
        def opened(name):
            lint = t.LINTS[name]
            with TemporaryDirectory(dir='/var/tmp') as tmp:
                out = Path(tmp) / 'opened'
                subprocess.run([sys.executable, '-B', '-c', OPENED, str(t.ROOT / lint.script), str(out), *lint.args],
                               cwd=t.ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
                return [Path(line) for line in out.read_text().splitlines()]

        audited = [name for name, lint in t.LINTS.items() if not lint.each and name not in COMPILES]
        self.assertLessEqual({'doc-links', 'body-state'}, set(audited))
        with ThreadPoolExecutor() as pool:
            for name, paths in zip(audited, pool.map(opened, audited)):
                read = [path.relative_to(t.ROOT).as_posix() for path in paths
                        if path.is_relative_to(t.ROOT) and '__pycache__' not in path.parts]
                with self.subTest(lint=name):
                    self.assertTrue(read)
                    self.assertEqual([path for path in read if not t.LINT_PATHS[name].match(path)], [])

    def test_a_lint_runs_after_a_change_to_what_it_reads_or_to_itself_alone(self):
        for path, lints in (('src/core/plan.kova', ['doc-links', 'compiler-c-names', 'plain-lists']),
                            ('src/checked/module.kova', ['doc-links', 'compiler-c-names', 'plain-lists']),
                            ('src/new.inc', ['doc-links', 'compiler-c-names']),
                            ('src/host/core/crash.h', ['doc-links', 'compiler-c-names', 'runtime-layout']),
                            ('lib/runtime/core/core.h', ['doc-links', 'runtime-layout', 'windows-c']),
                            ('lib/std/kova.toml', ['doc-links', 'std-c-names', 'windows-c']),
                            # Added, moved or deleted: a C file or header of std must be in a module.
                            ('lib/std/once.h', ['doc-links', 'std-c-names', 'windows-c']),
                            ('vendor/mimalloc/src/static.c', ['doc-links', 'heap-names', 'windows-c']),
                            ('tools/test_runtime_layout.py', ['doc-links', 'runtime-layout']),
                            ('tools/unwrap_md.py', ['doc-links'])):
            with self.subTest(path=path):
                planned = steps(Diff((path,)))[0]
                self.assertEqual([name for name in planned if name in t.LINTS], lints)
                for name in lints:
                    self.assertEqual(planned[name].argv[:3], [sys.executable, '-B', str(t.ROOT / t.LINTS[name].script)])
                    self.assertEqual(planned[name].after, ())
        planned, notes = steps(Diff(('README.md',)), only='runtime-layout')
        self.assertEqual((list(planned), planned['runtime-layout'].why, notes),
                         (['runtime-layout'], '--only=runtime-layout', []))

    def test_a_lint_that_declares_no_reads_is_refused(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(t, 'ROOT', Path(tmp)):
            (Path(tmp) / 'lint.py').write_text('PATTERN = r"src/"\n')
            with self.assertRaisesRegex(SystemExit, 'lint.py declares no READS'):
                t.declared_reads('lint.py')
            (Path(tmp) / 'lint.py').write_text('"""A lint."""\nREADS = (r"src/"\n         r"|lib/")\n')
            self.assertEqual(t.declared_reads('lint.py'), 'src/|lib/')


class Shapes(unittest.TestCase):
    """Changes that fast once routed to too few checks or too many."""

    def setUp(self):
        self.enterContext(patch.object(t, 'SHARED_HOST', True))

    def test_a_readme_alone_checks_its_links_and_builds_nothing(self):
        planned, _ = steps(Diff(('bench/README.md',)))
        self.assertIn('doc-links', planned)
        self.assertFalse(t.needs_bootstrap(planned.values()))

    def test_the_arm64_lane_s_own_tooling_runs_its_tests_and_a_sample_not_the_lane(self):
        with patch.object(t.shutil, 'which', return_value='/usr/bin/qemu-aarch64-static'):
            planned, notes = steps(Diff(('tools/target_cases.py',)))
        self.assertEqual(list(planned), ['doc-links', 'py-tools', 'linux-arm64', 'browser-wasm'])
        names = planned['linux-arm64'].why.split(': ', 1)[1].split(', ')
        self.assertLess(len(names), 100)
        self.assertNotIn('tests/cases', planned['linux-arm64'].argv)
        self.assertTrue(any(note.startswith('not run: linux-arm64 over every case') for note in notes))

    def test_the_case_runner_checks_a_sample_in_check_mode(self):
        with patch.object(t.shutil, 'which', return_value='/usr/bin/qemu-aarch64-static'):
            planned, notes = steps(Diff(('tools/gate/case_program.py',)))
        self.assertIn('--mode=check', planned['check'].argv)
        self.assertTrue(planned['check'].why.startswith('case runner (tools/gate/case_program.py): a sample of each subject'),
                        planned['check'].why)
        self.assertFalse([note for note in notes if 'kova check' in note])
        paths = t.case_paths(t.ROOT)
        with patch.object(t, 'stage_cases') as stage:
            planned['check'].prepare()
        self.assertEqual(stage.call_args.args[2], sorted(t.target_sample(paths.keys(), paths, t.CHECK_SAMPLE_PER_SUBJECT)))
        # A front-end change still leaves the sample to main.
        self.assertNotIn('check', steps(Diff(('src/parser/expr.kova',)))[0])

    def test_http_tls_and_certificate_sources_run_their_own_cases_not_the_external_suites(self):
        for path, cases in (
                ('lib/std/http/client.kova', {'=http_client', '=http_client_stream', '=http_client_redirects'}),
                ('lib/std/http/redirects.kova', {'=http_client', '=http_client_stream', '=http_client_redirects'}),
                ('lib/std/tls/handshake.kova', {'=tls13', '=tls12_flight', '=http_client_tls'}),
                ('lib/std/x509/names.kova', {'=x509_verify', '=tls13_flight_certificate'}),
                ('lib/std/regex/regex.kova', {'=regex_limit_length', '=regex_limit_depth', '=regex_limit_repeat',
                                              '=regex_limit_size', '=regex_parse', '=regex_search'})):
            with self.subTest(path=path):
                planned, _ = steps(Diff((path,)))
                filters = set(planned['cases'].why.removeprefix('cases: ').split(', '))
                self.assertLessEqual(cases, filters)
                self.assertNotIn('tls-suites', planned)
        self.assertIn('tls-suites', t.gate_lanes(Diff(('lib/std/tls/handshake.kova',))))
        self.assertNotIn('=http_client', steps(Diff(('lib/std/http/serve.kova',)))[0]['cases'].why)

    def test_every_case_a_route_names_whole_exists(self):
        paths = t.case_paths(t.ROOT)
        for route in t.ROUTES:
            for name in route.cases:
                if name.startswith('='):
                    with self.subTest(route=route.why, case=name):
                        self.assertIn(name[1:], paths)

    def test_a_removed_case_is_not_selected_but_one_left_without_its_snapshot_is(self):
        gone = ('tests/cases/programs/gone_case/expected.txt', 'tests/cases/programs/gone_case/main.kova')
        planned, _ = steps(Diff(gone))
        self.assertNotIn('cases', planned)
        self.assertNotIn('build', planned)
        with TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(t, 'ROOT', Path(tmp)):
            (Path(tmp) / 'tests/cases/programs/kept').mkdir(parents=True)
            (Path(tmp) / 'tests/cases/programs/kept/main.kova').write_text('fn main() {}\n')
            planned, _ = steps(Diff(('tests/cases/programs/kept/expected.txt',)))
        self.assertEqual(planned['cases'].why, 'cases: =kept')


class MacPlan(unittest.TestCase):
    """On the Mac, fast runs its commands without heavy.sh, and its cases as the passes of the Mac's own lane."""

    def setUp(self):
        mac = patch.multiple(t, X86_LINUX=False, SHARED_HOST=False, DELEGATED=[],
                             HOST_PASSES=t.lane_passes(NATIVE['macos-arm64']))
        mac.start()
        self.addCleanup(mac.stop)

    def test_cases_run_as_the_lane_s_passes_judged_by_their_exceptions(self):
        diff = Diff(('tests/cases/programs/hello/runs.txt', 'lib/runtime/io.c', 'tools/heavy.sh',
                     'src/core/graph.kova', 'tools/cli_smoke.py'))
        planned, notes = steps(diff)
        self.assertTrue({'sanitized-runtime', 'heavy-queue', 'core', 'cli-smoke'}.isdisjoint(planned))
        self.assertIn("not run: sanitized-runtime: macos-arm64's lane has no such pass; main runs it on x86-64 Linux",
                      steps(diff, only='sanitized-runtime')[1])
        # Left to main by the runtime change: no --only here runs it.
        self.assertIn("not run: sanitized-runtime over the routed cases: main's sanitized-runtime lane runs them; "
                      "macos-arm64's lane has no such pass", notes)
        for name in ('core', 'cli-smoke', 'heavy-queue'):
            self.assertIn(f'not run: {name}: {t.X86_LINUX_STEPS[name]}; main checks it', notes)
        self.assertIn(f'not run: py-tools: {t.X86_LINUX_STEPS["python"]}; main checks it', notes)
        self.assertFalse([name for name in planned if name.startswith('py-')])
        self.assertTrue(all(t.HEAVY not in step.argv for step in planned.values() if step.argv))
        cases = planned['cases']
        kova = '<scratch>/bootstrap/bin/kova'  # the whole install a machine without the staged bootstrap makes
        # In a copy, as everywhere: under the repository, `kova doc` reads the compiler's package too.
        self.assertEqual(cases.argv, [sys.executable, '-B', t.CHECK_RUNNER, kova, '<scratch>/ordinary-cases',
                                      '--mode=ordinary', f'--jobs={t.CASE_JOBS}', '--report=<scratch>/cases.jsonl'])
        with patch.object(t, 'stage_cases') as stage:
            cases.prepare()
        self.assertIn('hello', stage.call_args.args[2])
        self.assertEqual((cases.after, cases.passing), ((), (0, 1, 125)))
        self.assertEqual(cases.validate.args[0], 'macos-arm64')
        self.assertIn('hello', cases.validate.args[2])
        written = steps(diff, only='written-static')[0]['written-static']
        self.assertEqual(written.argv, [sys.executable, '-B', t.CHECK_RUNNER, kova, '<scratch>/supplemental-cases',
                                        '--mode=written-static', '--target=macos-arm64', f'--jobs={t.CASE_JOBS}',
                                        '--report=<scratch>/written-static.jsonl'])
        self.assertEqual(written.validate.args[0], 'macos-arm64-written')
        self.assertEqual(planned['checked-heap'].validate.args[0], 'macos-arm64-checked-heap')

    def test_probe_c_hosts_compile_after_a_change_to_one_or_its_configurations(self):
        script = 'tests/probes/hosted-rest/probe.sh'
        for diff in (Diff(('tests/probes/static-runtime/layout.h',)), Diff(('tests/probes/compile_c.py',)),
                     Diff((script,), {script: ['# c-check: hosted-rest.c -DKOVA_TRACE=1']})):
            with self.subTest(paths=diff.paths):
                self.assertIn('probe-c', steps(diff)[0])
        for diff in (Diff((script,), {script: ['set -eu']}), Diff(('src/native/emit.kova', 'tools/test.py'))):
            with self.subTest(paths=diff.paths):
                self.assertNotIn('probe-c', steps(diff)[0])

    def test_native_probes_say_they_did_not_run(self):
        planned, notes = steps(Diff(('tests/probes/static-io/probe.sh',)))
        self.assertNotIn('probes', planned)
        self.assertIn(f'not run: probes: {t.X86_LINUX_STEPS["probes"]}; main checks it', notes)


class FastRun(unittest.TestCase):
    """`fast` on a tools change: private-refs, then its two Python steps, py-gate and py-tools, answered by
    `logs` in that order. The steps run at once: a red answer comes after every green one, and a step
    `logs` doesn't answer is still running when the run stops."""

    scratch_path = r'/[^\s]*/kova-fast\.\w+'

    def run_fast(self, logs, verbose=False, *, refs="", refs_exit=0):
        answers = {'private_refs.py': (refs, refs_exit), 'doc_links.py': ('doc links: OK (9 files)\n', 0),
                   **dict(zip(('gate', 'tools'), logs))}
        greens = threading.Semaphore(0)
        stopped = threading.Event()
        stop = t.Commands.stop

        def call(argv, *, cwd, stdout, **_):
            name = Path(argv[2]).name if Path(argv[2]).name in answers else Path(cwd).name
            if name == 'private_refs.py':
                self.assertIn('--strict', argv)
            if name not in answers:
                self.assertTrue(stopped.wait(5))
                return -signal.SIGTERM, 0.0
            text, rc = answers[name]
            if rc:
                for _ in range(sum(not code for _, code in answers.values())):
                    self.assertTrue(greens.acquire(timeout=5))
            stdout.write(text)
            if not rc:
                greens.release()
            return rc, 1.0

        def stopping(commands):
            stop(commands)
            stopped.set()

        out = io.StringIO()
        args = Namespace(update=False, no_cache=False, compiler_mode=None,
                         base='main', dry_run=False, filter=[], only=None, verbose=verbose)
        with (TemporaryDirectory(dir='/var/tmp') as tmp,
              patch.object(t, 'receipt_root', return_value=Path(tmp)),
              patch.object(t, 'worktree_tree', return_value=('tree', None)),
              patch.object(t, 'git', return_value='c' * 40),
              patch.object(t, 'changes', return_value=Diff(('tools/gate/batch.py', 'tools/difftest.py'))),
              patch.object(t.Commands, 'call', side_effect=call), patch.object(t.Commands, 'stop', stopping),
              patch.object(t, 'target', return_value='c' * 12),
              redirect_stdout(out)):
            status = t.fast(args)
        text = out.getvalue()
        if scratch := re.search(f'({self.scratch_path})', text):
            shutil.rmtree(scratch[1], ignore_errors=True)
        return status, text

    def test_a_pass_is_a_header_and_one_line(self):
        status, text = self.run_fast([('Ran 12 tests in 0.1s\nOK\n', 0), ('Ran 3 tests in 0.1s\nOK\n', 0)])
        self.assertEqual(status, 0)
        header, result = text.splitlines()
        self.assertEqual(header, 'fast  bbbbbbbbbbbb→cccccccccccc (2 files: gate tools, tools)')
        self.assertRegex(result, r'^PASS \d+\.\ds \(cpu \d+\.\ds, peak RSS \d+ MiB, queue \d+\.\d\ds\) · private-refs \d+\.\ds · doc-links \d+\.\ds · py-gate \d+\.\ds \(12 tests\) · py-tools \d+\.\ds \(3 tests\)$')

    def test_private_references_fail_fast(self):
        finding = 'docs/net.md:2: task ID\n'
        status, text = self.run_fast([], refs=finding, refs_exit=1)
        self.assertEqual(status, 1)
        self.assertIn(finding, text)
        self.assertIn('private-refs failed, not run: py-gate, py-tools', text)

    def test_a_fail_prints_the_failing_step_and_its_log_tail_alone(self):
        noise = ''.join(f'line {i}\n' for i in range(50))
        status, text = self.run_fast([('Ran 12 tests in 0.1s\nOK\n', 0),
                                     (noise + 'FAIL: test_x\nAssertionError: boom\n', 1)])
        self.assertEqual(status, 1)
        lines = text.splitlines()
        self.assertRegex(lines[1], rf'^FAIL py-tools \(exit 1\)  log: {self.scratch_path}/py-tools\.log$')
        self.assertEqual(lines[2:-1], [f'  line {i}' for i in range(22, 50)]
                         + ['  FAIL: test_x', '  AssertionError: boom'])
        self.assertRegex(lines[-1], rf'^FAIL \d+\.\ds \(cpu .*?\) · py-tools failed \(logs: {self.scratch_path}\)$')
        self.assertNotIn('py-gate', text)  # nothing from the step that passed

    def test_a_first_red_names_the_steps_not_run(self):
        status, text = self.run_fast([('FAILED (failures=1)\n', 1)])
        self.assertEqual(status, 1)
        self.assertIn('· py-gate failed, not run: py-tools (logs: ', text.splitlines()[-1])

    def test_verbose_prints_commands_and_the_receipt(self):
        status, text = self.run_fast([('Ran 12 tests in 0.1s\nOK\n', 0), ('Ran 3 tests in 0.1s\nOK\n', 0)], verbose=True)
        self.assertEqual(status, 0)
        self.assertIn('fast: 2 changed path(s) since bbbbbbbbbbbb\n  tools/gate/batch.py\n', text)
        self.assertIn(f'fast: py-gate: {sys.executable} -B {t.ROOT}/tools/gate/unittests.py', text)
        self.assertRegex(text, r'py-tools  pass +\d+\.\d s +1\.0 cpu-s  OK')
        self.assertIn('  result: pass', text)

    def test_tally_reads_the_counts_each_check_reports(self):
        for lines, tally in [(['cases: 12 cases, 1 failed'], '11/12'),
                             (['check cases: 6 of 800 cases (filter: hello), 0 failed'], '6/6'),
                             (['browser-wasm cases: 3 cases, 0 failed',
                               'browser-wasm outcomes: 1 passed, 2 not yet, 0 failed, 0 not run'], None),
                             (['Ran 7 tests in 0.2s', 'OK'], '7 tests'),
                             (['Ran 2 tests in 0.2s', 'OK', 'check_docs: 3 files, 10 blocks checked, 0 failed'], '10 blocks'),
                             (['checker-size: 9 lines, +2 against main; +0.0% since the last clean-up, at most 9'], '9 lines, +2 against main'),
                             (['record-cost: p, check: 9.0 million instructions, -10.0% of the limit 10: lower the limit to 9',
                               'record-cost: passed'], 'lower the limit'),
                             (['OK'], None)]:
            self.assertEqual(t.tally(lines), tally, lines)


class FastScope(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(t, 'SHARED_HOST', True))  # as in Fast

    def dry_run(self, paths, *flags):
        out = io.StringIO()
        with (patch.object(t, 'changes', return_value=Diff(paths, base='c' * 40)) as changes,
              patch.object(t, 'git', return_value='c' * 40) as git,
              patch.object(t, 'worktree_tree', return_value=('tree', None)),
              patch.object(t, 'target', return_value='worktree'),
              patch.object(t.subprocess, 'call', side_effect=AssertionError('ran')), redirect_stdout(out)):
            self.assertEqual(t.main(['fast', '--base', 'abc123', '--dry-run', *flags]), 0)
        git.assert_called_once_with('merge-base', '--', 'abc123', 'HEAD')
        changes.assert_called_once_with('c' * 40, worktree=True, end='tree', env=None)
        return out.getvalue()

    def test_every_fast_step_can_be_retried_by_name(self):
        # Give the checks scoped to changed files something to run on.
        paths = ('README.md', 'lib/std/ascii/ascii.kova', 'src/parser/parser.kova', 'bench/README.md',
                 'tools/soundness/fuzz.py', 'tests/probes/static-io/probe.sh', 'tests/cases/programs/hello/runs.txt')

        def names(changed, *flags):
            return set(re.findall(r'^  step (\S+):', self.dry_run(changed, *flags), re.M))

        with patch.multiple(t, X86_LINUX=True, HOST_PASSES={}), patch.object(t, 'reuse_lanes', return_value=['a lane']):
            printed = names(paths)
            for name in t.FAST_ONLY:
                with self.subTest(name=name):
                    retry = names(paths, '--only', name)
                    self.assertIn(name, retry)
                    printed.update(retry)
            self.assertEqual(printed, set(t.FAST_ONLY))
        for name in ('api', 'compiler-build'):
            self.assertEqual(names((), '--only', name), {name})

    def test_fast_compiler_mode_tracks_the_work_that_reaches_the_compiler(self):
        with patch.object(t, 'X86_LINUX', True):
            for path, flags, mode in [
                ('kova.toml', [], 'release'),
                ('src/untested/file.kova', [], 'release'),
                ('src/checker/checker.kova', [], 'release'),
                ('src/lexer/lexer.kova', [], 'development'),
                ('src/target/target.kova', [], 'development'),
                ('src/lexer/lexer.kova', ['--only=compiler-tests'], 'release'),
                ('kova.toml', ['--compiler-mode=development'], 'development'),
                ('src/target/target.kova', ['--compiler-mode=release'], 'release'),
                ('src/target/target.kova', ['--only=record-cost'], 'release'),
            ]:
                with self.subTest(path=path, flags=flags):
                    self.assertIn(f'→ {mode} compiler', self.dry_run((path,), *flags))

    def test_short_case_passes_are_not_package_test_files(self):
        with patch.object(Path, 'glob', return_value=range(15)):
            self.assertEqual(t.fast_compiler(['src/example'], 63)[0], 'development')
        with patch.object(Path, 'glob', return_value=range(8)):
            self.assertEqual(t.fast_compiler(['src/a', 'src/b'], 0)[0], 'release')

    def test_count_selected_cases_not_filter_arguments(self):
        paths = {f'example{i}': Path('example') for i in range(64)}
        with patch.object(t, 'X86_LINUX', True), patch.object(t, 'case_paths', return_value=paths):
            text = self.dry_run((), '--only=cases', '--filter=example')
            self.assertIn('release compiler: planned test files: 0, case passes: 64', text)

    def test_update_cannot_be_abbreviated(self):
        for flag in ('-D', '-Dup', '-Dupdate=false'):
            with self.subTest(flag=flag), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                t.main(['fast', '--dry-run', '--only=cases', '--filter==hello', flag])
            self.assertEqual(exc.exception.code, 2)

    def test_filter_takes_case_paths_and_refuses_a_part_that_selects_no_case(self):
        text = self.dry_run((), '--only=cases', '--filter=c-abi/cabi,tests/cases/modules/err_deps/')
        self.assertIn("(cases: =cabi, =err_deps)", text)
        # Every --only, an update too: a step over no case would pass having checked nothing.
        for flags, unmatched in [(['--filter=c-abi/cabix'], 'c-abi/cabix'),
                                 (['--only=cases', '--filter=hello,no_such_case'], 'no_such_case'),
                                 (['--only=cases', '-Dupdate=true', '--filter==no_such_case'], '=no_such_case'),
                                 (['--only=check', '--filter=modules/cabi'], 'modules/cabi')]:
            with (self.subTest(flags=flags), redirect_stderr(io.StringIO()) as err,
                  self.assertRaises(SystemExit) as exc):
                t.main(['fast', '--dry-run', *flags])
            self.assertEqual(exc.exception.code, 2)
            self.assertIn(f'no case under tests/cases/ matches {unmatched}: ', err.getvalue())

    def test_default_base_checks_the_last_commit_only_when_clean_at_main(self):
        def plan(*flags):
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(t.main(['fast', '--dry-run', '-v', *flags]), 0)
            return out.getvalue()

        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            git = init_repo(root)
            with patch.object(t, 'ROOT', root), patch.object(t, 'git', git):
                with self.assertRaisesRegex(SystemExit, r'root commit; there is no HEAD~1'):
                    plan()

                git('switch', '-qc', 'topic')
                (root / 'tools/example.py').write_text('# A changed tool\n')
                git('add', '-A')
                git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'tool')
                ahead = plan()
                self.assertIn('route: tools (tools/example.py)', ahead)
                self.assertNotIn('HEAD~1', ahead)

                git('switch', '-q', 'main')
                git('merge', '-q', '--ff-only', 'topic')
                self.assertEqual(plan(), 'fast: clean tree at main; comparing against HEAD~1\n' + ahead)
                explicit = plan('--base=main')
                self.assertIn('0 changed path(s)', explicit)
                self.assertNotIn('HEAD~1', explicit)

                git('switch', '-q', '--detach', 'HEAD~1')
                self.assertIn('0 changed path(s)', plan())
                git('switch', '-q', 'main')
                (root / 'untracked.md').write_text('uncommitted\n')
                dirty = plan()
                self.assertIn('1 changed path(s)', dirty)
                self.assertIn('untracked.md', dirty)
                self.assertNotIn('HEAD~1', dirty)

                git('add', 'untracked.md')
                (root / 'untracked.md').unlink()
                staged_only = plan()
                self.assertIn('0 changed path(s)', staged_only)
                self.assertNotIn('HEAD~1', staged_only)

    def test_unindexed_markdown_diff_keeps_cheap_checks(self):
        text = self.dry_run(('design/memory.md', 'tools/gate/README.md'))
        self.assertEqual([line.split()[1] for line in text.splitlines()[1:]], ['private-refs:', 'markdown:', 'doc-links:'])

    def test_filter_adds_to_changed_cases_and_markdown_is_routed(self):
        text = self.dry_run(('tests/cases/programs/hello/runs.txt', 'docs/ownership.md', 'design/memory.md'),
                            '--filter=err_operators')
        self.assertIn('(3 files: docs, case, doc lookup and search)', text)
        expected = whole(doc_snapshot_cases(t.case_paths(t.ROOT)) | {'hello'}) | {'err_operators'}
        self.assertIn('(cases: ' + ', '.join(sorted(expected)) + ')', text)
        self.assertIn('step docs:', text)
        self.assertIn('tools/unwrap_md.py --check design/memory.md', text)


def init_repo(root):
    git = partial(t.git, cwd=root)
    git('init', '--quiet', '-b', 'main')
    (root / 'guide.md').write_text('original\n')
    ratchet = root / 'tools/selfhost/cases-ratchet.tsv'
    ratchet.parent.mkdir(parents=True)
    ratchet.touch()
    git('add', '-A')
    git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'initial')
    return git


class FastCheckout(unittest.TestCase):
    """Drive main(['fast', ...]) in a Git checkout. Record at the command boundary,
    not at plan construction. Stand-ins keep the tools tests from testing themselves."""
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(dir='/var/tmp')))
        self.git = init_repo(self.root)
        self.write('.gitignore', 'kova-out/\n')
        self.write('tools/selfhost/cases-ratchet.tsv', 'programs/example\tcheck\tformat probe\t1\n')
        self.write('tests/cases/programs/example/expected.txt', 'exit: 0\n\nrun: ok\n')
        for case in ('cabi', 'err_module_names', 'deps', 'compile_only_target'):
            self.write(f'tests/cases/programs/{case}/expected.txt', 'exit: 1\n')
        for tool in ('tools/selfhost/routing.py', 'tools/gate/verdicts.py'):
            self.write(tool, (t.ROOT / tool).read_text())
        (self.root / 'vendor').symlink_to(t.ROOT / 'vendor')
        self.write('kova.toml', 'name = "compiler"')
        self.write('src/parser/expr.kova')
        self.write('src/add.kova')
        self.write('src/shared/a.test.kova', 'test "example" {}\n')
        self.write('lib/std/API.txt')
        self.write('lib/runtime/object.c')
        self.write('docs/guide.md')
        self.git('add', '-A')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'sources')
        self.commands = {}
        self.package = self.root / 'kova-out/fast-compiler'
        self.enterContext(patch.multiple(t, ROOT=self.root, git=self.git, COMPILER_SCRATCH=self.package, X86_LINUX=True, HOST_PASSES={},
                                         SHARED_HOST=False, DELEGATED=[]))
        self.enterContext(patch.object(t.verify_switch, 'bootstrap', self.bootstrap))
        self.enterContext(patch.object(t.dev_compiler, 'provision'))
        self.enterContext(patch.object(t.Commands, 'call', self.command))
        self.enterContext(patch.object(t.shutil, 'which', return_value='/bin/qemu'))
        for verdict in ('target_verdict', 'pack_verdict'):
            self.enterContext(patch.object(t, verdict, return_value=[]))

    def write(self, name, text=''):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def bootstrap(self, root, out, source, **options):
        self.assertEqual(root, self.root)
        self.assertEqual(options['mode'], 'fast')
        self.target = out / 'target/bin/kova'
        self.dev = self.write(out / 'dev/bin/kova',
                              f'#!/bin/sh\necho "$0 $1" >> "{root}/kova-out/ran"\n'
                              'if [ "$1 $2" = "test --list" ]; then echo "src/shared/a.test.kova: example"; fi\n')
        self.dev.chmod(0o755)
        self.write(out / 'compiler.txt', source)
        self.write(out / 'builder.txt', 'builder: seed')
        self.index = self.write(out / 'reference/bin/kova-runtime/x86_64-linux-musl/runtime-dev.idx', 'KOVARIX\x03' + 'a' * 32)
        for name in t.verify_switch.STD_ASSETS:
            self.write(out / 'reference/bin/kova-runtime' / name, 'asset')
        writer = self.write(out / 'reference/runtime_index', '''#!/usr/bin/python3
import sys
from pathlib import Path
for mode in ('dev', 'release'):
    index = Path(sys.argv[1]) / 'kova-runtime/aarch64-macos' / f'runtime-{mode}.idx'
    index.write_bytes(b'KOVARIX\\x03' + bytes.fromhex(sys.argv[2]))
''')
        if getattr(self, 'stale', False):
            writer.write_text(writer.read_text().replace('bytes.fromhex(sys.argv[2])', 'bytes(32)'))
        writer.chmod(0o755)
        t.verify_switch.bind_std(out / 'reference/bin/kova-runtime', t.verify_switch.std_inputs(root))
        self.dev.with_name('kova-runtime').symlink_to(out / 'reference/bin/kova-runtime')
        if options.get('threaded'):
            fixture = self.write(self.dev.with_name('kova-threads'), 'native threads')
            fixture.chmod(0o755)
            t.verify_switch.bind_driver(self.dev, self.dev.with_name('kova-runtime'))
            t.verify_switch.bind_driver(fixture, self.dev.with_name('kova-runtime'), 'driver-threads')
        self.runtime = t.verify_switch.runtime(root, out / 'reference')
        return self.dev, self.runtime

    def command(self, argv, *, stdout, env, **options):
        name = Path(stdout.name).stem
        self.commands[name] = list(map(str, argv))
        if name in t.NATIVE_STEPS:
            if str(self.target) in argv:
                self.assertTrue(self.target.samefile(self.dev))
                self.assertFalse(self.target.with_name('kova-runtime').samefile(self.dev.with_name('kova-runtime')))
                self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '61' * 32)
            else:
                self.assertLessEqual(self.runtime.items(), env.items())
        if name in ('checked-heap', 'check', 'cases'):
            report = next(a.split('=', 1)[1] for a in argv if a.startswith('--report='))
            row = {'case': 'example', 'class': 'eligible', 'status': 'pass'}
            cost = {'cpu_us': 1, 'wall_us': 2}
            kinds = {'check': ['check'], 'cases': ['test_default', 'format'], 'checked-heap': ['test_default']}
            row['timing'] = cost | {'actions': [{'kind': kind, 'cost': cost} for kind in kinds[name]]}
            mode = 'ordinary' if name == 'cases' else name
            staged = Path(argv[argv.index(f'--mode={mode}') - 1])
            cases = list(staged.iterdir())
            Path(report).write_text(''.join(json.dumps(row | {'case': case.name}) + '\n' for case in cases))
            stdout.write(('' if name == 'cases' else name + ' ') + f'cases: {len(cases)} cases, 0 failed\n')
        if name == 'orders':
            stdout.write('orders: passed\n')
        if name == 'record-cost':
            stdout.write('record-cost: passed\n')
        if name == 'test-passes':
            stdout.write('test-passes: passed\n')
        if name == 'mixed-fuzz':
            stdout.write('mixed: seed 1: 110 functions run, 0 finds, 0 known; 9 CPU-s, 3 s wall\n')
        if name == 'compiler-tests' or argv[0] == str(getattr(self, 'dev', None)):
            return subprocess.call(argv, cwd=self.root, env=env, stdout=stdout), 0
        return 0, 0

    def fast(self, *args, status=0):
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(t.main(['fast', *args]), status, out.getvalue())
        return out.getvalue()


class FastSelection(FastCheckout):
    def check_run(self, expected, development=()):
        self.commands.clear()
        trace = self.write('kova-out/ran')
        dry = self.fast('--dry-run', '-v')
        self.assertFalse(self.commands)
        self.assertFalse(trace.read_text())
        planned = set(re.findall(r'^  step ([\w-]+):', dry, re.M))
        self.assertEqual(planned - set(t.LINTS), {'private-refs', *expected}, dry)
        self.assertEqual('prerequisite bootstrap:' in dry, bool(development))
        receipt = self.fast('--no-cache', '-v')
        self.assertEqual(set(self.commands), planned - {'api'}, receipt)
        self.assertEqual('bootstrap:' in receipt, bool(development))
        for name in development:
            self.assertIn(str(self.dev), self.commands[name], name)
        calls = trace.read_text().splitlines()
        if 'compiler-build' in planned:
            self.assertIn(f'{self.dev} build', calls)
            self.assertEqual(self.commands['compiler-build'][-1], str(self.package / 'compiler/cmd/kova_format'))
        if 'compiler-tests' in planned:
            self.assertIn(f'{self.dev} test', calls)
        if 'cases' in planned:
            self.assertIn('--mode=ordinary', self.commands['cases'])
            self.assertIn('runner: ', receipt)
        if 'api' in planned:
            self.assertIn(f'{self.dev} doc', calls)
        if not development:
            self.assertFalse(calls)
        return dry

    def test_doc_tools_cases_std_and_runtime(self):
        for path, steps, dev in (
            ('guide.md', [], []), ('tools/helper.py', ['py-tools'], []),
            ('tests/cases/programs/example/main.kova', ['selfhost-units', 'cases', 'checked-heap', 'linux-arm64', 'browser-wasm'],
             ['cases', 'checked-heap', 'linux-arm64', 'browser-wasm']),
            ('lib/std/new.kova', ['cases', 'api', 'std-check', 'std-docs', 'std-pack-diff', 'facts-witnesses', 'compiler-check', 'compiler-build',
                                  'compiler-tests'],
             ['cases', 'std-check', 'std-docs', 'std-pack-diff', 'facts-witnesses', 'compiler-check', 'compiler-build', 'compiler-tests']),
            ('lib/runtime/object.c', ['cases', 'runtime-conformance', 'probe-c'], ['cases']),
        ):
            with self.subTest(path=path):
                file = self.write(path, '// edit\n')
                self.check_run(steps, dev)
                if 'cases' in steps:
                    self.assertEqual(self.commands['cases'][:4], [sys.executable, '-B', t.CHECK_RUNNER, str(self.dev)])
                file.unlink()
                if path == 'guide.md':
                    self.git('restore', path)

    def test_explicit_broad_checks_even_without_a_compiler_edit(self):
        self.write('guide.md')
        self.fast('--only', 'command-ratchet')
        ratchet = self.commands['command-ratchet']
        self.assertEqual(ratchet[3:5], [str(self.dev), '--scratch'])
        self.commands.clear()
        self.fast('--only', 'compiler-tests', '--no-cache')
        self.assertEqual(self.commands['compiler-tests'],
                         [str(self.dev), 'test', '--no-cache', str(self.package / 'compiler')])

    def test_compiler_and_filtered_host_cases_run_the_bootstrapped_compiler(self):
        self.write('src/checker/rules_moves.kova')
        self.fast('--filter', '=example', '--no-cache')
        for step in ('compiler-build', 'compiler-tests', 'cases'):
            self.assertIn(str(self.dev), self.commands[step])

    def test_probe_c_missing_inputs_are_visible_and_never_cached(self):
        message = 'not run: probe-c: missing header cache; run python3 tests/probes/compile_c.py --provision'

        def absent(argv, *, stdout, **options):
            stdout.write(message + '\n')
            return 125, 0

        with patch.object(t.Commands, 'call', side_effect=absent):
            self.assertIn(message, self.fast('--only', 'probe-c'))
        self.assertNotIn('saved', self.fast('--only', 'probe-c'))
        self.assertIn('probe-c', self.commands)

    def test_darwin_miss_skips_only_the_cross_link_and_never_saves_a_pass(self):
        self.write('tests/cases/programs/example/tests.txt', 'build --target=macos-arm64\n')
        with patch.object(t.native_assets, 'darwin', side_effect=t.verify_switch.NotRun('no Mac')):
            for _ in range(2):
                out = self.fast('--only', 'cases', '--filter', '=example')
                self.assertIn('not run: cases example: no Mac', out)
                self.assertNotIn('saved', out)
            self.assertEqual(set(self.commands), {'selfhost-units'})
            out = self.fast('--only', 'cases', '--filter', '=example,=deps')
            self.assertIn('not run: cases example: no Mac', out)
            self.assertIn(str(self.dev), self.commands['cases'])
    
    def test_only_selected_siblings_reach_the_probe_install(self):
        self.write('tests/probes/cli-build-outputs/probe.sh', '#!/bin/sh\n# links-macos: why\ntrue\n')
        siblings = []

        def command(argv, **kwargs):
            if 'tests/probes/run.py' in argv:
                self.assertIn(str(self.target), argv)
                fixture = self.target.with_name('kova-threads')
                siblings.append(fixture.read_text() if fixture.exists() else None)
                if fixture.exists():
                    self.assertEqual(t.verify_switch.threaded_digest(self.target), kwargs['env']['KOVA_PROBE_THREADS'])
                names = ['cli-build-outputs'] + (['paired'] if fixture.exists() else [])
                timings = Path(next(a.split('=', 1)[1] for a in argv if a.startswith('--timings=')))
                timings.write_text('probe\tstatus\twall_s\tcpu_s\n' + ''.join(f'{n}\tpassed\t1.000\t0.300\n' for n in names))
                kwargs['stdout'].write(f'native-probes: 1.00 s wall, 1.23 s CPU; timings: {timings}\n'
                                       f'native-probes: {len(names)} passed, 0 failed, 0 skipped\n')
            return self.command(argv, **kwargs)

        with (patch.dict('os.environ', DARWIN_MANIFEST='fixture'),
              patch.object(t.native_assets, 'darwin', return_value=()),
              patch.object(t.verify_switch.build_darwin, 'install', side_effect=lambda root, dest: dest.mkdir()),
              patch.object(t.Commands, 'call', side_effect=command)):
            self.fast('--only', 'probes')
            self.write('tests/probes/paired/probe.sh', '# requires: kova-threads\ntrue\n')
            self.fast('--only', 'probes')
        self.assertEqual(siblings, [None, 'native threads'])

    def test_target_case_rejects_mixed_runtime_ids(self):
        self.write('tests/cases/programs/example/tests.txt', 'build --target=macos-arm64\n')
        self.stale = True
        with (patch.object(t.native_assets, 'darwin', return_value=()),
              patch.object(t.verify_switch.build_darwin, 'install', side_effect=lambda root, dest: dest.mkdir()),
              self.assertRaisesRegex(ValueError, 'inconsistent runtime build identities')):
            self.fast('--only', 'cases', '--filter', '=example')
        self.assertNotIn('cases', self.commands)

    def test_focused_check_runs_only_the_python_runner_on_the_candidate(self):
        receipt = self.fast('--only', 'check', '-v')
        self.assertEqual(list(self.commands), ['check'])
        self.assertEqual(self.commands['check'][:4], [sys.executable, '-B', t.CHECK_RUNNER, str(self.dev)])
        self.assertIn('runner: ' + t.CHECK_RUNNER, receipt)

    def test_compiler_and_mixed_edits(self):
        self.enterContext(patch.dict('os.environ', KOVA_TOOL_LINKER_DIR='/test/linker'))
        package = {'compiler-check', 'compiler-build', 'compiler-tests', 'record-cost', 'facts-witnesses'}
        for path, extra, dev in (
            ('checker/rules_moves.kova', ['mixed-fuzz'], ['mixed-fuzz']),
            ('parser/new.kova', ['mixed-fuzz', 'selfhost'], ['mixed-fuzz']),
            ('mir/allocate.kova', ['core', 'std-pack-diff'], ['core', 'std-pack-diff']),
            ('target/target.kova', ['cases', 'std-pack-diff'], ['cases', 'std-pack-diff']),
            ('native_link.kova', ['core', 'cli-smoke', 'playground', 'std-pack-diff'],
             ['core', 'cli-smoke', 'playground', 'std-pack-diff']),
            ('check_report.kova', ['core', 'cli-smoke', 'mixed-fuzz', 'playground'],
             ['core', 'cli-smoke', 'mixed-fuzz', 'playground']),
        ):
            with self.subTest(path=path):
                file = self.write('src/' + path)
                dry = self.check_run(package.union(extra), ['compiler-check', 'compiler-build', 'compiler-tests', 'facts-witnesses', *dev])
                self.assertIn(str(self.root / 'tools/selfhost/routing.py'), self.commands['compiler-tests'])
                if 'core' in extra:
                    self.assertIn('--own-llvm', self.commands['core'])
                if 'selfhost' in extra:
                    self.assertIn(str(self.package / 'compiler-out/kova_format'), self.commands['selfhost'])
                if path.startswith('target/'):
                    self.assertIn('arm64 code', dry)
                file.unlink()
        (self.root / 'src/parser/expr.kova').unlink()
        (self.root / 'src/add.kova').rename(self.root / 'src/init.kova')
        self.write('tests/cases/programs/example/main.kova')
        dry = self.check_run(package | {'cases', 'check', 'checked-heap', 'linux-arm64', 'browser-wasm', 'mixed-fuzz', 'selfhost',
                                        'selfhost-units', 'playground'},
                             ['compiler-check', 'compiler-build', 'compiler-tests', 'cases', 'check', 'checked-heap', 'linux-arm64', 'browser-wasm',
                              'mixed-fuzz', 'playground'])
        self.assertEqual(self.commands['compiler-tests'][-3:], ['src', 'src/parser', '--no-cache'])
        self.assertIn('package initialization', dry)
        self.assertIn('Git dependencies', dry)
        self.assertIn('=example', dry)


class FastReceipts(unittest.TestCase):
    def test_only_expired_idle_failure_logs_are_removed(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            old = time.time() - 25 * 3600
            with t.fast_scratch(root) as live:
                names = ('failed', 'recent', 'pinned', 'legacy', 'other', 'linked')
                failed, recent, pinned, legacy, unknown, linked = [root / ('kova-fast.' + name) for name in names]
                outside = root / 'kova-fast-other'
                for path in (failed, recent, pinned, legacy, unknown, linked, outside):
                    path.mkdir()
                for path in (failed, recent, pinned, live, legacy, outside):
                    (path / 'receipt.txt').touch()
                (pinned / 'IN-USE').touch()
                (legacy / 'index').touch()  # An older run has written its receipt but isn't finished.
                (linked / 'receipt.txt').symlink_to(outside / 'receipt.txt')
                (failed / 'build').mkdir()
                (failed / 'build/link').symlink_to(outside)
                alias = root / 'kova-fast.alias'
                alias.symlink_to(outside)
                for path in (failed, pinned, live, legacy, unknown, linked, outside, alias):
                    os.utime(path, (old, old), follow_symlinks=False)
                with patch.object(os, 'getuid', return_value=os.getuid() + 1):
                    t.prune_fast_logs(root)
                self.assertTrue(failed.is_dir())
                with t.fast_scratch(root):
                    self.assertFalse(failed.exists())
                    for path in (recent, pinned, live, legacy, unknown, linked, alias):
                        self.assertTrue(path.is_dir(), path)
                    self.assertTrue((outside / 'receipt.txt').is_file())

    def test_cleanup_never_deletes_a_replacement_directory(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / 'kova-fast.old'
            path.mkdir()
            (path / 'receipt.txt').touch()
            os.utime(path, (0, 0))
            lock = t.scratch_lock

            @contextmanager
            def replace_after_lock(candidate):
                with lock(candidate) as fd:
                    candidate.rename(root / 'moved')
                    candidate.mkdir()
                    (candidate / 'receipt.txt').touch()
                    yield fd

            with patch.object(t, 'scratch_lock', replace_after_lock):
                t.prune_fast_logs(root)
            self.assertTrue((path / 'receipt.txt').is_file())
            self.assertTrue((root / 'moved/receipt.txt').is_file())

    def test_routing_uses_the_same_snapshot_as_the_receipt(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            git = init_repo(root)
            doc = root / 'guide.md'
            git('update-index', '--assume-unchanged', 'guide.md')
            doc.write_text('edited\n')
            index = root / '.git/index'
            before = index.read_bytes()
            with (patch.object(t, 'ROOT', root), patch.object(t, 'git', git),
                  patch.object(t, 'run_steps', return_value='PASS 1.0s') as run):
                self.assertEqual(t.main(['fast']), 0)
                self.assertIn('markdown', [step.name for step in run.call_args.args[3]])
                doc.unlink()
                self.assertEqual(t.main(['fast']), 0)
                self.assertEqual(run.call_count, 2)
                self.assertEqual(run.call_args.args[1].paths, ('guide.md',))
            self.assertEqual(index.read_bytes(), before)

    def test_snapshot_uses_worktree_contents_without_modifying_the_index(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp) / 'source'
            root.mkdir()
            scratch = Path(tmp) / 'scratch'
            scratch.mkdir()
            git = partial(t.git, cwd=root)
            git('init', '--quiet')
            (root / '.gitignore').write_text('ignored*\n')
            (root / 'tracked').write_text('original')
            git('add', '-A')
            git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'initial')
            (root / 'tracked').write_text('unstaged')
            (root / 'untracked').write_text('new')
            (root / 'ignored-staged').write_text('staged')
            (root / 'ignored-other').write_text('excluded')
            git('add', '-f', 'ignored-staged')
            index = root / '.git/index'
            before = index.read_bytes()
            with patch.object(t, 'ROOT', root), patch.object(t, 'git', git):
                tree, env = t.worktree_tree(scratch)
                self.assertEqual(git('ls-tree', '--name-only', tree, env=env).splitlines(),
                                 ['.gitignore', 'ignored-staged', 'tracked', 'untracked'])
                self.assertEqual(git('show', f'{tree}:tracked', env=env), 'unstaged')
                (root / 'untracked').write_text('changed')
                self.assertNotEqual(t.worktree_tree(scratch)[0], tree)
                (root / 'untracked').unlink()
                absent = t.worktree_tree(scratch)[0]
                self.assertNotIn('untracked', git('ls-tree', '--name-only', absent, env=env).splitlines())
                self.assertEqual(index.read_bytes(), before)
                for flag in ('--assume-unchanged', '--skip-worktree'):
                    git('update-index', flag, 'tracked')
                    (root / 'tracked').write_text(flag)
                    tree, env = t.worktree_tree(scratch)
                    self.assertEqual(git('show', f'{tree}:tracked', env=env), flag)
                    git('update-index', flag.replace('--', '--no-'), 'tracked')

    def test_linked_checkout_reads_a_receipt_written_by_concurrent_calls(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp, redirect_stdout(io.StringIO()) as out:
            root = Path(tmp) / 'source'
            root.mkdir()
            git = init_repo(root)
            linked = Path(tmp) / 'linked'
            git('worktree', 'add', '--quiet', '--detach', str(linked))
            (root / 'extra').write_text('same')
            (linked / 'extra').write_text('same')
            indexes = [root / '.git/index', Path(git('rev-parse', '--path-format=absolute', '--git-path',
                                                   f'worktrees/{linked.name}/index').strip())]
            before = [p.read_bytes() for p in indexes]
            ready = threading.Barrier(2, timeout=5)

            def passing(*_, **__):
                ready.wait()
                return 'PASS 1.0s'

            with (patch.object(t, 'ROOT', root), patch.object(t, 'git', git),
                  patch.object(t, 'run_steps', side_effect=passing), ThreadPoolExecutor(2) as pool):
                self.assertEqual(list(pool.map(t.main, [['fast'], ['fast']])), [0, 0])
            receipts = list((root / '.git/kova-test/fast').iterdir())
            self.assertEqual([path.read_text() for path in receipts], ['PASS 1.0s\n'])
            with (patch.object(t, 'ROOT', linked), patch.object(t, 'git', partial(t.git, cwd=linked)),
                  patch.object(t, 'run_steps', side_effect=AssertionError('reran checks'))):
                self.assertEqual(t.main(['fast']), 0)
            self.assertIn('saved (same tree, base and selection) · previous: PASS 1.0s', out.getvalue())
            self.assertEqual([p.read_bytes() for p in indexes], before)

    def test_save_only_passes_and_match_tree_base_filter_and_step(self):
        with (TemporaryDirectory(dir='/var/tmp') as tmp, redirect_stdout(io.StringIO()) as out,
              patch.object(t, 'receipt_root', return_value=Path(tmp)),
              patch.object(t, 'worktree_tree', return_value=('tree', None)) as snapshot,
              patch.object(t, 'git', side_effect=lambda _, _separator, base, _head: base),
              patch.object(t, 'changes', return_value=Diff(())),
              patch.object(t, 'run_steps', side_effect=[None, 'PASS 1.0s\nnote: not run: core: why'] + ['PASS 1.0s'] * 5)
              as run):
            args = Namespace(update=False, no_cache=False, compiler_mode=None,
                             base='main', dry_run=False, filter=None, only=None, verbose=False)
            self.assertEqual(t.fast(args), 1)
            scratch = run.call_args.args[5]
            shutil.rmtree(scratch)
            self.assertEqual(t.fast(args), 0)
            self.assertEqual(t.fast(args), 0)
            # A saved pass keeps its notes: what it didn't run.
            self.assertIn('previous: PASS 1.0s\nnote: not run: core: why\n', out.getvalue())
            t.fast(Namespace(**{**vars(args), 'base': 'other'}))
            t.fast(Namespace(**{**vars(args), 'filter': ['hello']}))
            t.fast(Namespace(**{**vars(args), 'only': 'units'}))
            snapshot.return_value = ('another tree', None)
            t.fast(args)
            self.assertEqual(run.call_count, 6)
            t.fast(Namespace(**{**vars(args), 'no_cache': True}))  # cold: whatever the receipt says
            self.assertEqual(run.call_count, 7)


# What a target's own machine runs beside its lane.
EVERY = t.batch.EVERY_MACHINE


class GatePlan(unittest.TestCase):
    def setUp(self):
        # x86-64 Linux with a route to the Mac, wherever the tests run: every lane can run.
        self.enterContext(patch.dict('os.environ', KOVA_REMOTE_HOST='mac'))

    def config(self, **extra):
        return {'base': 'b' * 40, 'lanes': {}, **extra}

    def test_main_tier_without_triggers_runs_the_always_on_lanes(self):
        rows = plan(self.config())
        ran = {lane for lane, (run, _) in rows.items() if run}
        self.assertEqual(ran, {*t.GATE_ALWAYS, 'case-containment', 'case-classes'})

    def test_triggered_lanes_follow_the_routes(self):
        cfg = self.config(lanes=t.gate_lanes(Diff(('lib/runtime/a.c',))))
        rows = plan(cfg)
        for lane in ('sanitized-runtime', 'written-static', 'native-probes'):
            self.assertTrue(rows[lane][0], lane)
        self.assertIn('--filter=static-,', rows['native-probes'][1])
        self.assertEqual(rows['bench'], (False, 'not triggered'))

    def test_full_runs_every_lane_with_full_probes(self):
        cfg = self.config(full=True, lanes=t.gate_lanes(None, full=True), ownership_fuzz=4)
        rows = plan(cfg)
        self.assertEqual({lane for lane, (run, _) in rows.items() if not run}, set())
        self.assertEqual(rows['matrix'], (True, 'every row soundness/gen.py writes, in all required modes; full'))
        self.assertIn('--tier=full', rows['native-probes'][1])
        self.assertIn('4 chunk(s)', rows['ownership-fuzz'][1])

    def test_empty_or_unknown_range_runs_every_main_route(self):
        for paths in ((), ('unknown-input',)):
            cfg = configure('main', None, Diff(paths), Path('/missing.jsonl'))
            self.assertEqual(set(cfg['lanes']), set(t.GATE_TRIGGERED))
            self.assertTrue(cfg['tls_suites'])
            self.assertEqual(cfg['python'], t.python_suites(Diff(()), full=True))
            rows = plan(cfg)
            for lane in ('checking-heap', 'sanitized-runtime'):
                self.assertTrue(rows[lane][0])
                self.assertIn('every executable case', rows[lane][1])

    def test_shards_cover_the_routed_plan_and_partition_each_mode(self):
        self.enterContext(patch.dict(os.environ, KOVA_REMOTE_HOST=''))
        self.enterContext(patch.multiple(target_cases(), host_target=lambda: 'linux-x86_64', IN_PLACE_LANE=None))
        for full, lanes in ((False, {}), (False, {key: ['changed'] for key in t.GATE_TRIGGERED}),
                            (True, t.gate_lanes(None, full=True))):
            cfg = self.config(full=full, lanes=lanes, compiler='development')
            def selected(options):
                return {name for name, (run, _) in plan(options).items() if run}
            for options in (cfg, dict(cfg, shard='package')):
                run, reason = plan(options)['compiler-package']
                self.assertTrue(run)
                self.assertIn('candidate facts census', reason)
            parts = [selected(dict(cfg, shard=shard)) for shard in t.batch.SHARDS]
            if full:
                self.assertEqual(selected(cfg), set(t.batch.ORDER) - set(target_cases().REMOTE_LANES))
            self.assertEqual(set.union(*parts), selected(cfg))
            for part in parts:
                for lane in part:
                    self.assertLessEqual(t.batch.needs(lane), part)
            for lane in selected(cfg):
                repeated = lane in (*t.batch.CASE_LANES, 'case-classes', 'case-containment', 'build-pairs')
                expected = len(t.batch.CASE_SHARDS) if repeated else 1
                if full and lane == 'case-containment':
                    expected += 1  # probes
                self.assertEqual(sum(lane in part for part in parts), expected, lane)
        for size in (0, 1, 21):
            names = {f'case-{i}' for i in range(size)}
            self.assertCountEqual([name for shard in t.batch.CASE_SHARDS for name in t.batch.case_slice(names, shard)], names)

    def test_build_pairs_partitions_whole_commands(self):
        parts = [t.batch.pair_commands(t.ROOT, shard) for shard in t.batch.CASE_SHARDS]
        self.assertCountEqual([command for part in parts for command in part], t.batch.pair_commands(t.ROOT, None))
        for part in parts:
            self.assertTrue(part)
            self.assertLessEqual(len({'reuse-pairs', 'reuse-varied'} & {cmd[0] for cmd in part}), 1)

    def test_only_selects_the_lane_and_its_prerequisites(self):
        for tier, only, wanted in (
                ('main', 'check-docs', {'check-docs'}),
                ('full', 'std-pack', {'std-pack'}),
                ('full', 'std-pack-diff', {'std-pack-diff'}),
                ('main', 'checking-heap', {'case-containment', 'checking-heap'}),
                ('main', 'native-probes', {'native-probes'}),
                ('full', 'build-pairs', {'build-pairs'}),
                ('full', 'sanitized-runtime', {'case-containment', 'sanitized-runtime'}),
                ('full', 'release-compile', {'case-containment', 'release-compile'}),
                ('full', 'facts-matrix', {'facts-matrix'})):
            cfg = configure(tier, only, Diff(()), Path('/missing.jsonl'))
            rows = plan(cfg)
            self.assertEqual({lane for lane, (run, _) in rows.items() if run}, wanted)

    def test_a_runtime_change_adds_its_routed_cases_to_the_modes_it_leaves_to_main(self):
        cfg = configure('main', None, Diff(('lib/runtime/io.c',)), Path('/missing.jsonl'))
        rows = plan(cfg)
        for lane in ('checking-heap', 'sanitized-runtime'):
            self.assertTrue(rows[lane][0], lane)
            self.assertIn(', '.join(sorted(t.C_ABI)), rows[lane][1])
        self.assertEqual(cfg['heap_filter'][-3:], sorted(t.C_ABI))
        self.assertEqual(cfg['sanitized_filter'][-3:], sorted(t.C_ABI))
        self.assertNotIn('cabi', configure('main', None, Diff(('src/opt/a.kova',)), Path('/missing.jsonl'))['heap_filter'])
        # full runs them whatever changed: its lanes don't wait for a runtime change in their range.
        cfg = configure('full', None, Diff(('src/opt/a.kova',)), Path('/missing.jsonl'))
        self.assertEqual(cfg['heap_filter'][-3:], sorted(t.C_ABI))
        self.assertIn('every executable case', plan(cfg)['sanitized-runtime'][1])

    def test_python_tests_add_the_routed_bench_suite(self):
        bench = Diff(('bench/bench.py',))
        rows = plan(self.config(python=t.python_suites(bench)))
        self.assertEqual(rows['python-tests'],
                         (True, 'gate/ and tools/ Python unit tests, private references in every file, every lint, probe C hosts; '
                                'bench: bench (bench/bench.py)'))
        tools = Diff(('tools/difftest.py',))
        rows = plan(self.config(python=t.python_suites(tools)))
        self.assertEqual(rows['python-tests'],
                         (True, 'gate/ and tools/ Python unit tests, private references in every file, every lint, probe C hosts'))

    def print_plan(self, verbose, *, full=False, slots=12):
        diff = Diff(('src/opt/a.kova',))
        cfg = self.config(base='b' * 40, full=full, lanes=t.gate_lanes(diff, full=full))
        out = io.StringIO()
        with redirect_stdout(out), patch('batch.host_slots', return_value=slots):
            print_plan(cfg, diff, sha='c' * 40, verbose=verbose)
        return out.getvalue().splitlines()

    def test_dry_run_lists_the_lanes_it_runs_and_one_line_of_skips(self):
        lines = self.print_plan(False)
        self.assertEqual(lines[0], 'main (dry run)  bbbbbbbbbbbb→cccccccccccc '
                                   '(1 file: code generation or std, compiler package, compiler implementation, '
                                   'lowering, optimiser or native, generated code)')
        self.assertEqual([line.split()[1] for line in lines[1:-1]],
                         ['python-tests', 'kova-check', 'case-containment', 'case-classes', 'value-fuzz', 'core',
                          'native-probes', 'cases', 'cases-diagnostics', 'checking-heap', 'linux-arm64', 'macos-arm64',
                          'browser-wasm', 'difftest', 'source-fuzz', 'check-docs', 'c-table-parity'])
        self.assertTrue(all(line.startswith('  run  ') for line in lines[1:-1]))
        self.assertEqual(lines[-1], '  skip: matrix, ownership-fuzz, mixed-fuzz, facts-matrix, release-compile, facts-probes, facts, '
                                    'sanitized-runtime, written-static, core-acceptance, core-lox, hand-probes, '
                                    'tls-suites, native-accept, linux-arm64-16k, wasm-gap, bench, facts-value, '
                                    'runtime-conformance, build-pairs, lsp, std-pack, std-pack-diff')

    def test_dry_run_selects_hand_probes_and_wasm_gap_only_in_full(self):
        for full in (False, True):
            plan = self.print_plan(False, full=full)
            for lane in ('hand-probes', 'wasm-gap'):
                self.assertEqual(any(line.startswith(f'  run   {lane} ') for line in plan), full)

    def test_without_a_route_to_the_mac_the_target_lanes_are_not_run_here(self):
        self.enterContext(patch.dict('os.environ', KOVA_REMOTE_HOST=''))
        self.enterContext(patch.object(target_cases(), 'IN_PLACE_LANE', None))
        cfg = configure('full', None, Diff(()), Path('/missing.jsonl'))
        rows = plan(cfg)
        route = 'not run here: no route to the Mac (KOVA_REMOTE_HOST unset), and this is no '
        self.assertEqual(rows['linux-arm64'], (False, route + 'linux-arm64 machine with 4 KiB pages'))
        self.assertEqual(rows['linux-arm64-16k'], (False, route + 'linux-arm64 machine with 16 KiB pages'))
        self.assertEqual(rows['macos-arm64'], (False, route + 'macos-arm64 machine'))
        self.assertEqual({lane for lane, (run, _) in rows.items() if not run},
                         {'linux-arm64', 'linux-arm64-16k', 'macos-arm64'})
        # A lane --only leaves out keeps its reason.
        cfg = configure('main', 'cases', Diff(()), Path('/missing.jsonl'))
        self.assertEqual(plan(cfg)['macos-arm64'], (False, '--only cases'))

    def test_slots_come_from_the_machine(self):
        with patch('batch.os.sched_getaffinity', return_value=set(range(12))):
            self.assertEqual(host_slots(), 12)
        # macOS has no sched_getaffinity.
        with patch('batch.os', SimpleNamespace(cpu_count=lambda: 3)):
            self.assertEqual(host_slots(), 3)

    def test_a_target_s_own_machine_runs_its_lane_in_place_as_the_whole_tier_s(self):
        self.enterContext(patch.dict('os.environ', KOVA_REMOTE_HOST=''))
        self.enterContext(patch.object(target_cases(), 'IN_PLACE_LANE', 'macos-arm64'))
        self.enterContext(patch.object(target_cases(), 'host_target', lambda: 'macos-arm64'))
        cfg = configure('full', 'macos-arm64', Diff(()), Path('/missing.jsonl'))
        self.assertTrue(cfg['tls_suites'])
        rows = plan(cfg)
        # Its lane, and what every machine runs of its own.
        self.assertEqual({lane for lane, (run, _) in rows.items() if run},
                         {'macos-arm64', *EVERY})
        self.assertIsNone(batch_not_here('runtime-conformance'))
        self.assertRegex(rows['macos-arm64'][1], r'^the ordinary pass of every case on this machine, .*the TLS suites '
                                                 r'that run on macOS$')
        for lane in EVERY:
            with self.subTest(lane):
                only = configure('full', lane, Diff(()), Path('/missing.jsonl'))
                self.assertEqual({name for name, (run, _) in plan(only).items() if run}, {lane})
        # main: a sample of the cases, which REPORT.md's head says.
        main = configure('main', 'macos-arm64', Diff(()), Path('/missing.jsonl'))
        rows = plan(main)
        self.assertFalse(any(run for lane, (run, _) in rows.items() if lane.startswith('std-')))
        self.assertRegex(rows['macos-arm64'][1],
                         r'^the ordinary pass of a sample of the cases \(3 runnable cases a subject')
        self.assertEqual(sample_lines(main, ['macos-arm64', 'runtime-conformance'])[0], '')
        self.assertIn('Sample: `macos-arm64` ran each pass over a sample', sample_lines(main, ['macos-arm64'])[1])
        self.assertEqual(sample_lines(main, ['runtime-conformance']), [])
        self.assertEqual(sample_lines(cfg, ['macos-arm64']), [])
        self.assertEqual(batch_not_here('cases'), 'not run here: it needs x86-64 Linux, not macos-arm64')
        self.assertEqual(rows['linux-arm64'], (False, '--only macos-arm64'))
        # Elsewhere, --only the lane runs it without the suites, as before.
        self.enterContext(patch.object(target_cases(), 'IN_PLACE_LANE', None))
        self.assertFalse(configure('full', 'macos-arm64', Diff(()), Path('/missing.jsonl'))['tls_suites'])

    def test_verbose_dry_run_prints_every_stage_and_skip_reason(self):
        lines = self.print_plan(True)
        self.assertTrue(lines[0].startswith('main (dry run)  bbbbbbbbbbbb'))
        self.assertIn('  src/opt/a.kova', lines)
        self.assertIn('Stage 0 (a red stops the run):', lines)
        self.assertTrue(any(line.startswith('  run   checking-heap       ') and
                            line.endswith(' · after case-containment') for line in lines), lines)
        self.assertFalse(any('threaded-fixture' in line for line in lines))
        self.assertIn('  skip  matrix              not triggered', lines)


class GateSummary(unittest.TestCase):
    def test_bootstrap_build_and_comparison_failures_have_a_red_lane(self):
        from workflow import red_lanes

        def candidate(root, out, build, deps, compiler_mode, pin, *, fast):
            return build(Path('driver'), 'dev', {}), 'builder', {}, {}

        def install(root, prefix, *_):
            if broken == 'setup':
                raise subprocess.CalledProcessError(code, ['install'])
            target = prefix / 'bin/kova-runtime/x86_64-linux-musl'
            target.mkdir(parents=True)
            for name in t.verify_switch.STD_ASSETS:
                (target.parent / name).write_bytes(b'asset')
            (target / 'runtime-dev.idx').write_bytes(b'KOVARIX\x03' + bytes(32))

        def run(cwd, *args, **kwargs):
            step = args[0]
            if 'build' in args:
                product = Path(args[-2].removeprefix('--out-dir='))
                step = product.parent.name
                if broken != 'missing':
                    (product / 'kova').write_bytes(b'' if broken == 'empty' else b'compiler')
            elif '--internal-finish-compiler' in args:
                step = 'finish'
                args[-1].write_bytes(args[-3].read_bytes())
            if step == broken:
                raise subprocess.CalledProcessError(code, args)

        diff = Diff(('cmd/kova/main.kova',))
        config = configure('main', None, diff, Path('/missing.jsonl')) | {
            'compiler': 'development', 'builder': {'archive': 'digest'}, 'shard': 'bootstrap'}
        for broken, code, red in [('self', 73, True), ('dev', -signal.SIGSEGV, True), ('missing', 0, True),
                                  ('empty', 0, True), ('rebuild', 128 + signal.SIGABRT, True),
                                  ('diff', 1, True), ('cmp', 1, True), ('self', 127, False),
                                  ('reader', 0, True), ('finish', 1, True),
                                  ('cmp', 2, False), ('setup', 1, False), ('dev', -signal.SIGKILL, False),
                                  ('rebuild', -signal.SIGTERM, False), ('self', 130, False)]:
            with (self.subTest(broken=broken, code=code), TemporaryDirectory() as tmp,
                  patch('batch.ROOT', root := Path(tmp)), patch('batch.verify_switch.run', run),
                  patch('batch.verify_switch.seed_build.candidate', candidate),
                  patch('batch.verify_switch.native_assets.install', install),
                  patch.dict('os.environ', KOVA_SELFHOST_CHECKER='', RUNNER_TEMP=tmp),
                  redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO())):
                (root / 'kova.toml').write_text('name = "compiler"')
                for name in ('lib/std/main.kova', 'lib/runtime/object.c', 'docs/guide.md'):
                    path = root / name
                    path.parent.mkdir(parents=True)
                    path.write_text('source')
                if broken != 'reader':
                    (root / 'vendor').symlink_to(t.ROOT / 'vendor')
                status = execute(root, config, diff, 'c' * 40)
                verdicts = json.loads((root / 'verdicts.json').read_text())
                self.assertEqual(status, 'FAIL' if red else 'incomplete', (root / 'REPORT.md').read_text())
                self.assertEqual(red_lanes(verdicts), ['bootstrap'] if red else [])
                if broken == 'reader':
                    self.assertIn('wrong SHA-256', (root / 'REPORT.md').read_text())
                elif red:
                    self.assertIn('### bootstrap: FAIL', (root / 'REPORT.md').read_text())
                    self.assertTrue((root / verdicts['receipts'] / 'bootstrap/dev.log').is_file())

    def finish(self, failures):
        """batch.py's stdout for a gate whose `cases` lane ends with `failures`."""
        def gate(g):
            for lane, wall, cpu in (('cases', 12.4, 30.0), ('difftest', 40.2, 41.0)):
                g.start(lane)
                g.receipts[lane] = [Step(lane, 'run', 0, wall, cpu, [])]
                g.compilers[lane] = ['compiler: candidate kova']
                g.finish(lane, failures if lane == 'cases' else ())
            g.skip('bench', 'not triggered')
            if failures:
                g.skip('macos-arm64', 'not run here: no route to the Mac')

        out = io.StringIO()
        with (TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp,
              patch('batch.git', side_effect=['c' * 40, '']),
              patch.object(Gate, 'preflight'), patch('batch.batch', side_effect=gate), redirect_stdout(out)):
            diff = Diff(('tests/cases/programs/hello/runs.txt',))
            status = execute(Path(tmp), configure('main', 'cases', diff, Path('/missing.jsonl')), diff, 'c' * 40)
            report = (Path(tmp) / 'REPORT.md').read_text()
        return status, out.getvalue().replace(tmp, 'OUT'), report

    def test_a_pass_is_four_lines_and_the_report_keeps_everything(self):
        status, text, report = self.finish(())
        self.assertEqual((status, text.splitlines()), ('pass', [
            'main  bbbbbbbbbbbb→cccccccccccc (1 file: case) · only cases',
            'PASS 0s wall · 71s CPU · 2 passed, 1 skipped',
            '  difftest 40s · cases 12s',
            'report: OUT/REPORT.md']))
        self.assertIn('| cases | pass (candidate) | — | — | 12.40 | 30.00 | — |', report)
        self.assertIn('### bench: skip', report)

    def test_a_fail_names_the_red_lanes(self):
        status, text, _ = self.finish(['red'])
        self.assertEqual((status, text.splitlines()[1:]), ('FAIL', [
            'FAIL 0s wall · 71s CPU · 1 failed (cases), 1 passed, 2 skipped (1 not run here: macos-arm64)',
            'report: OUT/REPORT.md']))


class Dispatch(unittest.TestCase):
    def gate(self, tmp):
        return Gate(Path(tmp), {}, 'commit')

    def test_a_lane_starts_once_what_it_needs_passed_and_the_rest_side_by_side(self):
        # Four with no needs at once; core only after both it names.
        together = threading.Barrier(4, timeout=5)
        order = []

        def job(lane, meet=False):
            def run():
                if meet:
                    together.wait()
                order.append(lane)
                return True
            return run

        jobs = {lane: job(lane, meet=True) for lane in ('compiler-package', 'python-tests', 'case-containment', 'case-classes')}
        jobs |= {lane: job(lane) for lane in ('kova-check', 'core')}
        needs = {lane: set() for lane in jobs} | {'kova-check': {'compiler-package'},
                                                 'core': {'case-containment', 'case-classes'}}
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            dispatch(self.gate(tmp), jobs, needs, {})
        for lane, wanted in needs.items():
            self.assertTrue(all(order.index(n) < order.index(lane) for n in wanted), (lane, order))
        self.assertEqual(sorted(order), sorted(jobs))

    def test_a_red_stage0_stops_the_running_lanes_and_starts_nothing_else(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = self.gate(tmp)
            started = threading.Event()

            def containment():
                g.start('case-containment')
                started.set()
                while not g.stopping:
                    time.sleep(0.01)
                g.finish('case-containment', ['exit 143'])
                return False

            def package():
                started.wait(5)
                g.start('compiler-package')
                g.finish('compiler-package', ['red'])
                return False

            jobs = {'case-containment': containment, 'compiler-package': package, 'python-tests': lambda: True,
                    'kova-check': lambda: self.fail('checked after a red package'),
                    'core': lambda: self.fail('dispatched after a red Stage 0')}
            needs = {lane: set() for lane in jobs} | {'kova-check': {'compiler-package'}, 'core': {'case-containment'}}
            stops = dict.fromkeys(STAGES[0][1], 'Stage 0 is red') | {'case-containment': 'containment failed'}
            with self.assertRaisesRegex(ValueError, 'Stage 0 is red'):
                dispatch(g, jobs, needs, stops)
            self.assertEqual(g.verdicts['case-containment'], ('incomplete', ['stopped: Stage 0 is red']))
            self.assertEqual(g.verdicts['compiler-package'], ('FAIL', ['red']))
            self.assertNotIn('kova-check', g.verdicts)
            self.assertFalse(g.failed('case-containment'))

    def test_a_retried_red_lane_is_reported_as_a_failure(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = self.gate(tmp)

            def retry():
                g.start('difftest')
                g.finish('difftest', ['red'])
                g.stop_retry('difftest')

            with self.assertRaises(RetryFailed):
                dispatch(g, {'retry': retry, 'core': lambda: self.fail('dispatched before the retry passed')},
                         {'retry': set(), 'core': {'retry'}}, {})
            self.assertEqual(g.state(RetryFailed()), 'FAIL')

    def test_slots_admit_the_lowest_rank_first_and_never_more_than_their_count(self):
        slots, order, inside = Slots(2), [], []
        hold = threading.Event()

        def take(rank, name):
            with slots.hold(rank):
                inside.append(name)
                assert len(inside) <= 2
                order.append(name)
                hold.wait(5)
                inside.remove(name)

        first = [threading.Thread(target=take, args=(0, name)) for name in ('a', 'b')]
        for thread in first:
            thread.start()
        while len(order) < 2:
            time.sleep(0.01)
        later = [threading.Thread(target=take, args=(rank, name)) for rank, name in ((9, 'late'), (1, 'early'))]
        for thread in later:
            thread.start()
            while len(slots.queue) < len(later[:later.index(thread) + 1]):
                time.sleep(0.01)
        hold.set()
        for thread in first + later:
            thread.join(5)
        self.assertEqual(order[2:], ['early', 'late'])

    def test_report_shows_each_lane_s_span_and_the_critical_path(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = Gate(Path(tmp), {'base': 'b' * 40, 'slowest': 1}, 'commit')
            for lane, start, end in (('case-containment', 0, 337), ('case-classes', 0, 300),
                                     ('difftest', 340, 350), ('core', 341, 700)):
                g.start(lane)
                g.receipts[lane] = [Step(lane, 'run', 0, end - start, 1.0, [], start, end, 2048)]
                g.finish(lane)
            g.needs = {'core': {'case-containment', 'case-classes'}, 'difftest': {'case-containment'}}
            g.report(elapsed=700)
            report = (Path(tmp) / 'REPORT.md').read_text()
            saved = json.loads((Path(tmp) / 'verdicts.json').read_text())
        self.assertIn('| core | pass | 341 | 700 | 359.00 | 1.00 | 2 |', report)
        self.assertIn('Critical path (each lane after the lane it needed that ended last): '
                      'case-containment 0–337 s → core 341–700 s.', report)
        self.assertEqual(saved['critical_path'], ['case-containment', 'core'])
        self.assertEqual(saved['timeline']['difftest'], [340, 350])

    def test_interrupt_cancels_an_active_command(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            gate = Gate(Path(tmp), {}, 'sha')
            gate.start('check-docs')

            def wait(timeout=None):
                gate.interrupted = signal.SIGTERM
                if timeout is not None and not kill.called:
                    raise subprocess.TimeoutExpired('check', timeout)
                return -signal.SIGTERM

            with (patch('batch.subprocess.Popen') as popen, patch('batch.kill_tree') as kill):
                proc = popen.return_value
                proc.wait.side_effect = wait
                with self.assertRaisesRegex(ValueError, 'interrupted by SIGTERM'):
                    gate.run('check-docs', 'run', ['check'])
                kill.assert_called_once_with(proc.pid)
                self.assertEqual(gate.state(), 'incomplete')
                self.assertFalse(gate.children)

    def test_a_command_runs_in_a_delegated_scope_never_heavy_sh(self):
        # On every machine, a shared host too: a run's commands don't queue.
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            scope = Path(tmp) / 'scope'
            scope.write_text('#!/bin/sh\nshift\nexec "$@"\n')
            scope.chmod(0o755)
            with patch.object(target_cases(), 'DELEGATED', [str(scope), '--delegated']):
                g = self.gate(tmp)
                for kind in ('cases', 'build', 'test'):
                    step = g.run(kind, 'run', ['true'], kind=kind)
                    command = (g.artifacts / kind / 'run.log').read_text().split()
                    self.assertEqual((step.rc, command[4:7]), (0, [str(scope), '--delegated', '/usr/bin/time']))

    def test_a_waiting_lane_ends_when_the_run_is_interrupted(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = self.gate(tmp)
            release = threading.Event()

            def build():
                g.interrupted = signal.SIGTERM
                release.wait(5)  # still running: what waits for it must not wait for it to end
                return True

            ended = threading.Event()
            thread = threading.Thread(target=lambda: (dispatch(g, {'kova-check': build, 'core': lambda: self.fail(
                'started after an interrupt')}, {'kova-check': set(), 'core': {'kova-check'}}, {}), ended.set()))
            thread.start()
            # Slots end their waits too: an interrupted run admits nothing.
            with self.assertRaisesRegex(ValueError, 'interrupted by SIGTERM'):
                with Slots(0).hold(0, g.check_interrupt):
                    pass
            release.set()
            thread.join(10)
            self.assertTrue(ended.is_set())

    def test_stop_ends_a_running_command_tree(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            scope = Path(tmp) / 'scope'
            scope.write_text('#!/bin/sh\nexec "$@"\n')
            scope.chmod(0o755)
            with patch.object(target_cases(), 'DELEGATED', [str(scope)]):
                g = self.gate(tmp)
                g.start('slow')
                timer = threading.Timer(0.3, g.stop, args=('test',))
                timer.start()
                started = time.monotonic()
                # `timeout` runs its command in a process group of its own.
                step = g.run('slow', 'run', ['timeout', '30s', 'sleep', '30'])
                timer.join()
            self.assertNotEqual(step.rc, 0)
            self.assertLess(time.monotonic() - started, 10)
            with self.assertRaisesRegex(ValueError, 'stopped: test'):
                g.run('slow', 'again', ['true'])


class PythonTests(unittest.TestCase):
    def folders(self, python, *, probe_rc=0):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = Gate(Path(tmp), {'python': python}, 'commit')
            ok = Step('python-tests', 'x', 0, 1, 1, ['Ran 3 tests in 0.1s', 'OK'])
            def answer(lane, label, *args, **kwargs):
                return Step(lane, label, probe_rc, 1, 1, []) if label == 'probe-c' else ok

            with patch.object(g, 'run', side_effect=answer) as run, redirect_stdout(io.StringIO()):
                self.assertEqual(python_tests(g), probe_rc == 0)
        return [(call.args[1], call.kwargs['cwd'].relative_to(t.ROOT).as_posix()) for call in run.call_args_list]

    def test_hosted_probe_c_cannot_decline_missing_inputs(self):
        self.folders({}, probe_rc=125)

    def test_runs_the_gate_suites_and_the_routed_ones(self):
        always = [('gate', 'tools/gate'), ('tools', 'tools')]
        # The private references and every lint, over the whole tree.
        tree = [('private-refs', '.'), *((name, '.') for name in t.LINTS), ('probe-c', '.')]
        self.assertEqual(self.folders({}), [*always, *tree])
        self.assertEqual(self.folders(t.python_suites(Diff(('tools/test.py',)))), [*always, *tree])
        self.assertEqual(self.folders(t.python_suites(Diff(('bench/bench.py',)))),
                         [*always, ('bench', 'bench'), *tree])

    def test_the_whole_tree_lints_take_every_file_a_lint_of_files_reads(self):
        lints = t.whole_lints()
        self.assertEqual(list(lints), list(t.LINTS))
        markdown = lints['markdown'][lints['markdown'].index('--check') + 1:]
        self.assertIn('tools/gate/README.md', markdown)
        self.assertEqual(lints['runtime-layout'], [sys.executable, '-B', str(t.ROOT / 'tools/runtime_layout.py')])


class TargetLane(unittest.TestCase):
    def verdict(self, rc, summary, lane='linux-arm64', tls=False, sample=False, binaries=('kova', 'kova-threads')):
        summary = summary + [f'compiler: target {binary} sha256={93:064x} version=kova' for binary in binaries]
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            g = Gate(Path(tmp), {}, 'commit')
            with patch.object(target_cases(), 'IN_PLACE_LANE', None), redirect_stdout(io.StringIO()), \
                    patch.object(g, 'run', return_value=Step(lane, 'run', rc, 1, 1, self.shown(summary))) as run:
                target_lane(g, lane, tls, sample)
            self.assertEqual(run.call_args.args[2][2:5], [t.ROOT / 'tools/target_cases.py', 'remote', lane])
            self.assertEqual('--tls' in run.call_args.args[2], tls and lane == 'macos-arm64')
            self.assertEqual('--sample' in run.call_args.args[2], sample)
            # The Mac's queue: ahead of other runs, and the cap covers the wait.
            self.assertIn('--first', run.call_args.args[2])
            self.assertEqual(run.call_args.kwargs['cap'], '1h')
            self.assertEqual(run.call_args.kwargs.get('cpus', 1), 1)
            verdict = g.verdicts[lane]
            # In place on the lane's own machine, a hosted job's hours.
            g = Gate(Path(tmp), {}, 'commit')
            g.identities[g.candidate], g.threaded = (f'{1:064x}', ''), f'{2:064x}'
            with patch.object(target_cases(), 'IN_PLACE_LANE', lane), redirect_stdout(io.StringIO()), \
                    patch.object(g, 'run', return_value=Step(lane, 'run', rc, 1, 1, self.shown(summary))) as run:
                target_lane(g, lane, tls, sample)
            self.assertEqual(run.call_args.kwargs['cap'], '5h')
            self.assertEqual(run.call_args.kwargs['cpus'], 3)
            return verdict

    @staticmethod
    def shown(lines):
        """The lines of a log that a lane's verdict sees: one that verdicts.SUMMARY leaves out never reaches it."""
        return [line for line in lines if verdicts.SUMMARY.match(line)]

    def test_full_gives_the_lane_the_seeds_of_its_own_run(self):
        for config, flags in (({'full': True, 'fresh_start': 7_000_000}, ['--fresh=7000000']), ({'fresh_start': None}, [])):
            with self.subTest(config=config), TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
                g = Gate(Path(tmp), config, 'commit')
                with patch.object(target_cases(), 'IN_PLACE_LANE', None), redirect_stdout(io.StringIO()), \
                        patch.object(g, 'run', return_value=Step('linux-arm64', 'run', 1, 1, 1, [])) as run:
                    target_lane(g, 'linux-arm64')
                self.assertEqual([word for word in map(str, run.call_args.args[2]) if word.startswith('--fresh')], flags)

    def test_a_hosted_lane_needs_the_staged_pair_on_its_own_receipts(self):
        lane = 'linux-arm64'
        summary = ['target host: runner, Linux 7.0 aarch64, 4096-byte pages',
                   f'target cases: {lane}: 2 passed, 0 declined, 0 excepted, 0 failed, 0 not run',
                   f'target probes: {lane}: 150 passed, 0 failed (0 known), 9 skipped', self.difftest,
                   f'target pairs: {lane}: passed']
        pair = [f'compiler: candidate kova sha256={1:064x} version=kova',
                f'compiler: candidate-threaded kova-threads sha256={2:064x} version=kova']
        for lines, verdict in [(pair, 'pass'), (pair[:1], 'FAIL'), ([pair[0].replace('1 ', '3 '), pair[1]], 'FAIL'),
                               ([line.replace('candidate', 'target') for line in pair], 'FAIL')]:
            with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
                g = Gate(Path(tmp), {}, 'commit')
                g.identities[g.candidate] = f'{1:064x}', ''
                g.threaded = f'{2:064x}'
                g.compilers[lane] = [pair[0] + ' source=commit']
                with patch.object(target_cases(), 'IN_PLACE_LANE', lane), redirect_stdout(io.StringIO()), \
                        patch.object(g, 'run', return_value=Step(lane, 'run', 0, 1, 1, self.shown(summary + lines))) as run:
                    target_lane(g, lane)
                self.assertEqual(run.call_args.args[2][-2:], ['--kova', g.candidate])
                self.assertEqual(g.verdicts[lane][0], verdict, lines)
                self.assertTrue(g.used_candidate(lane))

    difftest = 'difftest: 128 seeds (0..127), fast native = optimised native = recorded results; '\
               '64 memory programs from seed 0, fast native = optimised native; 0 mismatches'

    def test_passes_on_the_vm_verdict_and_skips_an_unreachable_mac(self):
        host = 'target host: lima-kova-arm64, Linux 7.3.8 aarch64, 4096-byte pages'
        cases = 'target cases: linux-arm64: 2 passed, 139 declined, 1 excepted, 0 failed, 1384 not run'
        probes = ('target probes: linux-arm64: 150 passed, 0 failed (0 known), 9 skipped by the table, '
                  '0 skipped for a missing tool; paired-c-abi: passed')
        difftest, pairs = self.difftest, 'target pairs: linux-arm64: passed'
        self.assertEqual(self.verdict(0, [host, cases, probes, difftest])[0], 'FAIL')  # no build pairs
        self.assertEqual(self.verdict(0, [host, cases, probes, difftest, pairs]), ('pass', []))
        self.assertEqual(self.verdict(0, [host, cases, probes, difftest, pairs], binaries=('kova',))[0], 'FAIL')
        self.assertEqual(self.verdict(0, [host, cases, probes, difftest, pairs], tls=True), ('pass', []))  # none in the VM
        self.assertEqual(self.verdict(1, [host, cases, probes, difftest, pairs])[0], 'FAIL')
        self.assertEqual(self.verdict(0, [cases, probes, difftest, pairs])[0], 'FAIL')  # no host: not the VM's verdict
        self.assertEqual(self.verdict(0, [host, cases, difftest, pairs])[0], 'FAIL')  # the probes didn't run
        self.assertEqual(self.verdict(0, [host, cases, probes])[0], 'FAIL')  # nor difftest
        not_run = 'target cases: linux-arm64: not run (the Mac or its VM is out of reach; see remote_run above)'
        self.assertEqual(self.verdict(75, [not_run]), ('skip', [not_run]))
        with patch('batch.REMOTE_REQUIRED', {'linux-arm64'}):
            self.assertEqual(self.verdict(75, [not_run])[0], 'FAIL')

    def test_the_mac_lane_needs_every_pass_its_units_and_suites_and_fails_unreachable(self):
        lines = ['target host: mac, Darwin 27.2.0 arm64, 16384-byte pages',
                 'target cases: macos-arm64: 1400 passed, 3 declined, 2 excepted, 0 failed, 90 not run',
                 'target probes: macos-arm64: 40 passed, 1 failed (1 known), 60 skipped by the table, '
                 '0 skipped for a missing tool; paired-c-abi: passed', self.difftest,
                 'target units: macos-arm64: passed']
        self.assertEqual(self.verdict(0, lines, 'macos-arm64')[0], 'FAIL')  # no written pass
        lines.insert(2, 'target cases: macos-arm64-written: 900 passed, 3 declined, '
                        '1 excepted, 0 failed, 600 not run')
        self.assertEqual(self.verdict(0, lines, 'macos-arm64')[0], 'FAIL')  # no checking-heap pass
        lines.insert(3, 'target cases: macos-arm64-checked-heap: 660 passed, 0 declined, '
                        '0 excepted, 0 failed, 890 not run')
        self.assertEqual(self.verdict(0, lines[:-1], 'macos-arm64')[0], 'FAIL')  # no units
        self.assertEqual(self.verdict(0, lines, 'macos-arm64'), ('pass', []))
        self.assertEqual(self.verdict(0, lines, 'macos-arm64', tls=True)[0], 'FAIL')  # no suites
        suites = ['wycheproof: 10 tests in 2 files, 0 failed, 0 skipped, 0 acceptable listed, 0 rejected before a call',
                  'x509_diff: 5 certificates, 0 differences, as x509.expected',
                  'limbo: 9 cases, 9 passed, 0 listed; 0 where x509::verify disagrees with both Go and OpenSSL',
                  'openssl: 30 cases as openssl.expected',
                  'bogo: 9 tests: 9 passed, 0 disabled, 0 unimplemented (exit 89), 0 failed, as bogo.expected',
                  *(f'fuzz: {t}: 12 cases from seed 7, passed, 3 CPU-s' for t in ('parse', 'pem', 'verify', 'client')),
                  'target tls-suites: macos-arm64: 6 passed, 0 failed']
        self.assertEqual(self.verdict(0, lines + suites, 'macos-arm64', tls=True), ('pass', []))
        self.assertEqual(self.verdict(0, lines + suites[:6] + suites[7:], 'macos-arm64', tls=True)[0], 'FAIL')  # no pem
        not_run = 'target cases: macos-arm64: not run (the Mac or its VM is out of reach; see remote_run above)'
        self.assertEqual(self.verdict(75, [not_run], 'macos-arm64')[0], 'FAIL')
        # A sampled run: each pass's line says it ran a sample, or the lane fails.
        self.assertEqual(self.verdict(0, lines, 'macos-arm64', sample=True)[0], 'FAIL')
        sampled = [line + ('; a sample: 54 cases, 3 a subject'
                           if line.startswith('target cases:') else '') for line in lines]
        self.assertEqual(self.verdict(0, sampled, 'macos-arm64', sample=True), ('pass', []))
        self.assertEqual(self.verdict(0, sampled[:1] + sampled[2:], 'macos-arm64', sample=True)[0], 'FAIL')


class KovaCheck(unittest.TestCase):
    def test_every_case_needs_a_verdict_and_linux_a_ready_cgroup(self):
        lane = 'kova-check'
        scratch = self.enterContext(TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp'))
        for platform in ('linux', 'darwin'):
            with self.subTest(platform):
                directory = Path(scratch) / platform
                directory.mkdir()
                g = Gate(directory, {}, 'commit')
                steps = [('containment', 'cases: cgroup v2 containment ready')] if platform == 'linux' else []
                steps += [('run', 'check cases: 1 cases, 0 failed'), ('std', '')]
                (g.artifacts / lane).mkdir()
                (directory / 'main.kova').touch()
                cost = {'cpu_us': 1, 'wall_us': 2}
                row = {'case': 'hello', 'class': 'eligible', 'status': 'pass',
                       'timing': cost | {'actions': [{'kind': 'check', 'cost': cost}]}}
                receipt = g.artifacts / lane / 'cases.jsonl'
                receipt.write_text(json.dumps(row) + '\n')
                results = [Step(lane, label, 0, 1, 1, [line]) for label, line in steps]
                with (patch('batch.sys.platform', platform), redirect_stdout(io.StringIO()),
                      patch.object(g, 'run', side_effect=results) as run):
                    self.assertTrue(kova_check(g, {'hello': directory}))
                    run.side_effect = [*results[:-1], Step(lane, 'std', 1, 1, 1, [])]
                    self.assertFalse(kova_check(g, {'hello': directory}))
                    # A passing exit with no row is red.
                    receipt.write_text('')
                    run.side_effect = results
                    self.assertFalse(kova_check(g, {'hello': directory}))
                    if platform == 'linux':
                        run.side_effect = [Step(lane, 'containment', 0, 1, 1, []), results[-1]]
                        self.assertFalse(kova_check(g, {'hello': directory}))
                self.assertIn(g.candidate, next(c.args[2] for c in run.call_args_list if c.args[1] == 'run'))


class EntryPoint(unittest.TestCase):
    def test_only_three_tiers_and_no_batch_options_on_fast(self):
        for name in ('dev', 'review', 'gate', 'deep', 'sweep'):
            argv = [name]
            with self.subTest(argv=argv), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                t.main(argv)
            self.assertEqual(exc.exception.code, 2)
        for argv in (['fast', '--jobs=3'], ['fast', '--only=facts'], ['main', '--only=facts'],
                     ['main', '--filter=hello'], ['full', '--base=main'], ['full', '--branch', 'x', '--only=core'],
                     ['main', '--branch', 'x', '--at=old'], ['main', '--branch'], ['fast', '--no-wait']):
            with self.subTest(argv=argv), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                t.main(argv)
            self.assertEqual(exc.exception.code, 2)

    def test_all_batch_lanes_have_a_tooling_route(self):
        self.assertEqual(set(t.batch.ORDER), t.LANE_PATHS.keys())

    def test_help_lists_each_tiers_scope(self):
        for tier, option in [('fast', '--filter CASE[,CASE...]'), ('main', '--at SHA'), ('full', '--at SHA')]:
            with self.subTest(tier=tier), redirect_stdout(io.StringIO()) as out, self.assertRaises(SystemExit) as exc:
                t.main([tier, '--help'])
            self.assertEqual(exc.exception.code, 0)
            self.assertIn(option, out.getvalue())


class Checkout(unittest.TestCase):
    def test_missing_or_newer_green_ref_gives_an_empty_range_without_moving_it(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            git = init_repo(root)
            ref, tip = 'refs/kova-test/main-green', git('rev-parse', 'HEAD').strip()
            with patch.object(t, 'ROOT', root), patch.object(t, 'git', git):
                self.assertEqual(t.green_base(ref, tip), tip)
                self.assertEqual(git('for-each-ref', ref), '')
                git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '--allow-empty', '-qm', 'later')
                git('update-ref', ref, 'HEAD')
                self.assertEqual(t.green_base(ref, tip), tip)
                self.assertEqual(git('rev-parse', ref), git('rev-parse', 'HEAD'))

    def test_detached_checkout_is_removed_on_failure_and_interrupt(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            git = init_repo(Path(tmp))
            sha = git('rev-parse', 'HEAD').strip()
            worktrees = git('worktree', 'list', '--porcelain')
            with patch.object(t, 'git', git):
                for error in (ValueError, KeyboardInterrupt):
                    with self.assertRaises(error), t.detached(sha) as checkout:
                        self.assertIn('\ndetached\n', git('worktree', 'list', '--porcelain'))
                        (checkout / 'dirty').write_text('run output')
                        raise error
                    self.assertFalse(checkout.parent.exists())
                    self.assertEqual(git('worktree', 'list', '--porcelain'), worktrees)

    def test_only_the_main_worktree_is_the_main_checkout(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            main = Path(tmp) / 'main'
            main.mkdir()
            git = init_repo(main)
            linked = Path(tmp) / 'linked'
            git('worktree', 'add', '--quiet', '--detach', str(linked))
            bare = Path(tmp) / 'bare.git'
            git('clone', '--quiet', '--bare', str(main), str(bare))
            host = Path(tmp) / 'host'
            subprocess.run(['git', '-C', str(bare), 'worktree', 'add', '--quiet', '--detach', str(host)], check=True)
            run = Path(tmp) / 'run'  # a main or full run's checkout, as test.py's detached() marks it
            git('worktree', 'add', '--quiet', '--detach', str(run))
            (Path(git('-C', str(run), 'rev-parse', '--absolute-git-dir').strip()) / t.RUN_CHECKOUT).touch()
            for root, expected in ((main, True), (linked, False), (host, True), (run, True)):
                with self.subTest(root=root.name):
                    self.assertIs(t.main_checkout(root), expected)


class IntegratedRun(unittest.TestCase):
    def setUp(self):
        # x86-64 Linux with a route to the Mac, wherever the tests run: every lane can run.
        self.enterContext(patch.dict('os.environ', KOVA_REMOTE_HOST='mac'))
        self.root = Path(self.enterContext(TemporaryDirectory(dir='/var/tmp')))
        self.enterContext(patch.object(t, 'receipt_root', return_value=self.root))
        self.enterContext(patch.dict('os.environ', GITHUB_ACTIONS='true'))
        self.enterContext(patch.object(t.seed_build, 'location'))
        self.enterContext(patch.object(t.seed_build.seed, 'verify'))
        commits = {'refs/heads/main': 'tip', 'old': 'sha', 'feature': 'sha'}

        def commit(name):
            if name not in commits:
                raise subprocess.CalledProcessError(128, ['git', 'rev-parse', name])
            return commits[name]

        self.enterContext(patch.object(t, 'commit', side_effect=commit))
        self.ancestor = self.enterContext(patch.object(t, 'ancestor', return_value=True))
        self.main_checkout = self.enterContext(patch.object(t, 'main_checkout', return_value=True))
        self.base = self.enterContext(patch.object(t, 'green_base', return_value='green'))
        self.changes = self.enterContext(patch.object(t, 'changes', side_effect=lambda base, **_: Diff((), base=base)))
        self.git = self.enterContext(patch.object(t, 'git'))
        self.out = self.enterContext(redirect_stdout(io.StringIO()))
        self.err = self.enterContext(redirect_stderr(io.StringIO()))
        self.checkout = self.root / 'checkout'

        @contextmanager
        def detached(sha):
            self.assertIn(sha, {'tip', 'sha'})
            self.checkout.mkdir()
            try:
                yield self.checkout
            finally:
                self.checkout.rmdir()

        self.enterContext(patch.object(t, 'detached', detached))

    def run_engine(self, directory, cfg, changed, sha, lock_fd, *, verbose):
        directory.mkdir(parents=True, exist_ok=True)
        (directory / 'REPORT.md').write_text('test report')
        (directory / 'verdicts.json').write_text(json.dumps({'driver': t.batch.DRIVER}))
        (directory / 'plan.json').write_text(json.dumps({'version': t.batch.PLAN_VERSION, 'candidate': sha, 'options': cfg}))
        self.assertEqual(t.batch.ROOT, self.checkout)
        self.assertTrue(self.checkout.is_dir())
        with (self.root / 'run.lock').open() as reader, self.assertRaises(BlockingIOError):
            fcntl.flock(reader, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return self.outcomes.pop(0)

    def test_both_tiers_test_the_development_compiler(self):
        self.outcomes = ['pass', 'pass']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            for tier in ('main', 'full'):
                self.assertEqual(t.main([tier]), 0)
                self.assertEqual(engine.call_args.args[1]['compiler'], 'development')

    def test_different_mac_assets_never_resume_a_saved_pass(self):
        self.outcomes = ['pass'] * 2
        args = ['full', '--only', 'release-compile']
        with (patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine,
              patch.dict(os.environ, DARWIN_MANIFEST='first')):
            self.assertEqual(t.main(args), 0)
            path = engine.call_args.args[0] / 'plan.json'
            saved = path.read_text()
            other = json.loads(saved)
            other['options']['compiler'] = 'other'
            path.write_text(json.dumps(other))
            with self.assertRaisesRegex(ValueError, 'incompatible compiler'):
                t.main([*args, '--dry-run'])
            path.write_text(saved)
            os.environ['DARWIN_MANIFEST'] = 'second'
            self.assertEqual(t.main(args), 0)
            self.assertEqual(t.main(args), 0)
            self.assertEqual(engine.call_count, 2)

    def test_a_shard_never_publishes_a_whole_pass(self):
        for tier in ('main', 'full'):
            self.outcomes = ['pass', 'FAIL']
            with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
                self.assertEqual(t.main([tier, '--shard', 'cases-1']), 0)
                self.assertEqual(t.main([tier, '--shard', 'cases-2']), 1)
                self.assertEqual([c.args[0].name for c in engine.call_args_list], ['tip-cases-1', 'tip-cases-2'])
                self.assertEqual(engine.call_args.args[1]['shard'], 'cases-2')
                self.git.assert_not_called()

    def test_the_package_lane_needs_the_development_bootstrap(self):
        args = ['main', '--only', 'compiler-package']
        self.outcomes = ['pass']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(args), 0)
            cfg = engine.call_args.args[1]
            self.assertEqual(cfg['compiler'], 'development')
            self.assertEqual({name for name, (run, _) in plan(cfg).items() if run}, {'compiler-package'})
            with self.assertRaisesRegex(ValueError, 'requires the development bootstrap'):
                t.main([*args, '--candidate', sys.executable])
            engine.assert_called_once()
        self.assertTrue(plan(dict(cfg, only=None))['compiler-package'][0])

    def test_external_compiler_never_uses_or_publishes_saved_passes(self):
        self.outcomes = ['pass', 'pass', 'FAIL']
        args = ['main', '--candidate', sys.executable]
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(args), 0)
            self.assertEqual(engine.call_args.args[1]['compiler'], sys.executable)
            self.assertEqual(t.main(args), 0)
            self.assertEqual(t.main(['full', '--candidate', sys.executable]), 1)
            self.assertNotIn('reuse', engine.call_args.args[1])
            self.assertEqual(len({call.args[0] for call in engine.call_args_list}), 3)
            self.git.assert_not_called()

    def test_single_candidate_lane_can_check_a_topic_commit_under_the_shared_lock(self):
        self.main_checkout.return_value = False
        self.ancestor.return_value = False
        self.outcomes = ['FAIL']
        args = ['main', '--at', 'feature', '--candidate', sys.executable, '--only', 'cases']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(args), 1)
            directory, cfg, _, sha, _ = engine.call_args.args
            self.assertEqual(sha, 'sha')
            self.assertEqual({lane for lane, (run, _) in plan(cfg).items() if run},
                             {'cases', 'case-containment', 'case-classes'})
            self.assertIn('-cases-candidate-', directory.name)
        self.git.assert_not_called()

    def test_resumes_the_same_commit_and_saves_a_verdict(self):
        self.outcomes = ['incomplete', 'pass']
        args = ['main', '--at', 'old', '--only', 'check-docs']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(args), 1)
            self.base.return_value = 'new green'
            self.assertEqual(t.main(args), 0)
            self.assertEqual(engine.call_args.args[1]['base'], 'green')
            self.assertEqual(t.main(args), 0)
            self.assertEqual(engine.call_count, 2)
        self.git.assert_not_called()  # A scoped pass never advances the green ref.
        self.assertFalse(self.checkout.exists())
        self.assertIn(f'PASS · saved; report: {self.root}/main/sha-check-docs/REPORT.md', self.out.getvalue())

    def test_a_machine_runs_what_it_can_and_ends_on_what_it_can_t(self):
        self.outcomes = ['pass', 'pass']
        # A target's own machine (arm64 Linux, as GitHub's runner): its lane alone, as the whole tier's.
        tc = t.batch.target_cases()
        with (patch.multiple(t, X86_LINUX=False, IN_PLACE_LANE='linux-arm64'),
              patch.multiple(tc, IN_PLACE_LANE='linux-arm64', host_target=lambda: 'linux-arm64'),
              patch.dict('os.environ', KOVA_REMOTE_HOST=''),
              patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine):
            self.assertEqual(t.main(['full']), 0)
            self.assertEqual(engine.call_args.args[1]['only'], 'linux-arm64')
            self.assertTrue((self.root / 'full/tip-linux-arm64/result').is_file())
            with self.assertRaisesRegex(ValueError, '^cases: not run here: it needs x86-64 Linux, not linux-arm64: '
                                                    'nothing to run$'):
                t.main(['main', '--only', 'cases'])
            self.assertEqual(engine.call_count, 1)
        # Another machine but x86-64 Linux, with no lane of its own: nothing to run.
        with (patch.multiple(t, X86_LINUX=False, IN_PLACE_LANE=None, host_target=lambda: 'linux-arm64'),
              patch.multiple(tc, IN_PLACE_LANE=None, host_target=lambda: 'linux-arm64'),
              self.assertRaisesRegex(ValueError, "main runs on x86-64 Linux or on a target lane's own machine, not on "
                                                 'linux-arm64')):
            t.main(['main'])
        # x86-64 Linux without a route to the Mac (as GitHub's runner): every lane but the target lanes.
        with (patch.multiple(tc, IN_PLACE_LANE=None), patch.dict('os.environ', KOVA_REMOTE_HOST=''),
              patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine):
            for lane in ('macos-arm64', 'linux-arm64-16k'):
                for dry_run in ([], ['--dry-run']):
                    with self.assertRaisesRegex(ValueError, f'^{lane}: not run here: no route to the Mac'):
                        t.main(['full', '--only', lane, *dry_run])
                self.assertFalse((self.root / f'full/tip-{lane}').exists())  # nothing run: no receipt, no result
            self.assertEqual(t.main(['main']), 0)
            self.assertIsNone(engine.call_args.args[1]['only'])
        # Its pass is its share of the tier, not the tier's: the green ref stays.
        self.git.assert_not_called()
        self.assertIn('refs/kova-test/main-green not moved: this machine passed its share of main, not linux-arm64, '
                      'macos-arm64', self.out.getvalue())

    def test_saved_full_result_requires_the_current_driver(self):
        self.outcomes = ['pass', 'incomplete', 'pass']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(['full']), 0)
            with patch.object(t.batch, 'DRIVER', 'new driver'):
                self.base.return_value = 'new green'
                self.assertEqual(t.main(['full']), 1)
                self.assertEqual(engine.call_args.args[1]['base'], 'new green')
                self.assertFalse((self.root / 'full/tip/result').exists())
                self.assertEqual(t.main(['full']), 0)
                self.assertEqual(t.main(['full']), 0)
        self.assertEqual(engine.call_count, 3)

    def test_only_whole_pass_advances_the_tiers_ref(self):
        self.outcomes = ['pass', 'FAIL']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(['full']), 0)
            self.assertEqual(t.main(['main']), 1)
            self.assertEqual(t.main(['main']), 1)
            self.assertEqual(engine.call_count, 2)
        self.git.assert_called_once_with('update-ref', 'refs/kova-test/full-green', 'tip')
        self.assertIn(f'FAIL · saved; report: {self.root}/main/tip/REPORT.md', self.out.getvalue())

    def hold_lock(self):
        lock = self.enterContext((self.root / 'run.lock').open('w'))
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        lock.write('main running-sha; report: /example/REPORT.md\n')
        lock.flush()
        return lock

    def test_no_wait_reports_the_holder_and_exits_75(self):
        self.hold_lock()
        with patch.object(t.batch, 'execute') as engine:
            self.assertEqual(t.main(['full', '--only', 'check-docs', '--no-wait']), 75)
        engine.assert_not_called()
        self.assertIn('already running: main running-sha; report: /example/REPORT.md', self.err.getvalue())

    def test_a_second_run_names_the_holder_waits_and_then_runs(self):
        lock = self.hold_lock()
        self.outcomes = ['pass']
        with (patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine,
              ThreadPoolExecutor(1) as pool):
            run = pool.submit(t.main, ['main', '--only', 'check-docs'])
            deadline = time.monotonic() + 30
            while 'waiting' not in self.err.getvalue() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertIn('waiting for the running check: main running-sha; report: /example/REPORT.md',
                          self.err.getvalue())
            with self.assertRaises(TimeoutError):
                run.result(timeout=0.2)
            engine.assert_not_called()
            lock.close()
            self.assertEqual(run.result(timeout=30), 0)
        engine.assert_called_once()
        self.assertEqual((self.root / 'run.lock').read_text(), '')

    def test_runs_only_from_the_main_checkout_but_dry_runs_anywhere(self):
        self.main_checkout.return_value = False
        with patch.object(t.batch, 'execute') as engine:
            for argv in (['main'], ['full'], ['main', '--only', 'core'], ['main', '--at', 'old'],
                         ['full', '--branch', 'feature'], ['full', '--no-wait'], ['main', '--candidate', sys.executable],
                         ['main', '--candidate', sys.executable, '--only', 'python-tests'],
                         ['full', '--candidate', sys.executable, '--only', 'cases']):
                with self.subTest(argv=argv), self.assertRaises(ValueError) as refused:
                    t.main(argv)
                self.assertIn('only from the main checkout', str(refused.exception))
                self.assertIn('tools/test.py fast', str(refused.exception))
                self.assertIn('kova test <case dir>', str(refused.exception))
        engine.assert_not_called()
        self.assertEqual(list(self.root.iterdir()), [])
        self.assertEqual(t.main(['main', '--dry-run']), 0)
        self.assertEqual(t.main(['full', '--branch', 'feature', '--dry-run']), 0)

    def test_off_main_lane_requires_changes_to_its_own_tooling(self):
        self.ancestor.return_value = False
        self.git.return_value = 'fork-point\n'
        args = ['main', '--at', 'old', '--only', 'core', '--dry-run']
        self.changes.side_effect = lambda base, **_: Diff(('src/target_route.kova',), base=base)
        with self.assertRaisesRegex(ValueError, 'does not change the tooling for core'):
            t.main(args)
        self.changes.side_effect = lambda base, **_: Diff(('tools/core_check.py',), base=base)
        self.assertEqual(t.main(args), 0)
        self.changes.assert_any_call('fork-point', worktree=False, end='sha')
        self.assertIn('core', self.out.getvalue())

    def test_lane_ownership_includes_its_helpers_but_not_documentation(self):
        self.ancestor.return_value = False
        self.git.return_value = 'fork-point\n'
        for lane, path in (('native-probes', 'tests/probes/watchdog.py'),
                           ('core', 'tools/core_cases/c_boundary/host.c'),
                           ('core', 'tools/core_casebook.py'),
                           ('core', 'tools/core_computed.py'),
                           ('core', 'tools/core_programs.py'),
                           ('matrix', 'tools/soundness/packs.py'),
                           ('facts', 'tools/gate/run_cases.py'),
                           ('facts-matrix', 'tools/soundness/packed.py')):
            with self.subTest(lane=lane):
                args = ['full', '--at', 'old', '--only', lane, '--dry-run']
                self.changes.side_effect = lambda base, **_: Diff((path,), base=base)
                self.assertEqual(t.main(args), 0)
        self.changes.side_effect = lambda base, **_: Diff(('tests/cases/README.md',), base=base)
        with self.assertRaisesRegex(ValueError, 'does not change the tooling for cases'):
            t.main(['main', '--at', 'old', '--only', 'cases', '--dry-run'])

    def test_branch_checks_every_lane_of_its_ref_and_never_advances_green(self):
        self.outcomes = ['pass']
        self.ancestor.return_value = False
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(['main', '--branch', 'feature']), 0)
            root, cfg, changed, sha, _ = engine.call_args.args
            self.assertEqual((root.name, sha), ('sha-branch', 'sha'))
            self.assertTrue(cfg['full'])
            self.assertIs(cfg['branch'], True)
            self.assertTrue(all(run for run, _ in plan(cfg).values()))
            self.changes.assert_called_with('green', worktree=False, end='sha')
            self.assertEqual(t.main(['main', '--branch', 'feature']), 0)
            self.assertEqual(engine.call_count, 1)
        self.git.assert_not_called()
        with self.assertRaisesRegex(ValueError, 'not a commit: missing'):
            t.main(['main', '--branch', 'missing'])

    def test_uses_ordinary_cases_from_its_green_receipt(self):
        previous = self.root / 'main/green/ordinary-cases.jsonl'
        previous.parent.mkdir(parents=True)
        previous.write_text('{"class":"eligible"}\n')
        self.outcomes = ['pass']
        with patch.object(t.batch, 'execute', side_effect=self.run_engine) as engine:
            self.assertEqual(t.main(['main', '--only', 'check-docs']), 0)
            cfg = engine.call_args.args[1]
            self.assertEqual(cfg['previous']['eligible'], 1)

    def test_dry_run_is_read_only_and_checks_ancestry(self):
        self.assertEqual(t.main(['main', '--at', 'old', '--dry-run']), 0)
        self.base.assert_called_once_with('refs/kova-test/main-green', 'sha')
        self.assertEqual(list(self.root.iterdir()), [])
        self.ancestor.return_value = False
        with self.assertRaisesRegex(ValueError, 'not an ancestor of main'):
            t.main(['full', '--at', 'old', '--dry-run'])


if __name__ == '__main__':
    unittest.main()

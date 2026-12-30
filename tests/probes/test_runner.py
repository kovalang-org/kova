"""Runner tests without invoking a compiler."""

from collections import deque
from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import run
import watchdog
import process_group


class RunnerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='kova-probe-unit.', dir='/var/tmp')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def probe(self, name, header=''):
        script = self.root / name / 'probe.sh'
        script.parent.mkdir()
        script.write_text('#!/usr/bin/env bash\n' + header + 'exit 0\n# serial\n')
        [probe] = run.Probe.read(script)
        return probe

    def test_discover_filters_by_prefix_in_name_order(self):
        held = self.probe('held-slices')
        iterator = self.probe('iterator-tail', '# needs: cc:clang diff\n# serial\n')
        self.probe('unrelated-held')
        self.assertEqual(run.discover(self.root, 'iterator,held'), [held, iterator])
        self.assertTrue(iterator.serial)
        self.assertFalse(held.serial)
        self.assertEqual(iterator.needs, ('cc:clang', 'diff'))
        for bad in ('wrong', '', 'held,', 'held,wrong'):
            with self.assertRaises(ValueError):
                run.discover(self.root, bad)

    def test_missing_tools_and_alternatives(self):
        tools = {'clang', 'llvm-ar'}
        with patch.dict(os.environ, {'CC': 'clang -g'}), patch.object(run.shutil, 'which', tools.__contains__):
            self.assertIsNone(run.missing_tool(('cc:cc', 'ar|llvm-ar')))
            self.assertEqual(run.missing_tool(('readelf',)), 'readelf')

    def test_mandatory_inputs_and_consumer_failures(self):
        kova = self.root / 'kova'
        kova.touch()
        plain = self.probe('plain', '[[ -z "$2" && "$3" == "$PWD" ]] || exit 8\n')
        consumer = self.probe('consumer', '# requires: zig\nexec "$2"\n')
        threaded = self.probe('threaded', '# requires: kova-threads\n')

        def invoke(probe, *args):
            argv = ['run.py', str(kova), *args, '--timings', str(self.root / 'times')]
            with (patch.object(sys, 'argv', argv), patch.object(run, 'discover', return_value=[probe]),
                  patch.object(run, 'no_core_dumps'), patch.object(run, 'print_result'), redirect_stdout(io.StringIO())):
                return run.main()

        for probe, name in ((consumer, 'zig'), (threaded, 'kova-threads')):
            with redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit) as result:
                invoke(probe)
            self.assertEqual(result.exception.code, 2)
            self.assertIn(f'require executable {name}', err.getvalue())
        self.assertEqual(invoke(plain), 0)
        self.assertIn('plain\tpassed', (self.root / 'times').read_text())
        self.assertEqual(invoke(consumer, shutil.which('false')), 1)
        self.assertIn('consumer\tfailed', (self.root / 'times').read_text())

    def test_pinned_pair_and_adjacent_runtime_must_survive_nested_launches(self):
        install = self.root / 'original'
        install.mkdir()
        (install / 'kova-runtime').mkdir()
        kova = self.root / 'kova'
        fixture = self.root / 'kova-threads'
        kova.write_bytes(b'normal')
        fixture.write_bytes(b'threads')
        runtime = self.root / 'kova-runtime'
        runtime.symlink_to(install / 'kova-runtime')
        tools = {'kova-threads'}
        with patch.dict(os.environ, KOVA_PROBE_COMPILER=hashlib.sha256(b'normal').hexdigest(),
                        KOVA_PROBE_THREADS=hashlib.sha256(b'threads').hexdigest(),
                        KOVA_SELFHOST_RUNTIME_BIN=str(install), KOVA_PROBE_RELEASE=str(kova)):
            run.verify_install(kova, tools)
            fixture.write_bytes(kova.read_bytes())
            with self.assertRaisesRegex(ValueError, 'wrong probe compiler'):
                run.verify_install(kova, tools)
            fixture.write_bytes(b'threads')
            runtime.unlink()
            runtime.mkdir()
            with self.assertRaisesRegex(ValueError, 'wrong adjacent'):
                run.verify_install(kova, tools)

    def test_parallel_with_serial_barrier_and_ordered_results(self):
        probes = [self.probe(name, header) for name, header in (
            ('a', '# out-of-line: app::f\n# out-of-line: app::T.g\n'), ('b', ''), ('c', '# serial\n'), ('d', ''),
            ('e', '# needs: missing-tool\n'))]
        scratch = self.root / 'scratch'
        scratch.mkdir()
        done = deque([(2, 0), (1, 0), (3, 124), (4, 7)])
        active = set()
        reports = []

        def spawn(argv, *, cwd, env, start_new_session, **_):
            probe = argv[-4].parent.name
            self.assertEqual(argv[3:8], ['timeout', '--verbose', '--kill-after=5', '750', 'bash'])
            self.assertEqual(argv[-4].name, 'probe.sh')
            self.assertEqual(argv[-1], cwd)
            self.assertEqual(env['TMPDIR'], str(cwd))
            self.assertEqual(env['XDG_CACHE_HOME'], str(scratch / 'cache'))
            self.assertEqual(env.get('KOVA_INTERNAL_OUT_OF_LINE'), 'app::f,app::T.g' if probe == 'a' else None)
            self.assertTrue(start_new_session)
            self.assertEqual(active, {1} if probe == 'b' else set())
            pid = ord(probe) - ord('a') + 1
            active.add(pid)
            return SimpleNamespace(pid=pid)

        def reap(_pid, _flags):
            pid, status = done.popleft()
            active.remove(pid)
            return pid, status << 8, SimpleNamespace(ru_utime=0.25, ru_stime=0.5)

        with patch.object(run.subprocess, 'Popen', spawn), patch.object(run.os, 'wait4', reap):
            results = run.run(probes, 2, Path('kova'), Path('zig'), scratch,
                              lambda probe, result: reports.append((probe.name, result.verdict)), lambda: False)
        self.assertEqual(reports, [('a', 'passed'), ('b', 'passed'), ('c', 'failed'),
                                   ('d', 'failed'), ('e', 'skipped')])
        self.assertEqual(results[probes[2]].detail, 'exit 124')
        self.assertEqual(results[probes[3]].detail, 'exit 7')
        self.assertEqual(results[probes[0]].cpu, 0.75)
        self.assertEqual(results[probes[4]].cpu, 0)

    def test_a_shell_error_fails_a_probe_whose_exit_trap_hid_it(self):
        log = self.root / 'probe.log'
        log.write_bytes(b'== x ==\n/w/probe.sh: line 9: flags[@]: unbound variable\n')
        self.assertEqual(run.hidden_shell_error(log), '/w/probe.sh: line 9: flags[@]: unbound variable')
        log.write_bytes(b'note: the word unbound variable alone is no shell error\n')
        self.assertIsNone(run.hidden_shell_error(log))

    def test_task_matrix_retains_stderr_from_a_zero_exit(self):
        from runpy import run_path

        script = Path(run.__file__).with_name('tasks-matrix') / 'run.py'
        main = run_path(str(script))['main']
        row = self.root / 'test row'
        row.mkdir()
        (row / 'expect.json').write_text('{"expect":"pass","scheduler":"cpu","outcome":"order"}')
        argv = [str(script), str(self.root), '--backend=epoll', '--sanitizer=asan']
        output = io.StringIO()

        def child(command, **_):
            if command[-1] == str(row / 'main'):
                return subprocess.CompletedProcess(command, 0, 'matrix ok\n', 'unexpected diagnostic')
            self.assertEqual(command[-1], str(row / 'main.kova'))
            return subprocess.CompletedProcess(command, 0, '', '')

        with patch.object(sys, 'argv', argv), patch.object(run.shutil, 'which', return_value='clang'), \
                patch.object(subprocess, 'run', side_effect=child), redirect_stdout(output):
            self.assertTrue(main())
        self.assertIn('test row\tepoll\tasan\tpass\trun:0\n', output.getvalue())
        self.assertIn(f"$ timeout -k 2 120 '{row / 'main'}'\nstatus: 0\n"
                      'stdout:\nmatrix ok\nstderr:\nunexpected diagnostic\n', output.getvalue())

    def test_interrupt_signals_only_owned_watchdogs(self):
        probe = self.probe('a')
        scratch = self.root / 'scratch'
        scratch.mkdir()
        child = unittest.mock.Mock(pid=5)
        with patch.object(run.subprocess, 'Popen', return_value=child), \
                patch.object(run.os, 'wait4', return_value=(0, 0, None)), \
                patch.object(run.os, 'kill') as kill, self.assertRaises(run.Interrupted):
            run.run([probe], 2, Path('kova'), Path('zig'), scratch, None, iter([False, True]).__next__)
        kill.assert_called_once_with(5, signal.SIGTERM)
        child.wait.assert_called_once_with()

    def start_watchdog_with_detached_child(self, cap):
        pidfile = self.root / 'pid'
        payload = ('import os, time; from pathlib import Path; os.setsid(); '
                   f'Path({str(pidfile)!r}).write_text(str(os.getpid())); time.sleep(60)')
        script = self.root / 'background.sh'
        script.write_text('"$1" -c "$2" &\nwait\n')
        watchdog = Path(run.__file__).with_name('watchdog.py')
        return pidfile, subprocess.Popen([sys.executable, watchdog, 'timeout', '--verbose',
                                          '--kill-after=1', cap, 'bash', script,
                                          sys.executable, payload], stderr=subprocess.PIPE,
                                         env=dict(os.environ, LC_ALL='C'))

    def test_watchdog_does_not_fail_for_already_exited_child(self):
        # Leave a zombie for the subreaper to collect, as a shell can do after
        # a process substitution. The probe itself succeeded.
        code = ('import os; pid = os.fork(); '
                'os._exit(0) if not pid else os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)')
        watchdog = Path(run.__file__).with_name('watchdog.py')
        child = subprocess.run([sys.executable, watchdog, 'timeout', '5', sys.executable, '-c', code],
                               capture_output=True, timeout=10)
        self.assertEqual((child.returncode, child.stderr), (0, b''))

    @unittest.skipUnless(sys.platform.startswith('linux'), 'reads /proc/PID/stat')
    def test_watchdog_waits_for_an_exiting_child_and_kills_a_live_one(self):
        # As a probe ends, a process substitution's shell may still be exiting. Here a
        # child that exits in its own time stands for it, marked exiting only for the test.
        for marked, leaked in ((True, False), (False, True)):
            with self.subTest(exiting=marked):
                child = subprocess.Popen(['sleep', '0.3'])
                with child, patch.object(process_group, 'exiting', return_value=marked):
                    self.assertEqual(process_group.reap_leftovers(), leaked)
                    child.returncode = 0  # Reaped by reap_leftovers.

    @unittest.skipUnless(sys.platform.startswith('linux'), 'reads /proc/PID/stat')
    def test_watchdog_reads_the_exiting_flag(self):
        child = subprocess.Popen(['sleep', '60'])
        with child:
            try:
                self.assertFalse(process_group.exiting(child.pid))
            finally:
                child.kill()
        self.assertTrue(process_group.exiting(child.pid))  # Gone.
        # Fields 3 on follow the last `)`; the ninth, flags, has PF_EXITING.
        stat = '7 (a) b) R 1 7 7 0 -1 4194372 0'
        with patch.object(process_group.Path, 'read_text', return_value=stat):
            self.assertTrue(process_group.exiting(7))
        with patch.object(process_group.Path, 'read_text', return_value=stat.replace('4194372', '4194368')):
            self.assertFalse(process_group.exiting(7))

    def test_watchdog_counts_only_time_without_progress(self):
        # Two builds on a busy machine, then a hang. A fresh log line or temp file restarts the clock.
        child = unittest.mock.Mock(pid=42)
        child.wait.return_value = 0
        with patch.object(watchdog.subprocess, 'Popen', return_value=child), \
                patch.object(watchdog.os, 'waitid', return_value=None), patch.object(watchdog.os, 'kill') as kill, \
                patch.object(watchdog.time, 'sleep'), \
                patch.object(watchdog.signal, 'signal'), patch.object(process_group, 'adopt_orphans', return_value=True), \
                patch.object(process_group, 'reap_leftovers', return_value=False), \
                patch.object(watchdog.time, 'monotonic', side_effect=[0, 100, 200, 300, 350]), \
                patch.object(watchdog, 'progress', side_effect=[(0, 0), (1, 0), (1, 1), (1, 1), (1, 1)]), \
                redirect_stderr(io.StringIO()) as err:
            self.assertEqual(watchdog.main(['probe']), 124)
        self.assertIn('for 150 s', err.getvalue())
        kill.assert_called_once_with(42, signal.SIGTERM)

    def test_watchdog_timeout_reaps_detached_child(self):
        pidfile, child = self.start_watchdog_with_detached_child('3')
        with child:
            _, err = child.communicate(timeout=10)
            self.assertEqual(child.returncode, 124, err)
            self.assertIn(b'sending signal TERM', err)
        self.assertFalse(Path('/proc', pidfile.read_text()).exists())

    def test_watchdog_cancel_reaps_detached_child(self):
        pidfile, child = self.start_watchdog_with_detached_child('5')
        with child:
            deadline = time.monotonic() + 4
            while not pidfile.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            child.terminate()
            _, err = child.communicate(timeout=10)
            self.assertEqual(child.returncode, 128 + signal.SIGTERM, err)
        self.assertFalse(Path('/proc', pidfile.read_text()).exists())

    def kill_group_refused(self, group):
        # macOS refuses killpg of a group it finds no live member of that it may signal.
        err = io.StringIO()
        with patch.object(watchdog.os, 'killpg', side_effect=PermissionError), patch.object(sys, 'stderr', err):
            return watchdog.kill_group_leftovers(group), err.getvalue()

    def test_watchdog_group_of_zombies_is_no_leftover(self):
        child = subprocess.Popen(['true'], start_new_session=True)
        with child:
            os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOWAIT)  # Exited, not yet reaped.
            self.assertEqual(self.kill_group_refused(child.pid), (False, ''))

    def test_watchdog_live_member_it_may_not_kill_is_a_leftover(self):
        child = subprocess.Popen(['sleep', '60'], start_new_session=True)
        with child:
            try:
                self.assertEqual(self.kill_group_refused(child.pid),
                                 (True, f'watchdog: may not kill probe group members [{child.pid}]\n'))
            finally:
                child.kill()

    def test_watchdog_counts_neither_zombie_nor_exiting_members(self):
        # macOS ps: a member past killpg's reach but not yet a zombie shows flag E.
        listing = '  101  4242 Z\n  102  4242 RE\n  103  4242 S+\n  104   999 S\n'
        ps = subprocess.CompletedProcess([], 0, stdout=listing)
        with patch.object(watchdog.subprocess, 'run', return_value=ps):
            self.assertEqual(self.kill_group_refused(4242),
                             (True, 'watchdog: may not kill probe group members [103]\n'))


class DiscoveryTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='kova-probe-test.', dir='/var/tmp')
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.probe('epoll-multi', '# needs: clang\n# variants: dev-2 tsan-4\n# serial\n')
        self.probe('task-one', '')
        self.probe('tasks-matrix', '# opt-in: tasks\n# variants: io-panic io-assign\n')

    def probe(self, name, header):
        folder = self.root / name
        folder.mkdir()
        (folder / 'probe.sh').write_text('#!/usr/bin/env bash\n' + header + 'exit 0\n')

    def names(self, value, **kwargs):
        return [p.name for p in run.discover(self.root, value, **kwargs)]

    def test_filter_and_metadata(self):
        probes = run.discover(self.root, 'epoll,epoll-multi-dev,task')
        self.assertEqual([p.name for p in probes], ['epoll-multi-dev-2', 'epoll-multi-tsan-4', 'task-one'])
        self.assertEqual(probes[0].variant, 'dev-2')
        self.assertEqual(probes[0].needs, ('clang',))
        self.assertTrue(probes[0].serial)
        with self.assertRaisesRegex(ValueError, 'no native probes match'):
            self.names('epoll,missing')

    def test_skip_names_a_probe_or_a_family_and_says_why(self):
        probes = run.discover(self.root, 'epoll,task')
        skipped = run.skips(['epoll-multi: x86-64 only', 'task-one: not here', 'tasks-matrix: opt-in'], probes, self.root)
        self.assertEqual({p.name: why for p, why in skipped.items()},
                         {'epoll-multi-dev-2': 'x86-64 only', 'epoll-multi-tsan-4': 'x86-64 only', 'task-one': 'not here'})
        with self.assertRaisesRegex(ValueError, 'say why'):
            run.skips(['task-one'], probes, self.root)
        with self.assertRaisesRegex(ValueError, 'no native probe or family'):
            run.skips(['task: why'], probes, self.root)

    def test_opt_in(self):
        self.assertEqual(self.names('task'), ['task-one'])
        self.assertEqual(self.names(None), self.names('epoll,task'))
        self.assertEqual(self.names('tasks-matrix-io-panic'), ['tasks-matrix-io-panic'])
        self.assertEqual(self.names(None, listing=True),
                         self.names(None) + ['tasks-matrix-io-assign', 'tasks-matrix-io-panic'])

    def test_fast_tier(self):
        self.probe('epoll-lookup', '# variants: release-plain release-tsan release-asan dev-plain\n# fast: release-plain release-tsan\n')
        self.probe('warm-cache', '# variants: system sanitized\n# tier: full\n')
        self.probe('hosted-cleanup', '# tier: full\n')
        full = self.names(None)
        fast = self.names(None, tier='fast')
        self.assertEqual(fast, ['epoll-lookup-release-plain', 'epoll-lookup-release-tsan',
                                'epoll-multi-dev-2', 'epoll-multi-tsan-4', 'task-one'])
        self.assertEqual(set(full) - set(fast), {'epoll-lookup-release-asan', 'epoll-lookup-dev-plain',
                                                 'hosted-cleanup', 'warm-cache-sanitized', 'warm-cache-system'})
        # A filter selects within the tier; one that only the full tier holds fails.
        self.assertEqual(self.names('epoll-lookup', tier='fast'), fast[:2])
        self.assertEqual(self.names('tasks-matrix', tier='fast'), ['tasks-matrix-io-assign', 'tasks-matrix-io-panic'])
        with self.assertRaisesRegex(ValueError, "no native probes match 'warm' in the fast tier"):
            self.names('warm', tier='fast')

    def test_fast_header_errors(self):
        self.probe('bad-fast', '# variants: a b\n# fast: a c\n')
        with self.assertRaisesRegex(ValueError, 'bad-fast: `# fast:` names no variant c'):
            self.names(None)
        (self.root / 'bad-fast/probe.sh').write_text('# fast: a\nexit 0\n')
        with self.assertRaisesRegex(ValueError, 'bad-fast: `# fast:` names no variant a'):
            self.names(None)
        (self.root / 'bad-fast/probe.sh').write_text('# tier: fast\nexit 0\n')
        with self.assertRaisesRegex(ValueError, "bad-fast: unknown tier 'fast'"):
            self.names(None)

    def test_linux_only_and_x86_64_only(self):
        self.probe('epoll-wait', '# needs: clang\n# linux-only: epoll, Linux\'s alone\n# variants: a b\n')
        self.probe('mixed', '# variants: plain asan\n# linux-only (asan): wraps `epoll_wait`\n')
        self.probe('sqrt', '# variants: dev elf\n# x86-64-only: `sqrtsd`\n# linux-only (elf): reads ELF\n')
        probes = {p.name: p for p in run.discover(self.root, 'epoll-wait,mixed,sqrt')}
        self.assertEqual({name: p.only for name, p in probes.items()},
                         {'epoll-wait-a': (('linux-only', "epoll, Linux's alone"),),
                          'epoll-wait-b': (('linux-only', "epoll, Linux's alone"),),
                          'mixed-plain': (), 'mixed-asan': (('linux-only', 'wraps `epoll_wait`'),),
                          'sqrt-dev': (('x86-64-only', '`sqrtsd`'),),
                          'sqrt-elf': (('x86-64-only', '`sqrtsd`'), ('linux-only', 'reads ELF'))})

        def skips(system, machine):
            with patch.object(sys, 'platform', system), patch.object(platform, 'machine', return_value=machine):
                return {p.name: why for p, why in run.platform_skips(probes.values()).items()}

        self.assertEqual(skips('linux', 'x86_64'), {})
        self.assertEqual(skips('linux', 'aarch64'), {'sqrt-dev': 'x86-64 only: `sqrtsd`',
                                                     'sqrt-elf': 'x86-64 only: `sqrtsd`'})
        self.assertEqual(skips('darwin', 'arm64'),
                         {'epoll-wait-a': "Linux only: epoll, Linux's alone",
                          'epoll-wait-b': "Linux only: epoll, Linux's alone", 'mixed-asan': 'Linux only: wraps `epoll_wait`',
                          'sqrt-dev': 'x86-64 only: `sqrtsd`', 'sqrt-elf': 'x86-64 only: `sqrtsd`; Linux only: reads ELF'})

    def test_linux_only_header_errors(self):
        for header, error in (('# linux-only:\n', 'bad: `# linux-only` says no why'),
                              ('# linux-only (c): why\n', r'bad: `# linux-only \(…\)` names no variant c'),
                              ('# linux-only (): why\n', r'bad: `# linux-only \(\)` names no variant'),
                              ('# linux-only: why\n# linux-only (a): another\n',
                               'bad: more than one `# linux-only` line covers a'),
                              ('# x86-64-only (c): why\n', r'bad: `# x86-64-only \(…\)` names no variant c'),
                              ('# x86-64-only (b): why\n# x86-64-only (b): another\n',
                               'bad: more than one `# x86-64-only` line covers b'),
                              # Read as a comment, it would run the probe where it can't pass.
                              ('# x86-64-only reads `sqrtsd`\n', 'bad: `# x86-64-only reads `sqrtsd`` is no '),
                              ('# linux-only(a): why\n', r'bad: `# linux-only\(a\): why` is no ')):
            self.probe('bad', '# variants: a b\n' + header)
            with self.assertRaisesRegex(ValueError, error):
                self.names(None)
            shutil.rmtree(self.root / 'bad')

    def test_name_collision(self):
        self.probe('epoll-multi-dev-2', '')
        with self.assertRaisesRegex(ValueError, 'duplicate native probe names'):
            self.names(None)


class InventoryTests(unittest.TestCase):
    def test_tools_follow_variants_tier_and_platform(self):
        def tools(prefix, tier='full'):
            probes = run.discover(Path(__file__).resolve().parent, prefix, tier=tier)
            return run.required_tools(probes, run.platform_skips(probes))

        self.assertNotIn('zig', tools(None))
        with patch.object(sys, 'platform', 'linux'):
            self.assertEqual(tools('epoll-lookup-dev-threaded'), {'kova-threads'})
            self.assertEqual(tools('epoll-lookup-races-threaded'), set())
            self.assertEqual(tools('epoll-lookup', 'fast'), set())
            self.assertEqual(tools('epoll-lookup'), {'kova-threads'})
            self.assertEqual(tools('heap-pages,static-heap-kept'), set())
            self.assertEqual(tools('overaligned'), {'kova-threads'})
        with patch.object(sys, 'platform', 'darwin'):
            self.assertEqual(tools('epoll-lookup,static-io,heap-pages'), set())
            self.assertEqual(tools('overaligned'), {'kova-threads'})

    def test_gate_epoll_configurations(self):
        root = Path(__file__).resolve().parent
        default = run.discover(root, None)
        epoll = run.discover(root, 'epoll')
        self.assertEqual(epoll, [p for p in default if p.name.startswith('epoll-')])
        got = {p.name for p in epoll if p.script.parent.name in ('epoll-multi', 'epoll-lookup')
               and p.variant.startswith(('dev-', 'release-'))}
        expected = set()
        for tier in ('dev', 'release'):
            modes = ('plain', 'heap', 'asan', 'tsan')
            expected.update(f'epoll-multi-{tier}-{workers}-{mode}' for workers in (2, 4) for mode in modes)
            expected.update(f'epoll-lookup-{tier}-{mode}' for mode in ('threaded', *modes))
        self.assertEqual(got, expected)
        self.assertEqual(len(got), 26)

    def test_fast_tier(self):
        root = Path(__file__).resolve().parent
        full = run.discover(root, None)
        fast = run.discover(root, None, tier='fast')
        self.assertTrue(set(fast) < set(full))
        self.assertEqual({p.name for p in set(full) - set(fast) if not p.name.startswith('epoll-')},
                         {'hosted-cleanup', 'warm-object-cache-library-and-pure', 'warm-object-cache-sanitized-build',
                          'warm-object-cache-sanitized-run', 'warm-object-cache-system'})
        # Each epoll fixture keeps rows in the fast tier, none of a development build, the
        # checking heap or ASan: those stay in the full matrix.
        self.assertEqual({p.script for p in fast if p.name.startswith('epoll-')},
                         {p.script for p in full if p.name.startswith('epoll-')})
        for p in fast:
            if p.name.startswith('epoll-'):
                self.assertFalse({'dev', 'heap', 'asan'} & set(p.variant.split('-')), p.name)

    def test_static_only(self):
        root = Path(__file__).resolve().parent
        probes = run.discover(root, None, static_only=True)
        self.assertEqual(len(probes), 6)
        self.assertFalse(run.required_tools(probes, {}))
        self.assertEqual(probes, run.discover(root, 'static-runtime'))
        self.assertEqual(probes, run.discover(root, 'static', static_only=True))
        with self.assertRaisesRegex(ValueError, 'no native probes match'):
            run.discover(root, 'epoll', static_only=True)

    def test_a_probe_that_builds_for_one_system_or_machine_alone_says_so(self):
        # Each of these fails to build or run on macOS, or on arm64: a probe whose files (its own directory, not its
        # README) use one declares `# linux-only` or `# x86-64-only` for the probe or for the variants that need it,
        # so that those lanes skip them, saying why, instead of failing. A use outside the probe's directory (a
        # shared script) is not seen. x86-64's are only those no other machine builds (its intrinsics headers,
        # `-march=x86-64`, `-msse`/`-mavx`, its registers in inline assembly), in a file that doesn't ask which
        # machine it is on (`__x86_64__`, `uname -m`); a probe that greps x86-64 disassembly is not seen.
        markers = {
            'linux-only': ('Linux', re.compile(
                rb'KOVA_INTERNAL_IO_EPOLL|<sys/(?:epoll|eventfd|signalfd|inotify|prctl)\.h>|<linux/'
                rb'|\bmemfd_create\b|-Wl,--wrap|\btaskset\b|(?<!llvm-)\breadelf\b'), None),
            'x86-64-only': ('x86-64', re.compile(
                rb'<(?:[a-z]*mmintrin|x86intrin|ia32intrin|cpuid)\.h>|-march=x86-64|-m(?:sse|avx)[0-9a-z.]*\b'
                rb'|%%(?:[re](?:ax|bx|cx|dx|si|di|sp|bp)|r(?:[89]|1[0-5])[dwb]?|[xy]mm[0-9]+)\b'),
                re.compile(rb'__x86_64__|uname -m|platform\.machine')),
            'links-macos': ('an install with the macOS archives', re.compile(rb'--target=macos-arm64'), None),
        }
        root = Path(__file__).resolve().parent
        probes = run.discover(root, None, listing=True)
        for kind, (only, marker, asks) in markers.items():
            declared = {p.script.parent for p in probes if any(k == kind for k, _ in p.only)}
            for script in sorted(root.glob('*/probe.sh')):
                if script.parent in declared:
                    continue
                for path in sorted(script.parent.rglob('*')):
                    if not path.is_file() or path.suffix == '.md':
                        continue
                    text = path.read_bytes()
                    if (found := marker.search(text)) and not (asks and asks.search(text)):
                        self.fail(f'{path.relative_to(root)} uses {found[0].decode()}, which only {only} has: add '
                                  f'`# {kind}: why` to the head of {script.relative_to(root)} (or '
                                  f'`# {kind} (VARIANT...): why` for the variants that need it)')

    def test_task_variants_cover_the_generator(self):
        from runpy import run_path

        root = Path(__file__).resolve().parent
        matrix = run_path(str(root / 'tasks-matrix/gen.py'))['matrix']
        self.assertEqual({p.variant for p in run.discover(root, 'tasks')},
                         {f'{r.scheduler}-{r.name}' for r in matrix()})


if __name__ == '__main__':
    unittest.main()

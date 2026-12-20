from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import receipts
from receipts import JOBS, memory_jobs


class ReceiptWorkers(unittest.TestCase):
    def test_memory_budget_bounds_workers_without_refusing_a_run(self):
        info = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'meminfo'
        self.assertEqual(memory_jobs(info), JOBS)
        for gib, jobs in ((0, 1), (2, 1), (4, 2), (30, JOBS)):
            with self.subTest(gib=gib):
                info.write_text(f'MemTotal:      31457280 kB\nMemAvailable:  {gib * 1024 * 1024} kB\n')
                self.assertEqual(memory_jobs(info), jobs)


class ReceiptBuildOnly(unittest.TestCase):
    def test_build_only_caps_workers_without_raising_a_lower_memory_limit(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        argv = ['receipts.py', 'kova', str(root), str(root / 'out'), str(root / 'scratch'), '--build-only']
        for options, budget, expected in [([], JOBS, 2), (['--fit-memory'], JOBS, 2), (['--fit-memory'], 1, 1)]:
            with (self.subTest(options=options, budget=budget), patch.object(sys, 'argv', argv + options),
                  patch.object(receipts, 'memory_jobs', return_value=budget),
                  patch.object(receipts, 'ThreadPoolExecutor') as pool):
                receipts.main()
                pool.assert_called_once_with(expected)

    def test_build_only_uses_all_applicable_drivers_without_fixtures(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        spec = 'generate = ["must-not-run"]\nrecord = "missing.toml"\nargv = ["receipt"]\n'
        for name, extra in [('std_prefix', ''), ('body_slice', ''), ('other_host', 'host = "linux-arm64"\n')]:
            declaration = root / 'tests' / name / 'receipt.toml'
            declaration.parent.mkdir(parents=True)
            declaration.write_text(spec + extra)
        argv = ['receipts.py', 'kova', str(root), str(root / 'out'), str(root / 'scratch'), '--build-only']
        with (patch.object(sys, 'argv', argv), patch.object(receipts, 'host_target', return_value='linux-x86_64'),
              patch.object(receipts, 'run') as run, redirect_stdout(StringIO())):
            receipts.main()
        self.assertCountEqual([call.args for call in run.call_args_list], [
            ([Path('kova').resolve(), 'build', f'--out-dir={root / "out" / name}', root / 'tests' / name],
             f'building {name}') for name in ('std_prefix', 'body_slice')])
        self.assertFalse((root / 'scratch').exists())


class ReceiptHosts(unittest.TestCase):
    def test_separate_builder_does_not_replace_the_recorder(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        declaration = root / 'tests/scoped/receipt.toml'
        declaration.parent.mkdir(parents=True)
        declaration.write_text('generate = ["{bin}/kova"]\nargv = ["{bin}/kova"]\n[record]\none = { source = "a.kova" }\n')
        recorder, builder, completed = root / 'reference/kova', root / 'candidate/kova', root / 'completed'
        argv = ['receipts.py', str(recorder), str(root), str(root / 'out'), str(root / 'scratch'),
                '--builder', str(builder), '--completed', str(completed)]
        with (patch.object(sys, 'argv', argv), patch.object(receipts, 'run', return_value='') as run,
              patch.dict('os.environ', CC='cc -L/reader', KOVA_TOOL_LINKER_DIR='', KOVA_SELFHOST_RUNTIME_BIN='hosted'),
              patch.object(sys, 'platform', 'linux'), patch('shutil.which', return_value='/bin/ld.lld')):
            receipts.main()
        for call in run.call_args_list:
            if call.args[1] == 'building scoped':
                self.assertEqual(call.kwargs['env']['KOVA_SELFHOST_RUNTIME_BIN'], 'hosted')
                self.assertEqual(call.kwargs['env']['CC'], 'cc -L/reader -fuse-ld=lld')
            else:
                self.assertIsNone(call.kwargs.get('env'))
        calls = {label: args for args, label in (call.args for call in run.call_args_list)}
        self.assertEqual(calls['building scoped'][0], builder)
        self.assertEqual(calls['scoped inputs'], [str(recorder)])
        self.assertEqual(calls['scoped receipt'][-1], str(recorder))
        self.assertIn(recorder, next(args for label, args in calls.items() if label.startswith('recording ')))
        self.assertEqual(completed.read_text(), 'scoped\n')

    def test_only_matching_recordings_complete_with_separate_executables(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        declaration = root / 'tests/scoped/receipt.toml'
        declaration.parent.mkdir(parents=True)
        declaration.write_text('argv = ["{fixtures}/one"]\n[record]\none = { source = "a.kova" }\n')
        seam = root / 'record.py'
        seam.write_text('import os, sys\nos.execl(sys.argv[1], sys.argv[1], "record", sys.argv[3])\n')
        recorder, builder = root / 'recorder', root / 'builder'
        recorder.write_text('''#!/bin/sh
[ "$1" = record ] && [ "$KOVA_SELFHOST_RUNTIME_BIN" = foreign ] || exit 31
echo "$VALUE" > "$2"
''')
        builder.write_text('''#!/bin/sh
[ "$1" = build ] && [ "$KOVA_SLICE_TRACE_LINES" = 1 ] || exit 32
env | grep -Eq '^KOVA_SELFHOST_(RUNTIME_(BIN|ID)|STD_(PREFIX|SNAPSHOT|SOURCE))=' && exit 34
[ "$VALUE" != fail ] || exit 33
out=${2#--out-dir=}
mkdir -p "$out"
cat > "$out/scoped" <<'EOF'
#!/bin/sh
grep -qx expected "$1"
EOF
chmod +x "$out/scoped"
''')
        for executable in recorder, builder:
            executable.chmod(0o755)
        for value, error in [('expected', None), ('fail', 'building scoped: exit 33'),
                             ('changed', 'scoped receipt: exit 1')]:
            completed = root / f'{value}.txt'
            argv = ['receipts.py', str(recorder), str(root), str(root / 'out'), str(root / value),
                    '--installed-builder', str(builder), '--completed', str(completed)]
            with (self.subTest(value=value), patch.object(sys, 'argv', argv),
                  patch.object(receipts, 'SEAM_FIXTURES', seam),
                  patch.dict('os.environ', VALUE=value, KOVA_SLICE_TRACE_LINES='1', KOVA_SELFHOST_RUNTIME_BIN='foreign',
                             KOVA_SELFHOST_RUNTIME_ID='foreign', KOVA_SELFHOST_STD_PREFIX='foreign',
                             KOVA_SELFHOST_STD_SNAPSHOT='foreign', KOVA_SELFHOST_STD_SOURCE='foreign')):
                if error:
                    with self.assertRaisesRegex(receipts.Failure, error):
                        receipts.main()
                    self.assertFalse(completed.exists())
                else:
                    receipts.main()
                    self.assertEqual(completed.read_text(), 'scoped\n')

    def test_explicit_selection_builds_only_on_the_declared_host(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        declaration = root / 'tests/scoped/receipt.toml'
        declaration.parent.mkdir(parents=True)
        declaration.write_text('host = "linux-x86_64"\nargv = ["receipt"]\n')
        for host in ('linux-x86_64', 'linux-arm64', 'macos-arm64', None):
            with self.subTest(host=host):
                argv = ['receipts.py', 'kova', str(root), str(root / 'out'), str(root / f'run-{host}'),
                        '--driver=scoped']
                output = StringIO()
                with (patch.object(sys, 'argv', argv), patch.object(receipts, 'host_target', return_value=host),
                      patch.object(receipts, 'run', return_value='ran\n') as run, redirect_stdout(output)):
                    receipts.main()
                if host == 'linux-x86_64':
                    self.assertEqual(run.call_count, 2)  # build and compare
                    self.assertEqual(output.getvalue(), 'ran\n')
                else:
                    run.assert_not_called()
                    self.assertIn(f'not applicable on {host or "this host"} (requires linux-x86_64)', output.getvalue())

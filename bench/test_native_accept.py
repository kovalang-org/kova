"""Check the installed compiler invocation without running the traced acceptance suite."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import native_accept as native


class NativeAcceptTest(unittest.TestCase):
    def test_run_passes_program_args_and_keeps_the_banner_in_the_receipt(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            module = root / 'source' / 'demo'
            module.mkdir(parents=True)
            (module / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
            kova = root / 'bin/kova'
            banner = f'package demo at {module}\n'

            def traced(_tracer, argv, _env, cwd, trace, _interrupt):
                self.assertEqual(argv, [kova, 'run', '--release', module, '--', '--help', 'two words'])
                self.assertEqual(cwd, root / 'demo/run')
                self.assertEqual(set(_env), {'PATH', 'LC_ALL', 'KOVA_TEST_FRESH', 'HOME', 'XDG_CACHE_HOME', 'TMPDIR'})
                self.assertEqual(list(Path(_env['PATH']).iterdir()), [root / 'path/sh'])
                for key in ('HOME', 'XDG_CACHE_HOME', 'TMPDIR'):
                    self.assertEqual(list(Path(_env[key]).iterdir()), [])
                trace.write_text('')
                return 0, 'hello\n', banner

            with (patch.object(native, 'run_traced', side_effect=traced),
                  patch.object(native, 'exec_routes', return_value=['fileless']),
                  patch.object(native, 'record') as record):
                suite = native.Acceptance(root, kova, None, None, ['--release'])
                suite.action(module, 'run', output='hello\n', args=['--help', 'two words'])
            self.assertEqual(suite.verdicts, ['pass'])
            self.assertEqual(record.call_args.kwargs['invocations'][0]['stderr'], banner)

    def test_reject_tool_execs_even_if_failed_or_in_a_child(self):
        entry = Path('/bin/kova')
        start = '1 execve("/bin/kova", ["/bin/kova", "build"], 0x1 /* 6 vars */) = 0'
        for call in ('execve("/usr/bin/cc", ["cc"], 0x1) = 0',
                     'execve("/bin/ld", ["ld"], 0x1) = -1 ENOENT',
                     'execveat(3, "", ["ld"], 0x1, AT_EMPTY_PATH) = 0'):
            with self.subTest(call=call), self.assertRaises(ValueError):
                native.exec_routes([start, '2 ' + call], [entry, 'build'], Path('/tmp/work'), 'demo', None)

    def test_execs_strace_split_are_read_whole_where_they_started(self):
        root = Path('/tmp/accept')
        entry = root / 'bin/kova'
        helper = '"/proc/self/exe", ["kova:exec-helper", "--internal-native-helper", "0", "3", "4"], 0x1 /* 6 vars */'
        trace = [f'1 execve("{entry}", ["{entry}", "test"], 0x1 /* 6 vars */) = 0',
                 f'3 execve({helper} <unfinished ...>',
                 f'2 execve({helper}) = 0',
                 '3 <... execve resumed>)           = 0']
        self.assertEqual(native.exec_routes(trace, [entry, 'test'], root / 'work', 'demo', None), ['fileless', 'fileless'])
        with self.assertRaisesRegex(ValueError, 'unexpected traced arguments'):
            native.exec_routes(trace, [entry, 'test', '--internal-verify-lowered'], root / 'work', 'demo', None)
        failed = trace[:3] + ['3 <... execve resumed>) = -1 ENOENT (No such file or directory)']
        with self.assertRaisesRegex(ValueError, 'unexpected exec attempt'):
            native.exec_routes(failed, [entry, 'test'], root / 'work', 'demo', None)

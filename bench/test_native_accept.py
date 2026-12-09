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
                trace.write_text('')
                return 0, 'hello\n', banner

            with (patch.object(native, 'run_traced', side_effect=traced),
                  patch.object(native, 'exec_routes', return_value=['fileless']),
                  patch.object(native, 'record') as record):
                suite = native.Acceptance(root, kova, None, None, ['--release'])
                suite.action(module, 'run', output='hello\n', args=['--help', 'two words'])
            self.assertEqual(suite.verdicts, ['pass'])
            self.assertEqual(record.call_args.kwargs['invocations'][0]['stderr'], banner)

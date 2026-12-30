"""Each facts census must explain each action, not just the aggregate count."""
from contextlib import redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import facts_check as facts


class NativeCensus(unittest.TestCase):
    def test_native_uses_the_pinned_pair_without_zig(self):
        work = Path(self.enterContext(TemporaryDirectory()))
        pair = (work / 'kova', work / 'kova-threads')
        for source in pair:
            source.write_text(source.name)
        with (patch.object(facts.shutil, 'which', side_effect=AssertionError),
              patch.object(facts, 'subprocess') as process, patch.object(facts, 'summarize') as summarize):
            facts.qualify(work / 'kova', work, 'native')
        argv = process.run.call_args.args[0]
        self.assertEqual(argv[-4:], [facts.ROOT / 'tests/probes/run.py', work / 'compiler/kova',
                                     '--tier=full', '--timings=' + str(work / 'native-probes.tsv')])
        for source in pair:
            pinned = work / 'compiler' / source.name
            self.assertFalse(pinned.samefile(source))  # Even a temporary hard link changes the receipt key.
            self.assertEqual(pinned.read_bytes(), source.read_bytes())
        summarize.assert_called_once_with(work / 'reports', 'native', specialized=True)


class BenchmarkCensus(unittest.TestCase):
    def test_every_release_build_needs_its_own_concrete_bodies(self):
        scratch = Path(self.enterContext(TemporaryDirectory())).resolve()
        work = scratch / 'evidence'
        names = ['one', 'two']
        counts = dict(expected=1, exported=1, validated=1, rows=0, actions=0)
        for name in names:
            source = scratch / 'benchmarks' / name / 'input'
            folder, _ = facts.census_env(work / name)
            path = folder / 'body.json'
            row = dict(input=str(source), counts=dict(checked=counts, specialized=counts),
                       profile=dict(check_cpu_ns=0, obligation_bodies=1, obligation_edges=2, obligation_transitions=1))
            path.write_text(json.dumps(row))
            command = work / name / 'build.json'
            argv = ['build', '--out-dir=.', '--release', '--internal-verify-lowered', str(source)]
            command.write_text(json.dumps(dict(argv=argv)))

        def validate():
            return list(facts.benchmark_reports(work, scratch, names))

        self.assertEqual(len(validate()), 2)
        row['counts']['specialized'] = dict.fromkeys(counts, 0)
        path.write_text(json.dumps(row))
        with self.assertRaisesRegex(ValueError, 'specialized'):
            validate()
        argv.remove('--release')
        command.write_text(json.dumps(dict(argv=argv)))
        with self.assertRaisesRegex(ValueError, 'expected'):
            validate()
        (work / 'two').rename(scratch / 'omitted')
        with self.assertRaisesRegex(ValueError, 'inventory'):
            validate()


class ValueCensus(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.runtime = self.work / 'kova-runtime'
        self.runtime.mkdir()
        kova = self.work / 'kova'
        kova.write_text(f'''#!{sys.executable}
import json, os, pathlib, sys

def counts(n):
    return dict(expected=n, exported=n, validated=n, rows=0, actions=0)

builds = sys.argv[1] != 'check'
assert not builds or '--internal-verify-lowered' in sys.argv
report = dict(input=os.getcwd(), counts=dict(checked=counts(1), specialized=counts(int(builds))),
              profile=dict(check_cpu_ns=0, obligation_bodies=1, obligation_edges=3, obligation_transitions=2))
(pathlib.Path(os.environ['KOVA_INTERNAL_FACTS_CENSUS']) / 'body.json').write_text(json.dumps(report))
''')
        kova.chmod(0o755)
        self.digest = hashlib.sha256(kova.read_bytes()).hexdigest()
        with patch.object(facts, 'SHARED_HOST', False):
            command = facts.value_command(kova, self.work)
        command[command.index('0..199')] = '12..12'  # spawns and has vectors: sanitizer and development tests
        subprocess.run(command, check=True, capture_output=True)
        self.seed = self.work / 'reports/12'
        self.actions = self.seed / 'actions.json'
        self.results = self.work / 'value-fuzz/results.tsv'
        self.validate()

    def validate(self, rc=0):
        with redirect_stdout(io.StringIO()):
            facts.summarize_rows(facts.value_reports(self.work, self.digest, self.runtime, rc, [12]),
                                 'value', specialized=True)

    def test_exact_inventory_and_subject(self):
        with self.assertRaisesRegex(ValueError, 'seed inventory'):
            list(facts.value_reports(self.work, self.digest, self.runtime, 0))
        for digest, runtime in [('other', self.runtime), (self.digest, self.work)]:
            with self.assertRaisesRegex(ValueError, 'wrong facts compiler'):
                list(facts.value_reports(self.work, digest, runtime, 0, [12]))
        receipt = facts.read_json(self.actions)
        receipt['actions'][1]['argv'].remove('--internal-verify-lowered')
        self.actions.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, 'expected'):
            self.validate()
        receipt['actions'][1]['argv'].insert(1, '--internal-verify-lowered')
        receipt['actions'].pop()
        self.actions.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, 'expected .*internal-verify-lowered'):
            self.validate()
        receipt['actions'].pop()
        self.actions.write_text(json.dumps(receipt))
        with self.assertRaisesRegex(ValueError, 'sanitize'):
            self.validate()

    def test_one_complete_report_per_command(self):
        path = self.seed / '1/body.json'
        original = path.read_text()
        for invalid in ['{', '{"counts":{},' + original[1:], original.replace('"exported": 1', '"exported": 0'),
                        original.replace('"obligation_bodies": 1', '"obligation_bodies": true'),
                        original.replace('"obligation_bodies": 1', '"obligation_bodies": 0'),
                        original.replace('/12"', '/11"')]:
            path.write_text(invalid)
            with self.assertRaises(ValueError):
                self.validate()
        path.write_text(original)
        path.rename(self.seed / '2/extra.json')
        with self.assertRaisesRegex(ValueError, 'one facts report'):
            self.validate()

    def test_specialization_is_required(self):
        # Losing just the heap action's copies must fail even if TSAN still exports them.
        path = self.seed / '1/body.json'
        row = facts.read_json(path)
        row['counts']['specialized'] = facts.read_json(self.seed / '0/body.json')['counts']['specialized']
        path.write_text(json.dumps(row))
        with self.assertRaisesRegex(ValueError, 'empty specialized inventory'):
            self.validate()

    def test_exit_two_requires_a_known_decline_not_a_crash_or_omission(self):
        with self.assertRaises(ValueError):
            self.validate(2)
        receipt = facts.read_json(self.actions)
        action = receipt['actions'][-1]
        action.update(rc=125, output='m.kova:1:2: native test blocked in f: first\tp.test.kova "t"\n')
        self.actions.write_text(json.dumps(receipt))
        self.results.write_text(self.results.read_text().replace('pass\tpass', 'declined\tdecline: first'))
        with self.assertRaisesRegex(ValueError, 'exit 125'):
            self.validate(2)
        with patch('value_fuzz.known_declines', return_value={'first': 'repro'}):
            self.validate(2)
            with self.assertRaises(ValueError):
                self.validate(0)
            output = action['output']
            for rc, text in [(-11, output), (125, output + 'panic: crash\n'),
                             (125, output.replace('native test', 'native run'))]:
                action.update(rc=rc, output=text)
                self.actions.write_text(json.dumps(receipt))
                with self.assertRaisesRegex(ValueError, f'exit {rc}'):
                    self.validate(2)

from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import core_acceptance


class Acceptance(unittest.TestCase):
    def test_all_shape_probes_have_unique_actions_in_both_tiers(self):
        rows = core_acceptance.inventory(None)
        self.assertEqual(len(rows), len(set(rows)))
        for tier in ('dev', 'release'):
            self.assertEqual(Counter(kind for _, _, kind, t in rows if t == tier),
                             {'default tests': 81, 'written main': 2, 'system-linked tests': 2, 'C host': 1})

    def test_wrong_values_gaps_and_timeouts_fail_instead_of_becoming_coverage_misses(self):
        filters = 'byte_text'
        for bad in ('failed', 'gap', 'timed_out', 'source_rejected', 'unavailable_root', 'unavailable_tool'):
            rows = [dict(probe=name, source=source, action=kind, tier=tier, verdict=bad, image=None)
                    for name, source, kind, tier in core_acceptance.inventory(filters)]
            with self.subTest(verdict=bad):
                _, _, failures = core_acceptance.summarize(rows, filters)
                self.assertTrue(failures)

    def test_compiler_commands_keep_verification_and_instrumentation(self):
        for _, source, kind, tier in core_acceptance.inventory(None):
            args = core_acceptance.arguments(kind, tier)
            self.assertIn('--internal-verify-lowered', args, source)
            self.assertEqual('--release' in args, tier == 'release')
            self.assertEqual('--sanitize' in args, kind == 'system-linked tests')
            self.assertEqual('--internal-checked-heap' in args, kind in ('default tests', 'written main'))
            self.assertEqual(args[0], 'test' if kind.endswith('tests') else 'build')

    def test_c_host_must_launch_and_counts_once_not_once_per_export(self):
        roots = ['one', 'two']
        image = dict(tier='dev', link='library', built=True, root_keys=roots, nonempty_roots=[True, True],
                     action='build', target='x86_64_linux_gnu', gaps=[], unresolved=[], closure_complete=True,
                     runtime={'plain': {}}, requested_roots=roots, admitted_roots=roots)
        row = dict(action='C host', tier='dev', status=0, launched=False, image=image, stdout='', stderr='')
        self.assertEqual(core_acceptance.passed_roots(row), [])
        self.assertEqual(core_acceptance.passed_roots(dict(row, launched=True)), ['C host'])
        self.assertEqual(core_acceptance.passed_roots(dict(row, launched=True, image=dict(image, built=False))), [])

    def test_zero_exit_needs_complete_matching_receipts(self):
        specs = core_acceptance.inventory('byte_text#asan')
        self.assertEqual(len(specs), 2)
        path = Path(self.enterContext(TemporaryDirectory())) / 'acceptance.jsonl'
        self.enterContext(patch.object(core_acceptance, 'inventory', return_value=specs))
        rows = []
        for name, source, kind, tier in specs:
            roots = ['one', 'two']
            image = dict(tier=tier, link='system', built=True, root_keys=roots, nonempty_roots=[True, True],
                         root_results=['pass', 'expected_panic'], test_executions=[True, True],
                         action='tests', target='x86_64_linux_gnu',
                         runtime={'sanitized': 'address'}, gaps=[], unresolved=[], closure_complete=True,
                         requested_roots=roots, admitted_roots=roots)
            rows.append(dict(probe=name, source=source, action=kind, tier=tier, status=0, image=image,
                             compiler_sha256='candidate', command=core_acceptance.arguments(kind, tier), verdict='pass'))

        def errors(receipts):
            path.write_text(''.join(core_acceptance.encode(row) + '\n' for row in receipts))
            return core_acceptance.validate(path, 'candidate')

        self.assertTrue(core_acceptance.validate(path, 'candidate'))
        self.assertFalse(errors(rows))
        self.assertTrue(errors(rows[:1]))
        self.assertTrue(errors(rows * 2))
        first, last = rows
        for change in (dict(compiler_sha256='reference'), dict(command=['test']), dict(verdict='unavailable_tool')):
            self.assertTrue(errors([first, last | change]))
        for change in (dict(link='hosted'), dict(runtime={'plain': {}}), dict(tier='dev'), dict(target='other'),
                       dict(closure_complete=False), dict(gaps=['gap']), dict(admitted_roots=['one']),
                       dict(nonempty_roots=[True, False]), dict(root_keys=['one', 'one']), dict(root_results=['pass']),
                       dict(root_results=['pass', 'not_started']), dict(root_results=['pass', 'fail'])):
            with self.subTest(change=change):
                self.assertTrue(errors([first, dict(last, image=last['image'] | change)]))

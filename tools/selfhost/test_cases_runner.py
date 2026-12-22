import csv
import hashlib
import json
import lzma
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from cases_runner import (Action, actions, case_rows, check_health, check_receipts, classify, compare_cases,
                          inventory_reader, main, ratchet_failures, sweep, write_reports)
import check_baseline as frozen
import check_contract as contract
import check_qualification as qualification
import check_vectors as vectors
import oracle
import reference_cache
from routing import command_ratchet


def image_writer(path, body='echo "$KOVA_SELFHOST_STD_SOURCE $KOVA_SELFHOST_RUNTIME_ID" >"$2"'):
    path.write_text(f'#!/bin/sh\ntest "$1" = --internal-std-prefix-image || exit 2\n{body}\n')
    path.chmod(0o755)
    return path


class CasesRunner(unittest.TestCase):
    def test_classifies_first_difference_but_preserves_named_refusals(self):
        argv = ['<kova>', 'check', '.']
        ok = Action(argv, {'exit': b'0', 'stdout': b'formatted a\n', 'stderr': b''})
        bad = Action(argv, ok.fields | {'exit': b'1', 'stdout': b'no'})
        self.assertEqual(classify(ok, ok, None), ('equal', '', ''))
        self.assertEqual(classify(ok, bad, None)[0:2], ('differs', 'exit'))
        self.assertEqual(classify(ok, Action(argv, {}, 'candidate lacks command'), None),
                         ('unported', '', 'candidate lacks command'))
        named = Action(argv, bad.fields | {'stdout': b'a:1:5: error[unported]: map literal\n1 error\n'})
        self.assertEqual(classify(ok, named, None), ('unported', '', 'map literal'))
        thin = Action(argv, {'exit': b'3', 'stdout': b'', 'stderr': b'unported: map literal at a:1:5\n'})
        self.assertEqual(classify(ok, thin, None), ('unported', '', 'map literal'))
        terminal = {'exit': b'3', 'stderr': b'', 'tty': b'0 steps typed; terminal restored: true'}
        shown = Action(argv, terminal | {'stdout': b'unported: map literal at a:1:5\r\n'})
        self.assertEqual(classify(ok, shown, None), ('unported', '', 'map literal'))
        for stdout in (b'', b'unported: map literal at a:1:5\n', b'hi\r\nunported: map literal at a:1:5\r\n'):
            self.assertEqual(classify(ok, Action(argv, terminal | {'stdout': stdout}), None)[0], 'differs')
        for stderr in (b'', b'unported: \n', b'unported: map literal\n',
                       b'error: earlier diagnostic\nunported: map at a:1:5\n'):
            self.assertEqual(classify(ok, Action(argv, thin.fields | {'stderr': stderr}), None),
                             ('differs', 'stderr', f'expected a single refusal with exit 3, got {stderr!r}'))
        partial = Action(argv, thin.fields | {'stdout': b'error: earlier diagnostic\n'})
        self.assertEqual(classify(ok, partial, None)[0:2], ('differs', 'stdout'))
        self.assertEqual(classify(ok, Action(argv, thin.fields | {'exit': b'1'}), None)[0], 'differs')
        self.assertEqual(classify(named, named, None)[0], 'equal')
        for other in (b'error[unported]:\n', b'printed error[unported]: map\n',
                      b'error[wrong]: bad\nerror[unported]: map\n'):
            self.assertEqual(classify(ok, Action(argv, bad.fields | {'stdout': other}), None)[0], 'differs')
        self.assertEqual(classify(ok, Action(argv, {}, 'missing input from a prior action'), None)[0], 'differs')
        self.assertEqual(classify(ok, None, None)[0], 'differs')
        skipped = Action(['<kova>', 'run'], {}, 'host lacks /dev/full')
        self.assertEqual(classify(skipped, skipped, None)[0], 'reference-only skip')
        self.assertEqual(classify(skipped, None, None)[0], 'differs')

    def test_compares_rewrites_and_products_and_rejects_missing_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            roots = [Path(tmp) / side / 'case' for side in ('left', 'right')]
            for root in roots:
                for i, command in enumerate(('check', 'build')):
                    action = root / str(i)
                    (action / 'workspace').mkdir(parents=True)
                    (action / 'scratch').mkdir()
                    records = {'argv': json.dumps(['<kova>', command, '.']), 'exit': '0', 'stdout': '',
                               'stderr': '', 'bodies.tsv': 'checked-bodies\t3\n',
                               'workspace/main.kova': 'fn main() {}\n', 'label': 'fixture'}
                    if command == 'build':
                        (action / 'files').mkdir()
                        records['files/main'] = 'executable'
                    for name, text in records.items():
                        (action / name).write_text(text)
                (root / 'complete').write_text('2')
            def compare(command):
                return classify(*(actions(p)[command, 'fixture', 1] for p in roots), None)
            self.assertEqual(compare('build')[0], 'equal')
            (roots[1] / '1/files/main').write_text('excitable')
            self.assertEqual(compare('build')[:2], ('differs', 'bytes'))
            self.assertIn('byte 2', compare('build')[2])
            for file in ('stdout', 'stderr', 'scratch/result.txt', 'workspace/result.txt'):
                changed = roots[1] / '0' / file
                previous = changed.read_bytes() if changed.exists() else None
                changed.write_bytes(b'new')
                self.assertEqual(compare('check')[:2], ('differs', file))
                if previous is None:
                    changed.unlink()
                else:
                    changed.write_bytes(previous)
            (roots[1] / '0/workspace/main.kova').unlink()
            self.assertEqual(compare('check')[:2], ('differs', 'workspace/main.kova'))
            (roots[1] / '0/workspace').rmdir()
            with self.assertRaisesRegex(ValueError, 'missing workspace inventory'):
                actions(roots[1])
            (roots[0] / 'complete').write_text('3')
            with self.assertRaisesRegex(ValueError, 'incomplete'):
                actions(roots[0])

    def test_recorder_targets_the_open_action_even_for_separate_build_directories(self):
        with tempfile.TemporaryDirectory() as tmp:
            active = Path(tmp).resolve() / 'active'
            (active / 'bin').mkdir(parents=True)
            recorder = shutil.copy2(reference_cache.RECORDER, active / 'record')
            compiler = active / 'bin/kova'
            compiler.write_text('#!/bin/sh\nset -eu\n: > "$KOVA_INTERNAL_CHECKED_BODIES"\n'
                                'if [ -n "${KOVA_INTERNAL_RESULT_HASHES:-}" ]; then '
                                ': > "$KOVA_INTERNAL_RESULT_HASHES"; fi\n')
            compiler.chmod(0o755)
            case = active.parent / 'input/native/example'
            case.mkdir(parents=True)
            alias = active.parent / 'here'
            alias.symlink_to(case, target_is_directory=True)
            receipt = active / 'receipts/example'
            (receipt / '0').mkdir(parents=True)  # skipped action
            dev = active / 'tmpdir/cases/cases-4/tmp/dev-copy/example/a.kova'
            for i, (cwd, argv, image) in enumerate([
                (active, ['build', '--out-dir=.', dev], True),
                (active, ['build', '--out-dir=.', '--release', case], False),
                (case, ['run', '.', '--', '--release'], True),
                (case, ['test', '--sanitize=thread', '.'], False),
                (case, ['test', '--target=linux-arm64', '.'], False),
                (case, ['check', '.'], False),
            ], 1):
                action = receipt / str(i)
                action.mkdir()
                (action / 'label').write_text('fixture')
                env = {'PWD': str(alias)} if argv[0] == 'run' else {}
                subprocess.run([recorder, *argv], cwd=cwd, env=env, check=True)
                self.assertTrue((action / 'bodies.tsv').is_file())
                self.assertEqual((action / 'hashes').exists(), image)

    def test_check_capture_rejects_uncontained_or_truncated_results(self):
        import oracle

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            case = root / 'fixtures/example'
            case.mkdir(parents=True)
            source = case / 'main.kova'
            source.write_bytes(b'original')
            receipt = root / 'receipt'
            observer = oracle.check_observer([case], 1, inventory=True)
            with patch('case_watch.guarded', return_value=[(case, None)]), self.assertRaisesRegex(
                    ValueError, 'incomplete check capture: .*example'):
                oracle.collect(root / 'kova', root, observer, receipt)
            self.assertFalse(receipt.exists())
            (case / 'external').symlink_to(source)
            with self.assertRaisesRegex(ValueError, 'symlink leaves'):
                oracle.collect(root / 'kova', root, observer, receipt)
            (case / 'external').unlink()

            def truncated(jobs, cases, run):
                self.assertEqual((cases[0] / source.name).stat().st_mtime, int(oracle.EPOCH))
                path = root / 'active/receipts/example'
                (path / '0').mkdir(parents=True)
                (path / 'complete').write_text('2')
                yield cases[0], (None, {})

            with patch('case_watch.guarded', truncated):
                oracle.collect(root / 'kova', root, observer, receipt)
            with self.assertRaisesRegex(ValueError, 'incomplete action trace'):
                actions(receipt / case.name, checks_only=True)

    def test_silent_candidate_changes_fail_the_case(self):
        # Two encodings of mov %rdi,%rcx in the same emitted body. Neither
        # changes the program's result, nor does changing just the node digest.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            original = bytes.fromhex('4889f9884dd74883c102')
            altered = bytes.fromhex('488bcf884dd74883c102')
            header = b'checked-bodies\t3\n'
            body = b'body\t0\t726f6f74\t61\t0\t12\tfunction\tordinary\tchecked\t' + b'1' * 32 + b'\t'
            receipt = header + body + b'2' * 32 + b'\t-\t' + b'3' * 32 + b'\t-\t-\n'
            fragment = b'frag\thosted\t1:main\tkey' + (b'\t' + b'0' * 16) * 5 + b'\n'
            for side in ('reference', 'candidate'):
                case = root / side
                for i, command in enumerate(('build', 'check', 'run', 'test')):
                    action = case / str(i)
                    (action / 'workspace').mkdir(parents=True)
                    (action / 'scratch').mkdir()
                    (action / 'argv').write_text(json.dumps(['<kova>', command, '.']))
                    (action / 'label').write_text('fixture')
                    (action / 'exit').write_text('0')
                    (action / 'stdout').write_text('same output')
                    (action / 'stderr').touch()
                    (action / 'bodies.tsv').write_bytes(receipt)
                    if command != 'check':
                        (action / 'hashes').write_bytes(fragment)
                    if command == 'build':
                        (action / 'files').mkdir()
                        (action / 'files/status').write_bytes(original)
                (case / 'complete').write_text('4')

            def score():
                return list(case_rows(('absent', 'native/status'), actions(root / 'reference'),
                                      actions(root / 'candidate'), None))

            self.assertTrue(all(row[5] == 'equal' for row in score()))
            candidate = root / 'candidate'
            (candidate / '1/bodies.tsv').write_bytes(receipt[:-1])
            self.assertEqual(score()[1][5:7], ('differs', 'rows'))
            (candidate / '1/bodies.tsv').unlink()
            (candidate / '2/hashes').unlink()
            (root / 'reference/2/hashes').write_bytes(b'')
            rows = score()
            self.assertEqual(rows[2][5:7], ('unported', 'bytes'))
            write_reports(root / 'score.md', rows, 1)
            self.assertIn('| Cases | 1/1 cases | 0/1 cases |', (root / 'score.md').read_text())
            self.assertIn('| check | 1 | 0 | 1 |', (root / 'score.md').read_text())
            (root / 'reference/2/hashes').write_bytes(fragment)
            (candidate / '0/files/status').write_bytes(altered)
            (candidate / '1/bodies.tsv').write_bytes(receipt.replace(b'2' * 32, b'4' * 32))
            (candidate / '2/hashes').write_bytes(fragment.replace(b'0' * 16, b'9' * 16, 1))
            (candidate / '3/bodies.tsv').unlink()
            rows = score()
            self.assertEqual([row[5:7] for row in rows], [('differs', 'bytes'), ('differs', 'rows'),
                                                        ('differs', 'bytes'), ('unported', 'rows')])
            self.assertIn('byte 1', rows[0][7])
            write_reports(root / 'score.md', rows, 1)
            self.assertIn('0/1 cases', (root / 'score.md').read_text())
            (candidate / '3/hashes').unlink()
            self.assertEqual(score()[3][5:7], ('unported', 'bytes'))
            (root / 'reference/3/bodies.tsv').unlink()
            self.assertEqual(score()[3][5:7], ('differs', 'rows'))

    def test_reports_skip_only_for_named_reference_prerequisite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            left, right = root / 'ref', root / 'cand'
            path = root / 'fixtures/dir/case'
            for receipt in (left, right):
                receipt.mkdir()
                (receipt / 'summary.json').write_text(json.dumps([{'case': 'not-run'}, {'case': 'needs a tool'}, [0, 1]]))
            with patch('cases_runner.oracle.CASES', root / 'fixtures'):
                rows = list(compare_cases([path], [left, right], 'absent'))
                (left / 'case').mkdir()
                bad = list(compare_cases([path], [left, right], 'absent'))
            self.assertEqual(rows[0][5:8], ('reference-only skip', '', 'needs a tool'))
            self.assertEqual(bad[0][5:7], ('differs', 'trace'))
            output = root / 'score.md'
            write_reports(output, rows, 1)
            self.assertIn('0/1 cases', output.read_text())
            with output.with_suffix('.tsv').open(newline='') as f:
                self.assertEqual(next(iter(csv.DictReader(f, delimiter='\t')))['detail'], 'needs a tool')

    def test_refused_edit_makes_later_actions_in_that_copy_incomparable(self):
        old, new = {'workspace/main.kova': b'keep(s)'}, {'workspace/main.kova': b'keep(own s)'}
        refused = {'exit': b'3', 'stdout': b'', 'stderr': b'unported: check option at .\n'}

        def act(command, fields, files, skip=''):
            return Action(['<kova>', *command.split()], {} if skip else fields | files, skip)

        def rows(candidate):
            reference = {('test', 'default', 1): act('test', {'exit': b'0'}, old),
                         ('check', '--apply', 1): act('check --apply', {'exit': b'0'}, new),
                         ('check', 'check', 1): act('check', {'exit': b'0'}, new),
                         ('check', 'fresh', 1): act('check', {'exit': b'1'}, old),
                         ('check', 'fresh', 2): act('check', {'exit': b'1'}, old)}
            for fields in [*reference.values(), *candidate.values()]:
                fields.fields.update({'stdout': b'', 'stderr': b''} | fields.fields if fields.fields else {})
            return [row[5:8] for row in case_rows(('absent', 'c'), reference, candidate, None)]

        candidate = {('test', 'default', 1): act('test', {}, {}, 'candidate lacks command'),
                     ('check', '--apply', 1): act('check --apply', refused, old),
                     ('check', 'check', 1): act('check', {'exit': b'1'}, old),
                     ('check', 'fresh', 1): act('check', {'exit': b'1'}, old),
                     ('check', 'fresh', 2): act('check', {'exit': b'0'}, old)}
        # Once both copies agree again, a difference is the candidate's.
        self.assertEqual([row[0] for row in rows(candidate)], ['unported', 'unported', 'unported', 'equal', 'differs'])
        self.assertIn('refused `--apply`', rows(candidate)[2][2])
        # A skipped action keeps the files the candidate had: the copies disagree after it.
        candidate[('test', 'default', 1)] = act('test', {'exit': b'0'}, old)
        candidate[('check', '--apply', 1)] = act('check --apply', {}, {}, 'candidate lacks command')
        self.assertEqual([row[0] for row in rows(candidate)], ['equal', 'unported', 'unported', 'equal', 'differs'])
        # A candidate that ran and wrote other files differs itself; so may what follows.
        candidate[('check', '--apply', 1)] = act('check --apply', {'exit': b'0'}, old)
        self.assertEqual([row[0] for row in rows(candidate)], ['equal', 'differs', 'differs', 'equal', 'differs'])

    def test_input_a_refused_action_never_wrote_is_not_a_difference(self):
        ok = {'exit': b'0', 'stdout': b'1: a\n', 'stderr': b''}
        refused = {'exit': b'1', 'stdout': b'', 'stderr': b'a:1:5: error[unported]: map literal\n'}
        run = ['<kova>', 'run']
        reference = {('run', 'write', 1): Action(run, ok), ('run', 'read', 1): Action(run, ok)}
        missing = Action(run, {}, 'missing input from a prior action')

        def rows(writer):
            return [row[5:8] for row in case_rows(('absent', 'c'), reference, {('run', 'write', 1): writer,
                                                                              ('run', 'read', 1): missing}, None)]

        self.assertEqual(rows(Action(run, refused)), [('unported', '', 'map literal'),
                                                      ('unported', '', 'input not written by the refused `write`')])
        # A writer that ran and wrote nothing: the missing input is the candidate's difference.
        self.assertEqual([row[0] for row in rows(Action(run, ok))], ['equal', 'differs'])

    def test_files_a_refused_action_never_wrote_are_not_a_difference(self):
        ok = {'exit': b'0', 'stdout': b'', 'stderr': b'', 'workspace/main.kova': b'main'}
        refused = ok | {'exit': b'1', 'stderr': b'a:1:5: error[unported]: map literal\n'}
        copy = {'scratch/copy.txt': b'a\n'}

        def rows(candidate, reference=None):
            reference = reference or {('test', 'default', 1): ok, ('run', 'write', 1): ok | copy,
                                      ('check', 'check', 1): ok | copy}
            a, b = ({k: Action(['<kova>', k[0]], v) for k, v in side.items()} for side in (reference, candidate))
            return [row[5:8] for row in case_rows(('absent', 'c'), a, b, None)]

        candidate = {('test', 'default', 1): ok, ('run', 'write', 1): refused, ('check', 'check', 1): ok}
        self.assertEqual(rows(candidate), [('equal', '', ''), ('unported', '', 'map literal'),
                                           ('unported', '', 'files not written by the refused `write`')])
        # So does a candidate that ran no action before (`--candidate-commands check`).
        lacks = {k: Action(['<kova>', k[0]], {}, 'candidate lacks command') for k in candidate if k[0] != 'check'}
        reference = {k: Action(['<kova>', k[0]], ok | (copy if k[0] != 'test' else {})) for k in candidate}
        self.assertEqual([row[5:8] for row in case_rows(('absent', 'c'), reference, lacks | {
            ('check', 'check', 1): Action(['<kova>', 'check'], ok)}, None)][2],
            ('unported', '', 'files not written by the refused `write`'))
        # Anything else that differs is the candidate's: streams, other files, files that differed before.
        self.assertEqual(rows(candidate | {('check', 'check', 1): ok | {'exit': b'1'}})[2][:2], ('differs', 'exit'))
        self.assertEqual(rows(candidate | {('check', 'check', 1): ok | {'workspace/main.kova': b'x'}})[2][0],
                         'differs')
        before = {('test', 'default', 1): ok | copy, ('run', 'write', 1): ok | copy, ('check', 'check', 1): ok | copy}
        self.assertEqual([row[0] for row in rows(candidate, before)], ['differs', 'unported', 'differs'])
        # A writer that ran and wrote nothing: the missing file is the candidate's difference.
        self.assertEqual([row[0] for row in rows(candidate | {('run', 'write', 1): ok})],
                         ['equal', 'differs', 'differs'])

    def test_no_crash_requires_completed_checks_and_well_formed_refusals(self):
        fields = {'exit': b'1', 'stdout': b'a:1:1: error[unknown-name]: no such name\n', 'stderr': b''}
        self.assertFalse(check_health(fields))
        for status in (b'SIGABRT', b'signal 9', b'134', b'-1'):
            self.assertIn('crashed', check_health(fields | {'exit': status}))
        self.assertIn('crashed', check_health(fields | {'stderr': b'panic: unexpected\n'}))
        self.assertIn('malformed', check_health(fields | {'exit': b'3'}))
        self.assertIn('malformed', check_health(fields | {'stderr': b'unported: bad at site\n'}))
        self.assertFalse(check_health({'exit': b'3', 'stdout': b'', 'stderr': b'unported: valid at site\n'}))
        inventory = inventory_reader()
        bodies = b'kova-inventory\tbodies\t\tMA==\n'
        self.assertIn('did not finish', check_health(fields | {'stderr': bodies}, inventory))
        end = b'kova-inventory\tend\t\tMQ==\n'
        self.assertEqual(check_health(fields | {'stderr': bodies + end}, inventory), '')

    def test_case_list_selects_exact_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wanted = root / 'subject/example'
            wanted.mkdir(parents=True)
            (root / 'another/example_extra').mkdir(parents=True)
            listing = root / 'cases.txt'
            listing.write_text('subject/example\n\n')
            output = root / 'score.md'
            argv = ['cases_runner.py', str(listing), str(listing), '--cases', str(listing),
                    '--output', str(output), '--delegated']
            with patch('cases_runner.oracle.CASES', root), patch('sys.argv', argv), patch(
                    'cases_runner.sweep', return_value=([], [], 0)) as observe:
                main()
                self.assertEqual(observe.call_args.args[1], [wanted])
                listing.write_text('subject/missing\n')
                with patch('sys.stderr'), self.assertRaises(SystemExit):
                    main()

    def test_case_cap_spares_the_fast_ratchet_and_its_full_crash_coverage(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for i in range(301):
                (root / f'subject/case_{i:03}').mkdir(parents=True)
            listing = root / 'cases.txt'
            listing.write_text(''.join(f'subject/case_{i:03}\n' for i in range(301)))
            common = ['cases_runner.py', str(listing), str(listing), '--delegated']
            env = {k: v for k, v in os.environ.items() if k != 'KOVA_SELFHOST_SWEEP'}
            with patch('cases_runner.oracle.CASES', root), patch.dict('os.environ', env, clear=True), patch(
                    'cases_runner.command_ratchet', return_value={('subject/case_000', 'check', 'default')}), patch(
                    'cases_runner.sweep', return_value=([], [], 0)) as observe:
                # An ad hoc selection over the cap still needs the train.
                with patch('sys.argv', [*common, '--cases', str(listing), '--output', str(root / 's.md')]), \
                        patch('sys.stderr'), self.assertRaises(SystemExit):
                    main()
                observe.assert_not_called()
                # The fast lane's ratchet keeps crash coverage over every case, outside the train too.
                with patch('sys.argv', [*common, '--candidate-commands=check', '--ratchet', '--no-crash']):
                    main()
                self.assertEqual(len(observe.call_args.args[2]), 301)

    def test_reference_cache_reuses_the_trace_but_always_runs_the_candidate(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            case = root / 'fixtures/subject/example'
            case.mkdir(parents=True)
            (case / 'main.kova').write_text('input')
            binary = root / 'kova'
            binary.write_bytes(b'compiler')
            args = SimpleNamespace(reference=binary, candidate=binary, runner=binary, scratch=root, ratchet=False,
                                   reference_cache=root / 'cache', sidecars='absent', jobs=1, candidate_commands='check')
            visits = []

            def install(src, target, _):
                target.mkdir()
                return Path(shutil.copyfile(src, target / 'kova'))

            def case_observer(_runner, paths, _jobs, _boundary, env):
                def observe(side, _):
                    visits.append('candidate' if 'KOVA_CASE_TRACE_REFERENCE' in env else 'reference')
                    receipt = side.runtime / 'receipts'
                    trace = receipt / paths[0].name
                    action = trace / '0'
                    (action / 'workspace').mkdir(parents=True)
                    (action / 'scratch').mkdir()
                    (trace / 'complete').write_text('1')
                    (trace / 'run-eligible').write_text('1')
                    work = side.runtime / f'tmpdir/cases/cases-{len(visits)}'
                    (action / 'argv').write_text(json.dumps(['<kova>', 'check', str(work / 'main.kova')]))
                    (action / 'label').write_text('default check')
                    (action / 'exit').write_text('0')
                    (action / 'stdout').write_text(f'{side.exe}\n{work}/result\n')
                    (action / 'stderr').touch()
                    (action / 'bodies.tsv').write_bytes(b'checked-bodies\t3\n')
                    (action / 'workspace/main.kova').write_bytes(b'check wrote these bytes\0')
                    (receipt / 'summary.json').write_text(json.dumps([{paths[0].name: 'pass'}, {}, [1, 2]]))
                return observe

            with patch('cases_runner.oracle.CASES', root / 'fixtures'), patch(
                    'cases_runner.oracle.install', install), patch('cases_runner.oracle.check_installed'), patch(
                    'cases_runner.oracle.case_observer', case_observer), patch(
                    'reference_cache.environment_inputs', return_value=['env']) as environment:
                def run():
                    rows, failures, _ = sweep(args, [case])
                    self.assertEqual(rows[0][5], 'equal', rows)
                    self.assertEqual(failures, [])

                run()
                run()
                self.assertEqual(visits, ['reference', 'candidate', 'candidate'])
                (case / 'main.kova').write_text('changed')
                run()
                environment.return_value = ['changed env']
                run()
                binary.write_bytes(b'new compiler')
                run()
                self.assertEqual(visits[3:], ['reference', 'candidate'] * 3)
            self.assertFalse(reference_cache.relocatable([str(root / 'scratch').encode()], root))
            entries = [entry for entry in args.reference_cache.glob('*/*') if entry.is_dir()]
            self.assertEqual(len(entries), 4)
            winner = entries[0]
            reference_cache.publish(winner, entries[1], root, [3, 4])
            self.assertEqual(json.loads((winner / 'cache.json').read_text())[1], [1, 2])

    def test_last_cache_reader_evicts_old_installs_and_case_versions(self):
        with tempfile.TemporaryDirectory() as tmp, patch('reference_cache.MAX_INSTALLS', 1), patch(
                'reference_cache.MAX_CASES', 1):
            store = Path(tmp)
            old, current = (store / ('traces-' + digit * 64) for digit in '01')
            with reference_cache.lease(store):
                old.mkdir()
                os.utime(old, (1, 1))
                with reference_cache.lease(store):
                    current.mkdir()
                    (current / 'a').mkdir()
                    (current / 'b').mkdir()
                    (current / '.trace-interrupted').mkdir()
                self.assertTrue(old.exists())
                self.assertTrue((current / 'a').exists())
            self.assertFalse(old.exists())
            self.assertEqual(len(list(current.iterdir())), 1)

    def test_warm_array_ratchet_pins_both_receipts_even_on_convergence(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        key = ('memory/dev_array_init_stack', 'check', 'format check', 2)
        argv = ['<kova>', 'check', 'main.kova']
        fields = {'exit': b'0', 'stdout': b'', 'stderr': b''}
        sides = [Action(argv, fields.copy(), trace=root / name) for name in ('zig', 'kova')]
        left, right = [side.trace / 'bodies.tsv' for side in sides]
        for side in sides:
            side.trace.mkdir()
            shutil.copyfile(Path(__file__).with_name(f'dev_array_init_stack.{side.trace.name}.tsv'),
                            side.trace / 'bodies.tsv')

        def verdict(occurrence=2, ratchet=True):
            actions = [{(*key[1:3], occurrence): side} for side in sides]
            row, = case_rows(('absent', key[0]), *actions, None, ratchet=ratchet)
            return row[5:7]

        self.assertIn(key, command_ratchet(Path(__file__).resolve().parents[2]))
        self.assertEqual(verdict(), ('equal', ''))
        self.assertEqual(verdict(1), ('differs', 'rows'))
        self.assertEqual(verdict(ratchet=False), ('differs', 'rows'))
        sides[1].fields['exit'] = b'1'
        self.assertEqual(verdict(), ('differs', 'exit'))
        sides[1].fields['exit'] = b'0'
        for path in (left, right):
            original = path.read_bytes()
            path.write_bytes(original + b'event\textra\n')
            self.assertEqual(verdict(), ('differs', 'rows'))
            path.write_bytes(original)
        right.write_bytes(left.read_bytes())
        self.assertEqual(verdict(), ('differs', 'rows'))
        right.write_bytes(b'receipt unported: zig:checker/check_cache.zig:Cache.lookup\n')
        self.assertEqual(verdict(), ('differs', 'rows'))
        right.unlink()
        self.assertEqual(verdict(), ('differs', 'rows'))

    def test_ratchet_rejects_unported_and_vanished_actions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file = root / 'tools/selfhost/cases-ratchet.tsv'
            file.parent.mkdir(parents=True)
            file.write_text('# heading\nsubject/name\tcheck\tformat check\t2\n')
            keys = command_ratchet(root)
            key, = keys
            self.assertFalse(list(ratchet_failures(keys, [('absent', *key, 'equal', '', '')])))
            self.assertFalse(list(ratchet_failures(keys, [('absent', *key, 'unported', 'rows', 'no dump')])))
            self.assertIn('differs: rows', next(ratchet_failures(keys, [('absent', *key, 'differs', 'rows', '')])))
            self.assertIn('missing', next(ratchet_failures(keys, [])))
            self.assertIn('unported', next(ratchet_failures(keys, [('absent', *key, 'unported', '', 'reason')])))
            self.assertIn('differs: stderr', next(ratchet_failures(keys, [('absent', *key, 'differs', 'stderr', '')])))
            file.write_text(file.read_text() + file.read_text())
            with self.assertRaisesRegex(ValueError, 'duplicate'):
                command_ratchet(root)


BODIES = b'kova-inventory\tbodies\t\tMA==\n'
INVENTORY_OK = BODIES + b'kova-inventory\tend\t\tMA==\n'


class CheckContract(unittest.TestCase):
    def prepare(self, name='modules/dev_unused_imports'):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.case = shutil.copytree(oracle.CASES / name, root / 'input' / name)
        self.trace = root / self.case.name
        self.keys = {k for k in command_ratchet(oracle.ROOT) if k[0] == name}
        self.expected = vectors.examples()[name]
        self.bindings = vectors.BINDINGS | {'fixture': vectors.FIXTURES[name]}
        # Synthetic traces for mutation tests. Spell the arguments independently
        # of the planner, including the two identical release invocations.
        args = {
            'modules/dev_unused_imports': [['.'], ['--release', '.'], ['.'], ['.']],
            'modules/check_declarations': [['--release', '.'], ['--release', '.'], ['--internal-format-probe', '.']],
            'memory/dev_array_init_stack': [['main.kova'], ['main.kova']],
            'expressions/vector_in_interpolation': [['--release', 'shown.test.kova'],
                                                    ['--internal-format-probe', 'shown.test.kova']],
        }
        for i, (expected, argv) in enumerate(zip(self.expected, args[name], strict=True)):
            action = self.trace / str(i)
            shutil.copytree(self.case, action / 'workspace')
            (action / 'scratch').mkdir()
            (action / 'argv').write_text(json.dumps(['<kova>', 'check', *argv]))
            (action / 'label').write_text(expected.label)
            for field in ('exit', 'stdout', 'stderr'):
                (action / field).write_bytes(getattr(expected, field))
            (action / 'bodies.tsv').write_bytes(expected.rows)
        (self.trace / 'complete').write_text(str(len(self.expected)))

    def validate(self, **options):
        contract.validate(self.case, self.keys, self.trace, self.bindings, self.expected,
                          **({'setup': vectors.SOURCE, 'sidecars': []} | options))

    def test_only_a_refused_body_may_lack_its_tree(self):
        # Real receipts of one case: the reference's from the baseline, and the checker's, which keeps nothing of the two bodies it refuses.
        name = 'c-abi/err_c_packed_place_result'
        with (frozen.DATA / 'checks.tsv').open(newline='') as file:
            recorded = {r['label']: r for r in csv.DictReader(file, delimiter='\t', quoting=csv.QUOTE_NONE) if r['case'] == name}
        values, said = frozen.streams(), recorded['default check']
        reference = values[recorded['format probe']['bodies']]
        observed = contract.runner.checked_rows(vectors.rows('refused-probe'))
        errors = contract.error_places(oracle.CASES / name, [contract.Expectation(
            'default check', 1, b'', b'1', values[said['stdout']], values[said['stderr']], {})])

        def same(observed, errors=errors):
            left, right = contract.without_refused(reference, observed, errors)
            return left == right

        def edit(change):
            return b'\n'.join(b'\t'.join(change(line.split(b'\t'))) for line in observed.split(b'\n'))
        self.assertNotEqual(reference, observed)
        self.assertTrue(same(observed))
        bare = next(line.split(b'\t') for line in observed.split(b'\n') if contract.NO_TYPES + b'\t' in line and line.startswith(b'body\t1'))
        # `same`, at 10, is accepted: it may lack neither its tree nor what it resolved.
        self.assertFalse(same(edit(lambda row: row[:9] + bare[9:] if row[0] == b'body' and row[4] == b'10' else row)))
        self.assertFalse(same(edit(lambda row: row[:9] + contract.RESOLVED_NOTHING if row[0] == b'event' and row[5] == b'10' and row[9] == b'resolve' else row)))
        # A refused body with another tree, with another status, or that the reference has no error in.
        self.assertFalse(same(edit(lambda row: [*row[:9], b'1' * 32, *row[10:]] if row[0] == b'body' and row[4] == b'126' else row)))
        self.assertFalse(same(edit(lambda row: [*row[:8], b'deferred', *row[9:]] if row[:2] == bare[:2] and row[4] == b'126' else row)))
        self.assertFalse(same(observed, {}))

    def test_reviewed_vectors_and_warm_exception(self):
        for name in vectors.FIXTURES:
            with self.subTest(name=name):
                self.prepare(name)
                self.validate(reference=True)
                if name == 'memory/dev_array_init_stack':
                    with self.assertRaisesRegex(ValueError, 'rows'):
                        self.validate()
                    path = self.trace / '1/bodies.tsv'
                    path.unlink()
                    with self.assertRaisesRegex(ValueError, 'bodies.tsv'):
                        self.validate()
                    path.write_bytes((vectors.HERE / 'dev_array_init_stack.kova.tsv').read_bytes())
                    with self.assertRaisesRegex(ValueError, 'rows'):
                        self.validate(reference=True)
                self.validate()

    def test_prerequisite_state_not_stream_equality(self):
        self.prepare('expressions/vector_in_interpolation')
        (self.trace / '0/stdout').write_bytes(b'not ratcheted')
        self.validate()
        with self.assertRaisesRegex(ValueError, 'stdout'):
            self.validate(reference=True)
        (self.trace / '0/scratch/leftover').mkdir()
        with self.assertRaisesRegex(ValueError, 'scratch/leftover'):
            self.validate()
        self.keys = set()
        self.expected = []
        self.validate()
        (self.trace / '0/exit').write_bytes(b'3')
        (self.trace / '0/stderr').write_bytes(b'unported: call at a:1:1\n')
        with self.assertRaisesRegex(ValueError, 'malformed check refusal'):
            self.validate()

    def test_only_missing_candidate_rows_can_pass(self):
        self.prepare()
        path = self.trace / '3/bodies.tsv'
        path.unlink()
        self.validate()
        with self.assertRaisesRegex(ValueError, 'bodies.tsv'):
            self.validate(reference=True)
        path.write_bytes(b'receipt unported: zig:check.zig:call\n')
        self.validate()
        (self.trace / '3/stderr').write_bytes(b'\x00')
        with self.assertRaisesRegex(ValueError, 'stderr'):
            self.validate()
        (self.trace / '3/stderr').write_bytes(b'')
        for data in (b'checked-bodies\t3\n', b'receipt unported: zig:check.zig:call\npartial\n'):
            path.write_bytes(data)
            with self.assertRaises(ValueError):
                self.validate()

    def test_reject_malformed_or_extra_trace_entries(self):
        self.prepare()
        action = self.trace / '0'
        for path in (self.trace / '4', action / 'skip', action / 'redirect'):
            path.touch()
            with self.assertRaisesRegex(ValueError, 'unexpected trace entry'):
                self.validate()
            path.unlink()
        rows = action / 'bodies.tsv'
        rows.unlink()
        rows.symlink_to(vectors.HERE / 'check_vectors/unused-dev.tsv')
        with self.assertRaisesRegex(ValueError, 'unexpected trace entry'):
            self.validate()
        rows.unlink()
        (action / 'argv').write_text('{"<kova>": 0, "check": 0, ".": 0}')
        with self.assertRaisesRegex(ValueError, 'argv array'):
            self.validate()

    def test_reject_missing_extra_or_reordered_vectors(self):
        self.prepare()
        expected = self.expected
        for self.expected in (expected[:-1], expected + expected[-1:], expected[::-1]):
            with self.assertRaisesRegex(ValueError, 'ordered vectors'):
                self.validate()

    def test_order_multiplicity_and_exact_argv(self):
        self.prepare('modules/check_declarations')
        first, second = self.trace / '0/label', self.trace / '1/label'
        first.write_text('default check')
        second.write_text('check')
        with self.assertRaisesRegex(ValueError, 'ordered checks'):
            self.validate()
        first.write_text('check')
        with self.assertRaisesRegex(ValueError, 'ordered checks'):
            self.validate()
        second.write_text('default check')
        (self.trace / '1/argv').write_text('["<kova>","check","."]')
        with self.assertRaisesRegex(ValueError, 'argv'):
            self.validate()
        shutil.rmtree(self.trace / '2')
        (self.trace / 'complete').write_text('2')
        with self.assertRaisesRegex(ValueError, 'ordered checks'):
            self.validate()

    def test_cached_reference_still_owes_unratcheted_checks(self):
        self.prepare('expressions/vector_in_interpolation')
        receipt = self.trace.parent
        (receipt / 'summary.json').write_text(json.dumps([{self.case.name: 'pass'}, {}, [0, 0]]))
        cached = self.trace.rename(receipt / 'cached')
        (cached / 'cache.json').write_text('["/cold", [0, 0]]')
        self.trace.symlink_to(cached)
        with patch('cases_runner.X86_LINUX', True):
            self.assertEqual(check_receipts([self.case], receipt), (2, []))
            (cached / '0/exit').write_bytes(b'SIGSEGV')
            with self.assertRaisesRegex(ValueError, 'crashed'):
                check_receipts([self.case], receipt)
            shutil.rmtree(cached / '0')
            (cached / '1').rename(cached / '0')
            (cached / 'complete').write_text('1')
            with self.assertRaisesRegex(ValueError, 'ordered checks'):
                check_receipts([self.case], receipt)

    def test_inventory_checks_every_occurrence_and_justifies_skips(self):
        self.prepare('expressions/vector_in_interpolation')
        receipt = self.trace.parent
        skipped = self.case.with_name('other_host')
        skipped.mkdir()
        (skipped / 'needs.txt').write_text('targets: macos-arm64\n')
        reason = 'the build is for `linux-x86_64`, not `macos-arm64`, which its `needs.txt` names; expected.txt kept'
        paths = [self.case, skipped]
        statuses = {self.case.name: 'pass', skipped.name: 'not-run'}
        summary = receipt / 'summary.json'
        summary.write_text(json.dumps([statuses, {skipped.name: reason}, [0, 0]]))
        for index in ('0', '1'):
            (self.trace / index / 'stderr').write_bytes(INVENTORY_OK)

        def validate():
            qualification.validate(paths, receipt, inventory=True)

        with patch('builtins.print'):
            validate()
            first, second = self.trace / '0', self.trace / '1'
            first.rename(receipt / 'saved')
            second.rename(first)
            (self.trace / 'complete').write_text('1')
            with self.assertRaisesRegex(ValueError, 'ordered checks'):
                validate()
            (receipt / 'saved').rename(second)
            (self.trace / 'complete').write_text('2')
            with self.assertRaisesRegex(ValueError, 'ordered checks'):
                validate()
        summary.write_text(json.dumps([statuses, {skipped.name: reason.replace('macos', 'linux')}, [0, 0]]))
        with self.assertRaisesRegex(ValueError, 'wrong skips'):
            validate()

    def test_inventory_cannot_hide_crash_or_partial_refusal(self):
        gap = b'kova-inventory\tgap\tc2l0ZQ==\tZ2Fw\n'
        end = BODIES + b'kova-inventory\tend\t\tMw==\n'
        fields = {'exit': b'3', 'stdout': b'', 'stderr': gap + end}
        reader = qualification.check_inventory.completed
        self.assertFalse(check_health(fields, reader))
        for change in ({'exit': b'SIGABRT'}, {'stdout': b'partial'}, {'stderr': gap}, {'stderr': end},
                       {'stderr': b'panic: broken\n' + gap + end}, {'stderr': gap + end + end},
                       {'stderr': gap + end.rstrip()}, {'stderr': gap + end + b'partial\n'},
                       {'stderr': gap + end.removeprefix(BODIES)}, {'stderr': b'unported: partial\n' + gap + end}):
            self.assertTrue(check_health(fields | change, reader), change)

    def test_baseline_capture_uses_only_decisions_and_candidate_for_both_passes(self):
        self.prepare('expressions/vector_in_interpolation')
        name = 'expressions/vector_in_interpolation'
        root = self.trace.parent
        candidate = image_writer(root / 'kova')
        args = SimpleNamespace(candidate=candidate, scratch=root, qualify='baseline-python', jobs=1)
        frozen_case = frozen.load(root)[name]
        all_paths = [self.case, shutil.copytree(self.case, self.case.with_name('unratcheted'))]
        visits = []

        live = {'KOVA_SELFHOST_STD_SOURCE': 'live', 'KOVA_SELFHOST_STD_PREFIX': 'prefix',
                'KOVA_SELFHOST_RUNTIME_ID': 'ab' * 32}

        def observer(paths, jobs, *, candidate_inputs, reference=None, inventory=False):
            self.assertEqual(paths, all_paths if inventory else [self.case])
            if inventory:
                self.assertIsNone(reference)
                self.assertEqual(candidate_inputs, live)
            else:
                self.assertNotIn('KOVA_INTERNAL_NO_STD_PREFIX_IMAGE', candidate_inputs)
                std = Path(candidate_inputs['KOVA_SELFHOST_STD_SOURCE'])
                image = Path(candidate_inputs['KOVA_SELFHOST_STD_PREFIX'])
                self.assertEqual(image.read_text(), f'{std} {live["KOVA_SELFHOST_RUNTIME_ID"]}\n')
                self.assertEqual(len(image.with_name('std.inputs').read_bytes()), 64)
                self.assertEqual(std, reference.parent / 'lib/std')
                self.assertTrue((std / 'slice.kova').is_file())
                self.assertEqual((reference / self.case.name / 'run-eligible').read_bytes(), b'1')

            def capture(side, _):
                visits.append(inventory)
                self.assertEqual(side.exe.name, 'kova')
                receipt = side.runtime / 'receipts'
                receipt.mkdir()
                for path in paths:
                    trace = shutil.copytree(self.trace, receipt / path.name)
                    if inventory:
                        for index in ('0', '1'):
                            (trace / index / 'stderr').write_bytes(INVENTORY_OK)
                (receipt / 'summary.json').write_text(json.dumps([{p.name: 'pass' for p in paths}, {}, [0, 0]]))
            return capture

        with (patch.object(oracle, 'CASES', self.case.parents[1]), patch.object(frozen, 'load', return_value={name: frozen_case}),
              patch.object(qualification.runner, 'bootstrap_inputs', return_value=live.copy()),
              patch.object(oracle, 'check_observer', observer), patch.object(reference_cache, 'lease', side_effect=AssertionError)):
            rows, failures, _ = qualification.qualify(args, [self.case], all_paths, self.keys)
            self.assertEqual(visits, [False, True])
            self.assertEqual(failures, [])
            self.assertEqual([row[1:6] for row in rows], [(name, 'check', 'format probe', 1, 'equal')])
            with patch.object(frozen, 'load', side_effect=ValueError('corrupt baseline')), self.assertRaisesRegex(
                    ValueError, 'corrupt baseline'):
                qualification.qualify(args, [self.case], all_paths, self.keys)
            self.assertEqual(visits, [False, True])

    def test_std_image_is_bound_to_its_sources_and_writer(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            std = root / 'std'
            (std / 'a').mkdir(parents=True)
            for name, text in (('b.kova', 'b'), ('a/z.c', 'z'), ('a.kova', 'a')):
                (std / name).write_text(text)
            build = 'cd' * 32

            def record(name, writer='cat "$KOVA_SELFHOST_STD_SOURCE/b.kova" >"$2"'):
                candidate = image_writer(root / f'{name}-kova', writer)
                with patch.dict(os.environ, KOVA_SELFHOST_STD_PREFIX='foreign', KOVA_SELFHOST_STD_SNAPSHOT='foreign',
                                KOVA_INTERNAL_NO_STD_PREFIX_IMAGE='1'):
                    image = qualification.std_image(candidate, std, root / name, build)
                return image.read_text(), (image.with_name('std.inputs')).read_bytes()

            # Names sort as bytes of the whole relative path, as the compiler sorts them.
            fields = b'kova store/v2', bytes.fromhex(build), b'std inputs', b'1', b'a.kova', b'a', b'a/z.c', b'z', b'b.kova', b'b'
            digest = hashlib.sha256(b''.join(len(f).to_bytes(8, 'little') + f for f in fields)).digest()
            self.assertEqual(record('first'), ('b', bytes.fromhex(build) + digest))
            (std / 'a/z.c').write_text('changed')
            self.assertNotEqual(record('changed')[1][32:], digest)
            clean = 'test -z "$KOVA_SELFHOST_STD_PREFIX$KOVA_SELFHOST_STD_SNAPSHOT$KOVA_INTERNAL_NO_STD_PREFIX_IMAGE"'
            self.assertEqual(record('clean', f'{clean} && echo ok >"$2"')[0], 'ok\n')
            with self.assertRaisesRegex(ValueError, 'no std declarations image'):
                record('empty', ': >"$2"')
            with self.assertRaises(subprocess.CalledProcessError):
                record('failed', 'exit 1')

    def test_stale_inputs(self):
        self.prepare()
        with self.assertRaisesRegex(ValueError, 'sidecars'):
            self.validate(sidecars=['std-prefix.image'])
        with self.assertRaisesRegex(ValueError, 'setup'):
            self.validate(setup=vectors.SOURCE | {'runner': 'other'})
        with patch.dict(self.bindings, schema='other'), self.assertRaisesRegex(ValueError, 'schema'):
            self.validate()
        with (self.case / 'src/answer.kova').open('ab') as file:
            file.write(b'\n')
        with self.assertRaisesRegex(ValueError, 'fixture'):
            self.validate()

    def test_second_edit_mode_link_empty_directory_and_removal(self):
        from dataclasses import replace

        self.prepare()
        workspace = self.trace / '3/workspace'
        file = workspace / 'src/answer.kova'
        file.write_bytes(b'second rewrite')
        with self.assertRaisesRegex(ValueError, 'format check.*2.*answer.kova'):
            self.validate()
        edited = self.trace.parent / 'edited'
        shutil.copy2(file, edited)
        (workspace / 'tests.txt').unlink()
        (workspace / 'empty').mkdir(mode=0o755)
        (workspace / 'link').symlink_to('src/answer.kova')
        self.expected[-1] = replace(self.expected[-1], changes={
            'workspace/src/answer.kova': edited, 'workspace/tests.txt': None,
            'workspace/empty': 0o755, 'workspace/link': b'src/answer.kova',
        })
        self.validate()
        file.chmod(0o600)
        with self.assertRaisesRegex(ValueError, 'mode'):
            self.validate()
        file.chmod(0o644)
        (workspace / 'empty').chmod(0o700)
        with self.assertRaisesRegex(ValueError, 'workspace/empty'):
            self.validate()
        (workspace / 'empty').chmod(0o755)
        (workspace / 'link').unlink()
        (workspace / 'link').symlink_to('src/answer.test.kova')
        with self.assertRaisesRegex(ValueError, 'workspace/link'):
            self.validate()


class CheckBaseline(unittest.TestCase):
    def test_covers_ratchet_and_matches_reviewed_examples(self):
        root = Path('/cold')
        cases = frozen.load(root)
        self.assertEqual(len(cases), 550)
        self.assertEqual(sum(len(case.required) for case in cases.values()), 602)
        self.assertEqual(sum(len(case.expectations) for case in cases.values()), 602 + 489)
        self.assertEqual(sum(case.run_eligible for case in cases.values()), 301)
        for name, expected in vectors.examples().items():
            self.assertEqual(cases[name].expectations, expected)
        for step in cases['effects/files_cwd'].expectations:
            self.assertEqual(step.changes, {'scratch/here': b'/cold/input/effects/files_cwd'})

    def test_rejects_wrong_producer_stale_input_and_schedule_drift(self):
        name = 'modules/check_declarations'
        with (frozen.DATA / 'checks.tsv').open() as file:
            rows = [r for r in csv.DictReader(file, delimiter='\t', quoting=csv.QUOTE_NONE) if r['case'] == name]
        keys = {key for key in command_ratchet(oracle.ROOT) if key[0] == name}
        values = {r['bodies']: e.rows for r, e in zip(rows, vectors.examples()[name], strict=True)}
        values['-'] = b''

        def read(items):
            frozen.read_case(name, keys, items, values, Path('/cold'))

        read(rows)
        with patch.dict(frozen.SOURCE, compiler='other'), self.assertRaisesRegex(ValueError, 'setup'):
            read(rows)
        with self.assertRaisesRegex(ValueError, 'fixture'):
            read([rows[0] | {'fixture': 'stale'}, *rows[1:]])
        with self.assertRaisesRegex(ValueError, 'disagrees'):
            read([rows[0] | {'test_exit': '1'}, *rows[1:]])
        for bad in (rows[:-1], rows + rows[:1], rows[::-1]):
            with self.assertRaises(ValueError):
                read(bad)

    def test_only_the_expected_text_may_change(self):
        case = shutil.copytree(oracle.CASES / 'modules/check_declarations', Path(self.enterContext(tempfile.TemporaryDirectory())) / 'modules/check_declarations')
        before = contract.fixture(case)
        self.assertEqual(before, vectors.FIXTURES['modules/check_declarations'])
        with (case / 'expected.txt').open('a') as file:
            file.write('other text\n')
        self.assertEqual(contract.fixture(case), before)
        source = next((case / 'src').glob('*.kova'))
        for path in (source, case / 'kova.toml', case / 'tests.txt', case / 'expected-macos.txt', case / 'src/expected.txt'):
            with self.subTest(path=path.relative_to(case)):
                kept = path.read_bytes() if path.exists() else None
                path.write_bytes((kept or b'') + b'\n')
                self.assertNotEqual(contract.fixture(case), before)
                path.unlink() if kept is None else path.write_bytes(kept)
                self.assertEqual(contract.fixture(case), before)
        source.rename(source.with_name('other.kova'))
        self.assertNotEqual(contract.fixture(case), before)

    def test_corrupt_index_blocks_all_four_comparisons_before_capture(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(frozen, 'DATA', Path(tmp)):
            runner = Path(tmp) / 'cases'
            runner.touch()
            (Path(tmp) / 'checks.tsv').write_text('corrupt')
            case = oracle.CASES / 'expressions/vector_in_interpolation'
            args = SimpleNamespace(scratch=tmp, runner=runner, reference_cache=Path(tmp) / 'cache')
            with patch('builtins.print'), patch('cases_runner.X86_LINUX', True):
                with self.assertRaisesRegex(ValueError, 'baseline index'):
                    sweep(args, [case], [case])
                for args.qualify in ('live-python', 'baseline-runner', 'baseline-python'):
                    with self.subTest(mode=args.qualify), self.assertRaisesRegex(ValueError, 'baseline index'):
                        qualification.qualify(args, [case], [case], set())

    def test_rejects_corrupt_evidence_and_edited_file(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(frozen, 'DATA', Path(tmp)):
            rows = vectors.rows('array-cold')
            digest = hashlib.sha256(rows).hexdigest()
            with lzma.open(frozen.DATA / 'streams.tsv.xz', 'wt') as stream:
                print(digest, json.dumps(rows.decode().replace('checked\t', 'summary\t')), sep='\t', file=stream)
            with self.assertRaisesRegex(ValueError, 'changed or duplicate'):
                frozen.streams()
            (frozen.DATA / 'files').mkdir()
            digest = hashlib.sha256(b'original').hexdigest()
            (frozen.DATA / 'files' / digest).write_bytes(b'edited')
            with self.assertRaisesRegex(ValueError, 'changed check file'):
                dict(frozen.changes('case', {'workspace/main.kova': digest}, Path(tmp)))


if __name__ == '__main__':
    unittest.main()

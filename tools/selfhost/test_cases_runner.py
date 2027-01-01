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

from cases_runner import actions, check_health, ratchet_failures
import check_inventory
import check_baseline as frozen
import check_contract as contract
import check_qualification as qualification
import check_vectors as vectors
import oracle
from routing import CHECK_KEYS, command_ratchet


def setUpModule():
    # The baseline and the vectors were recorded on x86-64 Linux, and name it.
    files = contract.case_files
    unittest.enterModuleContext(patch.object(files, 'HOST', 'linux-x86_64'))
    unittest.enterModuleContext(patch.object(files.target_skip, '__defaults__', ('linux-x86_64',)))


def image_writer(path, body='echo "$KOVA_SELFHOST_STD_SOURCE $KOVA_SELFHOST_RUNTIME_ID" >"$2"'):
    path.write_text(f'#!/bin/sh\ntest "$1" = --internal-std-prefix-image && test "$3" = --frozen || exit 2\n{body}\n')
    path.chmod(0o755)
    return path


class CasesRunner(unittest.TestCase):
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
                actions(receipt / case.name)

    def test_only_the_checks_of_a_trace_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp)
            for number, command in enumerate(('check', 'test', 'check')):
                (trace / str(number)).mkdir()
                for name, text in (('argv', f'["<kova>", "{command}"]'), ('label', 'x'), ('exit', '0'),
                                   ('stdout', ''), ('stderr', '')):
                    (trace / str(number) / name).write_text(text)
            (trace / 'complete').write_text('3')
            self.assertEqual(list(actions(trace)), [('check', 'x', 1), ('check', 'x', 2)])

    def test_no_crash_requires_completed_checks_and_well_formed_refusals(self):
        fields = {'exit': b'1', 'stdout': b'a:1:1: error[unknown-name]: no such name\n', 'stderr': b''}
        self.assertFalse(check_health(fields))
        for status in (b'SIGABRT', b'signal 9', b'134', b'-1'):
            self.assertIn('crashed', check_health(fields | {'exit': status}))
        self.assertIn('crashed', check_health(fields | {'stderr': b'panic: unexpected\n'}))
        self.assertIn('malformed', check_health(fields | {'exit': b'3'}))
        self.assertIn('malformed', check_health(fields | {'stderr': b'unhandled: bad at site\n'}))
        self.assertFalse(check_health({'exit': b'3', 'stdout': b'', 'stderr': b'unhandled: valid at site\n'}))
        inventory = check_inventory.refusal_records
        bodies = b'kova-inventory\tbodies\t\tMA==\n'
        self.assertIn('did not finish', check_health(fields | {'stderr': bodies}, inventory))
        end = b'kova-inventory\tend\t\tMQ==\n'
        self.assertEqual(check_health(fields | {'stderr': bodies + end}, inventory), '')

    def test_ratchet_rejects_unhandled_and_vanished_actions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            file = root / 'tools/selfhost/cases-ratchet.tsv'
            file.parent.mkdir(parents=True)
            file.write_text('# heading\nsubject/name\tcheck\tformat check\t2\n')
            keys = command_ratchet(root)
            key, = keys
            self.assertFalse(list(ratchet_failures(keys, [('absent', *key, 'equal', '', '')])))
            self.assertFalse(list(ratchet_failures(keys, [('absent', *key, 'unhandled', 'rows', 'no dump')])))
            self.assertIn('differs: rows', next(ratchet_failures(keys, [('absent', *key, 'differs', 'rows', '')])))
            self.assertIn('missing', next(ratchet_failures(keys, [])))
            self.assertIn('unhandled', next(ratchet_failures(keys, [('absent', *key, 'unhandled', '', 'reason')])))
            self.assertIn('differs: stderr', next(ratchet_failures(keys, [('absent', *key, 'differs', 'stderr', '')])))
            file.write_text(file.read_text() + file.read_text())
            with self.assertRaisesRegex(ValueError, 'duplicate'):
                command_ratchet(root)


BODIES = b'kova-inventory\tbodies\t\tMA==\n'
INVENTORY_OK = BODIES + b'kova-inventory\tend\t\tMA==\n'


class CheckContract(unittest.TestCase):
    def prepare(self, name='modules/dev_unused_imports'):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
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
        (self.trace / '0/stderr').write_bytes(b'unhandled: call at a:1:1\n')
        with self.assertRaisesRegex(ValueError, 'malformed check refusal'):
            self.validate()

    def test_only_missing_candidate_rows_can_pass(self):
        self.prepare()
        path = self.trace / '3/bodies.tsv'
        path.unlink()
        self.validate()
        with self.assertRaisesRegex(ValueError, 'bodies.tsv'):
            self.validate(reference=True)
        path.write_bytes(b'receipt unhandled: check:call\n')
        self.validate()
        (self.trace / '3/stderr').write_bytes(b'\x00')
        with self.assertRaisesRegex(ValueError, 'stderr'):
            self.validate()
        (self.trace / '3/stderr').write_bytes(b'')
        for data in (b'checked-bodies\t3\n', b'receipt unhandled: check:call\npartial\n'):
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
                       {'stderr': gap + end.removeprefix(BODIES)}, {'stderr': b'unhandled: partial\n' + gap + end}):
            self.assertTrue(check_health(fields | change, reader), change)

    def test_baseline_capture_uses_only_decisions_and_candidate_for_both_passes(self):
        self.prepare('expressions/vector_in_interpolation')
        name = 'expressions/vector_in_interpolation'
        root = self.trace.parent
        candidate = image_writer(root / 'kova')
        args = SimpleNamespace(candidate=candidate, scratch=root, jobs=1)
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

            def capture(side):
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
              patch.object(oracle, 'check_observer', observer)):
            rows, _ = qualification.qualify(args, [self.case], all_paths)
            self.assertEqual(visits, [False, True])
            self.assertEqual([row[1:6] for row in rows], [(name, 'check', 'format probe', 1, 'equal')])
            with patch.object(frozen, 'load', side_effect=ValueError('corrupt baseline')), self.assertRaisesRegex(
                    ValueError, 'corrupt baseline'):
                qualification.qualify(args, [self.case], all_paths)
            self.assertEqual(visits, [False, True])

    def test_std_image_is_bound_to_its_sources_and_writer(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            std = root / 'std'
            (std / 'a').mkdir(parents=True)
            for name, text in (('b.kova', 'b'), ('a/z.c', 'z'), ('a.kova', 'a')):
                (std / name).write_text(text)
            build = 'cd' * 32

            def record(name, writer='/bin/cat "$KOVA_SELFHOST_STD_SOURCE/b.kova" >"$2"'):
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
        self.assertEqual(len(cases), 456)
        self.assertEqual(sum(len(case.required) for case in cases.values()), CHECK_KEYS)
        self.assertEqual(sum(len(case.expectations) for case in cases.values()), CHECK_KEYS + 409)
        self.assertEqual(sum(case.run_eligible for case in cases.values()), 243)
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
        case = shutil.copytree(oracle.CASES / 'modules/check_declarations', Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / 'modules/check_declarations')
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

    def test_corrupt_index_blocks_the_comparison_before_capture(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(frozen, 'DATA', Path(tmp)):
            (Path(tmp) / 'checks.tsv').write_text('corrupt')
            case = oracle.CASES / 'expressions/vector_in_interpolation'
            with patch('builtins.print'), self.assertRaisesRegex(ValueError, 'baseline index'):
                qualification.qualify(SimpleNamespace(scratch=tmp), [case], [case])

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

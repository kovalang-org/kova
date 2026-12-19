import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from compare import Report, Skip, archive_bytes, asan_report, difference, first_difference, fragments
from frontend import COMPANION_REFUSAL, diagnostics, untidy
from oracle import against_main, pairs, placement_rows, read_trace, require_local_links


class ResultDump(unittest.TestCase):
    def test_only_workspace_cpu_nanoseconds_vary(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / 'left', Path(tmp) / 'right'
            key = 'workspace/.result-hashes'
            a.write_bytes(b'check\tx\ncpu\t52551\t1\ncpu\t64600\t1\n')
            b.write_bytes(b'check\tx\ncpu\t8\t1\ncpu\t73541\t1\n')
            self.assertEqual(first_difference({key: a}, {key: b}), ('', ''))
            self.assertTrue(difference(a, b, key='scratch/.result-hashes'))
            for data in (b'check\ty\ncpu\t8\t1\ncpu\t9\t1\n', b'check\tx\ncpu\t8\t1\n',
                         b'check\tx\ncpu\t8\t2\ncpu\t9\t1\n', b'check\tx\ncpu\tNS\t1\ncpu\t9\t1\n',
                         b'check\tx\ncpu\t8\t1\ncpu\t9\t1\r\n', b'check\tx\ncpu\t08\t1\ncpu\t9\t1\n'):
                b.write_bytes(data)
                self.assertTrue(difference(a, b, key=key), data)


class MainTiming(unittest.TestCase):
    def test_only_explicit_isolation_reuses_matching_counts(self):
        measured = []

        def capture(argv, **_):
            request = json.loads(argv[-1].read_text())
            if argv[1] == 'measure':
                measured.append(os.environ['KOVA_BENCH_MODE'])
                (Path(request[6]) / 'instructions.json').write_text('{}\n')

        with (tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as log,
              patch.dict(os.environ, clear=True), patch.object(sys, 'path', sys.path.copy()),
              patch.dict(sys.modules, shared_host=SimpleNamespace(SHARED_HOST=True)),
              patch('oracle.os.umask'), patch('oracle.scoreboard', return_value=[]),
              patch('oracle.subprocess.check_output', return_value='a' * 40),
              patch('oracle.baseline.host_inputs', return_value={}), patch('oracle.baseline_build'),
              patch('oracle.shutil.which', return_value=sys.executable),
              patch('oracle.subprocess.run', side_effect=capture)):
            store = Path(tmp) / 'store'
            args = SimpleNamespace(main='main', left=None, store=store, measure=True,
                                   baseline_mode='ReleaseFast', recorder_option=None,
                                   sidecars='absent', boundary='command')
            for mode in (None, 'auto', 'invalid'):
                if mode is not None:
                    os.environ['KOVA_BENCH_MODE'] = mode
                with self.subTest(mode=mode), self.assertRaisesRegex(ValueError, 'requires KOVA_BENCH_MODE'):
                    against_main(args)
                self.assertFalse(store.exists())

            for mode, setup in (('0', 'affinity-only'), ('1', 'isolated'), ('tight', 'tight-isolation')):
                with self.subTest(mode=mode):
                    os.environ['KOVA_BENCH_MODE'] = mode
                    self.assertEqual(against_main(args), 0)
                    self.assertEqual(against_main(args), 0)
                    receipt, = store.glob('*/*/absent-measure-*/inputs.json')
                    self.assertEqual(json.loads(receipt.read_text())['isolation'], setup)
                    self.assertIn(f'cold instructions (absent, {setup}):', log.getvalue())
            self.assertEqual(measured, ['0', '1', 'tight'])


class FrontEnd(unittest.TestCase):
    def test_removes_only_synthetic_rejection(self):
        parse_error = 'input.kova:1:1: error[parse]: expected expression\n  detail\n'
        row = dict(status=1, codes=['parse', 'standalone-c'], output=parse_error +
                   COMPANION_REFUSAL + '2 errors\n')
        self.assertEqual(diagnostics(row), (parse_error + '1 error\n').encode())
        with self.assertRaises(ValueError):
            diagnostics(row | {'status': 0})
        with self.assertRaises(ValueError):
            diagnostics(row | {'output': row['output'].replace('input.test.kova', 'other.kova')})
        with self.assertRaises(ValueError):
            diagnostics(row | {'output': row['output'].replace('2 errors', 'extra output\n2 errors')})

    def test_untidy_keeps_crlf_and_later_lines(self):
        self.assertEqual(untidy(b'fn main() {\r\n    print(" hi ")\r\n}\r\n'),
                         b'\r\n\r\n   fn main() {\r\n    print(" hi ")\r\n}\r\n')


class Compare(unittest.TestCase):
    def test_archive_comparison_ignores_only_member_timestamps(self):
        header = b'member.o/       123         0     0     644     3         `\n'
        original = b'!<arch>\n' + header + b'abc\n'
        def normalise(data):
            return archive_bytes(data, (120, 500))

        self.assertEqual(normalise(original), normalise(original.replace(b'123', b'456')))
        self.assertNotEqual(normalise(original), normalise(original.replace(b'123', b'000')))
        self.assertNotEqual(normalise(original), normalise(original.replace(b'644', b'755')))
        self.assertNotEqual(normalise(original), normalise(original.replace(b'abc', b'123')))
        self.assertIsNone(normalise(original[:-2]))

    def test_address_sanitizer_process_report_is_a_named_exception(self):
        raw = (b'before\n' + b'=' * 40 + b'\n==123==ERROR: AddressSanitizer: heap-buffer-overflow '
               b'on address 0xff at pc 0xff bp 0xff sp 0xff\n'
               b'WRITE of size 1 at 0xff thread T0\n'
               b'    #0 0xff (/tmp/kova-eeeeeeeeeeeeeeee/products/main+0x1) (BuildId: aa)\n'
               b'=>0xff: fa[00]\n==123==ABORTING\nafter\n')
        def normalise(data):
            return asan_report(data, (b'heap-buffer-overflow',))

        expected = normalise(raw)
        self.assertNotEqual(raw, expected)
        self.assertEqual(asan_report(raw, (b'heap-use-after-free',)), raw)
        self.assertEqual(normalise(raw.replace(b'123', b'456').replace(b'0xff', b'0xaa')
                                   .replace(b'e' * 16, b'f' * 16)), expected)
        run = raw.replace(b'kova-' + b'e' * 16 + b'/products', b'kova-run-' + b'f' * 16)
        self.assertEqual(normalise(run), expected)
        self.assertNotEqual(normalise(run.replace(b'main+', b'other+')), expected)
        for a, b in ((b'overflow', b'use-after-free'), (b'size 1', b'size 2'), (b'+0x1', b'+0x2'),
                     (b'products/main', b'products/other'), (b'BuildId: aa', b'BuildId: bb'),
                     (b'=>0xff:', b'  0xff:'), (b'after', b'changed')):
            self.assertNotEqual(normalise(raw.replace(a, b)), expected)
        malformed = raw.replace(b'==123==ABORTING', b'==456==ABORTING')
        self.assertEqual(normalise(malformed), malformed)

    def test_fragments_ignore_only_keys_and_keep_images_and_multiplicity(self):
        row = b'frag\twritten\t1:main|main\tkey\t' + b'\t'.join([b'1' * 16] * 5) + b'\n'
        self.assertEqual(fragments(row), fragments(b'cpu\t42\n' + row.replace(b'key', b'alt')))
        for other in (row + row, row.replace(b'1:main', b'2:main'), row.replace(b'11\n', b'12\n')):
            self.assertNotEqual(fragments(row), fragments(other))
        with self.assertRaises(ValueError):
            fragments(b'frag\twritten\n')

    def test_reordering_has_its_own_difference(self):
        payload = b'frag\twritten\t1:main|main\tkey\t' + b'\t'.join([b'1' * 16] * 5) + b'\n'
        first = b'frag-order\t2\twritten\t0\t' + b'1' * 16 + b'\n'
        second = b'frag-order\t2\twritten\t1\t' + b'2' * 16 + b'\n'
        other_image = first.replace(b'\t2\t', b'\t10\t')
        left = fragments(payload + other_image + second + first)
        self.assertEqual(left['frag-order'], first + second + other_image)
        right = fragments(payload + first.replace(b'1' * 16, b'2' * 16)
                          + second.replace(b'2' * 16, b'1' * 16) + other_image)
        self.assertEqual(left['frag'], right['frag'])
        self.assertNotEqual(left['frag-order'], right['frag-order'])
        self.assertNotEqual(left, fragments(payload + other_image + second + first.replace(b'written', b'hosted')))
        with self.assertRaisesRegex(ValueError, 'duplicate emission slot'):
            fragments(first + first)
        with self.assertRaisesRegex(ValueError, 'missing emission slot'):
            fragments(second)
        log = io.StringIO()
        with contextlib.redirect_stdout(log):
            Report('emission').compare('input', left, right)
        self.assertIn('input: frag-order: row 1', log.getvalue())

    def test_reports_first_difference_and_does_not_pass_empty_receipts(self):
        log = io.StringIO()
        report = Report('boundary')
        with contextlib.redirect_stdout(log):
            report.compare('same', {'stderr': b'OK'}, {'stderr': b'OK'})
            report.compare('changed', {'exit': 1, 'stdout': b'err'}, {'exit': 2, 'stdout': b'wrong'})
            report.compare('missing', {'exit': 0}, None)
            report.compare('empty', {}, {})
            report.compare('not applicable', Skip('no image'), Skip('no image'))
            self.assertFalse(report.finish())
            empty = Report('empty')
            self.assertFalse(empty.finish())
        self.assertIn('2 compared, 1 different, 2 unmatched, 1 skipped', log.getvalue())
        self.assertNotIn('wrong', log.getvalue())
        self.assertIn('row 2', difference(b'a\r\nb\r\n', b'a\r\nb\n'))

    def test_placement_rows_ignore_creation_order_but_keep_offsets_and_image_identity(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root)
            later = path / ('test-' + 'b' * 32 + '.tsv')
            earlier = path / ('test-' + 'a' * 32 + '.tsv')
            data = b'placement\t1\nentry\t0\nsection\t3\t0\tcode\t64\t8\t0\ncomplete\n'
            later.write_bytes(data)
            earlier.write_bytes(data)
            left = placement_rows(path, '0: test')
            self.assertEqual(list(left), [f'0: test placement {p.stem}' for p in (earlier, later)])
            later.write_bytes(data.replace(b'64', b'80'))
            log = io.StringIO()
            report = Report('placement')
            with contextlib.redirect_stdout(log):
                report.compare('input', left, placement_rows(path, '0: test'))
            self.assertEqual(report.changed, 1)
            self.assertIn(f'placement {later.stem}: row 3', log.getvalue())
            later.write_bytes(data.removesuffix(b'complete\n'))
            with self.assertRaisesRegex(ValueError, 'invalid placement receipt'):
                placement_rows(path, '0: test')
            later.unlink()
            self.assertNotEqual(left.keys(), placement_rows(path, '0: test').keys())

    def test_emission_receipt_requires_a_complete_fixture(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            self.assertIsNone(read_trace(path, 'pass', 'command'))
            (path / '0').mkdir()
            (path / '0/argv').write_bytes(b'["<kova>", "test"]')
            self.assertIsNone(read_trace(path, 'fail', 'emission'))
            (path / 'complete').touch()
            self.assertIsNone(read_trace(path, 'fail', 'command'))
            for stream in ('exit', 'stdout', 'stderr'):
                (path / '0' / stream).touch()
            self.assertIsNone(read_trace(path, 'fail', 'emission'))
            (path / '0/hashes').touch()
            rows = read_trace(path, 'fail', 'emission')
            report = Report('emission')
            with contextlib.redirect_stdout(io.StringIO()):
                report.emission('refusal', rows, rows)
                report.emission('different exit', rows, rows | {'0: test exit': b'1'})
            self.assertEqual((report.skipped, report.changed), (1, 1))
            self.assertEqual(read_trace(path, 'fail', 'command')['snapshot verdict'], 'fail')

    def test_fixture_links_cannot_reach_uncopied_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            link = root / 'input.h'
            link.symlink_to('local.h')
            require_local_links(root)
            for target in ('../outside.h', root / 'local.h'):
                link.unlink()
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, 'leaves the copied tree'):
                    require_local_links(root)

    def test_fresh_paths_and_exact_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {'KOVA_INTERNAL_LAYOUT_SEED': '9'}):
            root = Path(tmp)

            def write(side, i):
                self.assertEqual(side.cwd, root / 'input')
                self.assertEqual(list(side.cwd.iterdir()), [])
                for name in ('HOME', 'TMPDIR', 'XDG_CACHE_HOME'):
                    self.assertEqual(list(Path(side.env[name]).iterdir()), [])
                    (Path(side.env[name]) / 'sentinel').touch()
                self.assertNotIn('KOVA_INTERNAL_LAYOUT_SEED', side.env)
                receipts = side.runtime / 'receipts'
                receipts.mkdir()
                (receipts / 'artifact').write_bytes(b'\x00' * 65536 + bytes([i]))

            list(pairs([Path('left'), Path('right')], root, write))
            left, right = root / 'receipts-0/artifact', root / 'receipts-1/artifact'
            self.assertEqual(difference(left, right), "byte 65536\n- b'\\x00'\n+ b'\\x01'")
            left.chmod(0o644)
            right.write_bytes(left.read_bytes())
            right.chmod(0o755)
            self.assertEqual(difference(left, right), 'mode\n- 0644\n+ 0755')

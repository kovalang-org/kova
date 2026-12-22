"""Run with python3 -m unittest discover -s tools/gate -p test_mutate_bodies.py."""

from argparse import Namespace
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from checker_records import Record, Summary, read
from mutate_bodies import edits, matched, run


class Mutations(unittest.TestCase):
    def test_argument_run_keeps_nested_call_whole(self):
        src = b'f(mut a, g(1, 2), mut b)'
        changes = {src[:i] + text + src[j:]
                   for _, i, j, text in edits(src, [('args', [2, 7, 9, 16, 18, 23])])}
        self.assertEqual(changes, {
            b'f(g(1, 2), mut a, mut b)',
            b'f(mut a, mut b, g(1, 2))',
            b'f(mut a, g(1, 2), mut a)',
        })

    def test_format_adjusts_only_the_edited_block(self):
        edit = dict(file='src/a b.kova', start=1, end=3)
        job = Record('src/a b.kova:1:5', 'body', 'accept', 2, 3, 1, 0, 'frame')
        self.assertEqual(matched(edit, b'f{x}', b'f{ y }', {job.location: [job]}), [job])
        self.assertEqual(matched(edit, b'f{x}', b'g{ y }', {job.location: [job]}), [])

    def test_strata_in_priority_order(self):
        def group(uses, actions, depth):
            return Record('x:1:2', 'body', 'accept', uses, actions, depth, 0, 'frame').stratum
        self.assertEqual(group(257, 16, 12), 'easy')
        self.assertEqual(group(256, 17, 12), 'small')
        self.assertEqual(group(257, 17, 11), 'shallow')
        self.assertEqual(group(257, 17, 12), 'deep')

    def test_count_instances_not_differences(self):
        with TemporaryDirectory() as directory:
            log = Path(directory) / 'records'
            row = 'a:b c:1:3\tbody\taccept\t5\t1\t0\t0\tframe\n'
            log.write_text(row * 2 + row.replace('body\taccept', 'unsafe\twarning'))
            summary = Summary()
            summary.add('check', 'case', read(log))
            self.assertEqual(summary.uses['check', 'easy', 'accept'], 10)
            self.assertEqual(summary.differences['unsafe', 'frame', 'case'], 1)
            for wrong in (row.rstrip(), row.replace('accept', 'decline'), row.replace('body', 'bad')):
                log.write_text(wrong)
                with self.assertRaises(ValueError):
                    list(read(log))

    def test_other_body_warning_is_unsafe_even_on_success(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / 'sample/src/main.kova'
            path.parent.mkdir(parents=True)
            path.write_bytes(b'f{x}')
            edit = dict(package='sample', target='src', file='src/main.kova', start=1, end=3,
                        digest=hashlib.sha256(path.read_bytes()).hexdigest(), a=2, b=3, text='y')
            (root / 'current.tsv').touch()
            args = Namespace(out=root, held_out=False)
            records = [Record('src/main.kova:1:3', 'body', 'decline', 0, 0, 0, 1, 'frame'),
                       Record('src/other.kova:1:3', 'body', 'accept', 0, 0, 0, 0, 'frame'),
                       Record('src/other.kova:1:3', 'unsafe', 'warning', 0, 0, 0, 0, 'frame')]
            with patch('mutate_bodies.check', return_value=(0, records, b'warning')):
                result = run(args, root, [edit], 'one')
            self.assertEqual(result['results'][0]['status'], 'decline')
            self.assertEqual(result['differences'][0]['kind'], 'unsafe')
            self.assertEqual(path.read_bytes(), b'f{x}')
            self.assertEqual((root / 'one/src/main.kova').read_bytes(), b'f{y}')

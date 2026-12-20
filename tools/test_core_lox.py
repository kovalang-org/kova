import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import core_lox as lox


class Lox(unittest.TestCase):
    def setUp(self):
        self.actions = {spec['key']: action for spec, action in lox.inventory(lox.ROOT, 'heap')}

    def test_frozen_results(self):
        for key, expected, wrong in (
                ('lox/fib/full', 'true\n1\n', 'false\n1\n'),
                ('lox/equality/smoke', 'loop\n1\nelapsed\n2\nequals\n3\n', 'loop\nelapsed\nequals\n1\n2\n3\n'),
                ('lox/string_equality/full', 'loop\n1\nelapsed\n2\nequals\n3\n', 'loop\n1\nelapsed\n2\nequals\n'),
                ('lox/properties/full', '0.01\n', 'nan\n'),
                ('lox/zoo/full', '1.0000002E7\n1\n', '10000002\n1\n'),
                ('lox/zoo_batch/smoke', '12000\n2\n1\n', '6000\n2\n1\n'),
                ('lox/zoo_batch/full', '120000\n2\n1\n', '0\n0\n1\n'),
                ('lox/zoo_batch/full', '60000\n1\n1\n', '90000\n1.5\n1\n')):
            with self.subTest(key=key):
                action = self.actions[key]
                lox.check_output(action, [0, expected, ''])
                for result in ([0, wrong, ''], [1, expected, ''], [0, expected, 'leaked owner\n']):
                    with self.assertRaises(ValueError):
                        lox.check_output(action, result)

    def test_diagnostics_are_exact(self):
        action = self.actions['lox-suite/assignment/grouping.lox']
        error = "[line 2] Error at '=': Invalid assignment target.\n"
        lox.check_output(action, [65, '', error])
        for result in ([0, '', error], [65, 'extra', error], [65, '', error.strip()]):
            with self.assertRaises(ValueError):
                lox.check_output(action, result)

    def test_complete_inventory_and_build_identity(self):
        out = Path(self.enterContext(TemporaryDirectory()))
        receipt = out / 'lox.json'
        builds = []
        for mode, count, link, target, runtime in (
                ('heap', 25, 'written', 'musl', {'checked_heap': {}}),
                ('asan', 14, 'system', 'gnu', {'sanitized': 'address'})):
            (out / mode).mkdir()
            exe = out / mode / 'lox'
            exe.write_text(mode)
            binary = lox.score.digest(exe)
            args = lox.command(mode, out / mode)
            self.assertIn('--internal-verify-lowered', args)
            image = dict(input=args[-1], action='build', tier='dev', link=link, target='x86_64_linux_' + target,
                         runtime=runtime, built=True, closure_complete=True, gaps=[], unresolved=[],
                         requested_roots=['main'], admitted_roots=['main'], nonempty_roots=[True])
            runs = []
            for spec, action in lox.inventory(lox.ROOT, mode):
                if mode == 'asan':
                    self.assertFalse(spec['key'].endswith('/full'))
                runs.append(dict(spec=spec, binary=binary, result=[0, '', '']))
            self.assertEqual(len(runs), count)
            self.assertTrue(runs[-1]['spec']['stdin'])
            builds.append(dict(compiler_sha256='candidate', args=args, image=image, binary=binary, runs=runs))

        def errors():
            receipt.write_text(json.dumps(builds))
            return lox.validate(receipt, 'candidate', out)

        with patch.object(lox, 'check_output') as check:
            self.assertEqual(errors(), [])
            self.assertEqual(check.call_count, 39)
            heap, asan = builds
            for row, key, wrong in (
                    (heap, 'compiler_sha256', 'other'), (heap, 'args', asan['args']),
                    (heap['image'], 'closure_complete', False), (asan['image'], 'nonempty_roots', [False]),
                    (asan['image'], 'runtime', heap['image']['runtime']), (asan, 'runs', asan['runs'][:-1]),
                    (heap['runs'][1], 'spec', heap['runs'][0]['spec']), (asan['runs'][0], 'binary', heap['binary']),
                    (heap['runs'][-1]['spec'], 'stdin', ''), (heap['runs'][0]['spec'], 'argv', [])):
                with self.subTest(key=key), patch.dict(row, {key: wrong}):
                    self.assertTrue(errors())
            builds.pop()
            self.assertTrue(errors())

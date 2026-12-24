"""The generated program's edits (graph.py) each change the checksum its binary prints, so the swarm's output check
catches a binary built from an earlier version."""

import json
from pathlib import Path
import sys
import unittest
from unittest import mock

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
from graph import SIZES, Graph, source_lines  # noqa: E402


class ChecksumTest(unittest.TestCase):
    def test_every_edit_changes_the_checksum(self):
        # task_edits refuses an edit that keeps the checksum (below).
        for size in SIZES:
            graph = Graph.seeded(size, 1611)
            for task in range(8):
                with self.subTest(size=size, task=task):
                    self.assertEqual(len(graph.task_edits(task)), 20)

    def test_an_edit_that_keeps_the_checksum_is_refused(self):
        with mock.patch.object(Graph, 'checksum', lambda self: 1):
            with self.assertRaisesRegex(ValueError, 'edit 1 .* leaves the checksum 1'):
                Graph.seeded('1k', 1611).task_edits(0)


class NativeSourcesTest(unittest.TestCase):
    def test_zig_reaches_every_modules_tests_from_the_root(self):
        graph = Graph.seeded('10k', 1611, 3)
        files = graph.sources('zig')
        for u in graph.units:
            self.assertIn(f'    _ = mod_{u.name};', files['src/main.zig'])
            self.assertEqual(files[f'src/{u.name}.zig'].count('test "evaluate repeats'), 3)
        self.assertEqual(sum(text.count('\ntest "') for text in files.values()), graph.test_count)
        self.assertIn('test "every unit"', files['src/main.zig'])
        self.assertIn('mod_u01.evaluate(score)', files['src/main.zig'])
        self.assertIn('std.AutoHashMap(u64, u64)', files['src/hub.zig'])
        self.assertIn('.scale => |factor| value *% factor', files['src/hub.zig'])

    def test_cpp_registers_each_check_and_keeps_its_builds_separate(self):
        graph = Graph.seeded('10k', 1611, 3)
        files = graph.sources('cpp')
        cmake = files['CMakeLists.txt']
        self.assertEqual(cmake.count('add_test(NAME '), graph.test_count)
        self.assertIn('add_test(NAME every_unit COMMAND checks 30)', cmake)
        self.assertIn('add_custom_target(check\n    COMMAND ${CMAKE_CTEST_COMMAND} --output-on-failure\n'
                      '    DEPENDS checks', cmake)
        self.assertIn('u01::evaluate(score)', files['src/tests.cpp'])
        for u in graph.units:
            self.assertIn(f'    src/{u.name}.cpp', cmake)
            self.assertIn('evaluate(std::uint64_t seed);', files[f'src/{u.name}.hpp'])
            self.assertIn('evaluate(std::uint64_t seed) {', files[f'src/{u.name}.cpp'])
        presets = json.loads(files['CMakePresets.json'])
        self.assertEqual([(entry['binaryDir'], entry['cacheVariables']['CMAKE_BUILD_TYPE'])
                          for entry in presets['configurePresets']],
                         [('${sourceDir}/build/debug', 'Debug'), ('${sourceDir}/build/release', 'Release')])
        self.assertEqual({entry['name']: (entry['configurePreset'], entry['targets']) for entry in presets['buildPresets']},
                         dict(dev=('debug', ['buildcompare']), release=('release', ['buildcompare']),
                              test=('debug', ['check']), **{'tests-build': ('debug', ['checks'])}))
        self.assertEqual({entry['name']: [step['type'] for step in entry['steps']]
                          for entry in presets['workflowPresets']},
                         dict(dev=['configure', 'build'], release=['configure', 'build'],
                              test=['configure', 'build'], **{'tests-build': ['configure', 'build']}))

    def test_blood_keeps_each_modules_tests_beside_it(self):
        graph = Graph.seeded('10k', 1611, 3)
        files = graph.sources('blood')
        for u in graph.units:
            self.assertTrue(files[f'{u.name}.blood'].startswith(f'namespace buildcompare.{u.name}\n'))
            self.assertNotIn('\ntest "', files[f'{u.name}.blood'])
            self.assertEqual(files[f'{u.name}_tests.blood'].count('\ntest "evaluate repeats'), 3)
        self.assertEqual(sum(text.count('\ntest "') for text in files.values()), graph.test_count)
        self.assertIn('test "every unit"', files['main_tests.blood'])
        self.assertIn('entry: "buildcompare.main"', files['package.blood'])
        self.assertIn('.Scale(factor) => value.wrapping_mul(factor)', files['hub.blood'])
        # The manifest isn't counted, as no lane's is.
        self.assertEqual(source_lines(files), source_lines({**files, 'package.blood': ''}))

    def test_hello_has_one_test_and_no_units_and_single_test_per_unit_has_no_wide_test(self):
        hello, small = Graph.seeded('hello', 1611, 3), Graph.seeded('1k', 1611)
        for lane, path, test in (('zig', 'src/main.zig', '\ntest "'), ('cpp', 'CMakeLists.txt', 'add_test(NAME '),
                                 ('blood', 'main_tests.blood', '\ntest "')):
            with self.subTest(lane=lane):
                self.assertEqual(hello.sources(lane)[path].count(test), 1)
                self.assertTrue(all('hub.' not in name for name in hello.sources(lane)))
                files = small.sources(lane)
                self.assertNotIn('every_unit', files.get(path, ''))  # Blood's file for it is left out
                self.assertNotIn('every unit', files.get(path, ''))
                self.assertGreater(source_lines(files), source_lines(hello.sources(lane)))

    def test_edits_touch_only_the_expected_module_files(self):
        graph = Graph.seeded('10k', 1611)
        for kind, after in graph.task_edits(64):
            for lane, src, suffix in (('zig', 'src/', 'zig'), ('cpp', 'src/', 'cpp'), ('blood', '', 'blood')):
                before_files, files = graph.sources(lane), after.sources(lane)
                self.assertEqual(files.keys(), before_files.keys())
                changed = {name for name in files if before_files[name] != files[name]}
                if kind == 'leaf':
                    self.assertEqual(len(changed), 1)
                    self.assertTrue(changed <= {f'{src}{u.name}.{suffix}' for u in graph.leaves})
                elif kind == 'core':
                    self.assertEqual(changed, {f'{src}hub.{suffix}'})
                else:
                    expected = {f'{src}{u.name}.{suffix}' for u in graph.units if u.layer <= 1}
                    self.assertEqual(changed, expected | ({'src/hub.hpp'} if lane == 'cpp' else set()))
            graph = after


if __name__ == '__main__':
    unittest.main()

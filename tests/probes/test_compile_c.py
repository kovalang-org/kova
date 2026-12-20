"""Probe C configurations, header integrity and isolated Clang checks."""

import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import compile_c


class ConfigurationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='kova-probe-unit.', dir='/var/tmp')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def probe(self, name, header='', sources=()):
        (self.root / name).mkdir()
        (self.root / name / 'probe.sh').write_text('#!/usr/bin/env bash\n' + header + 'exit 0\n# c-check: late.c\n')
        for source, text in sources:
            (self.root / name / source).write_text(text)

    def test_runtime_sources_alone_or_as_their_probe_names_them(self):
        self.probe('hosted-a', sources=(('a.c', '#include "../static-runtime/layout.h"\n'), ('plain.c', 'int x;\n')))
        self.probe('epoll-b', '# c-check: b.c\n# c-check: b.c -DKOVA_INTERNAL_IO_EPOLL -DN=2\n',
                   (('b.c', '#  include "runtime/prelude.h"\n'), ('c.c', '#include "runtime/core/core.h"\n')))
        found = [(str(s.relative_to(self.root)), d) for s, d in compile_c.configurations(self.root)]
        self.assertEqual(found, [('epoll-b/b.c', ()), ('epoll-b/b.c', ('-DKOVA_INTERNAL_IO_EPOLL', '-DN=2')),
                                 ('epoll-b/c.c', ()), ('hosted-a/a.c', ())])

    def test_a_line_naming_no_runtime_source_or_passing_more_than_defines_is_refused(self):
        self.probe('a', '# c-check: gone.c\n', (('plain.c', 'int x;\n'),))
        with self.assertRaisesRegex(ValueError, r'names gone\.c'):
            compile_c.configurations(self.root)
        (self.root / 'a/probe.sh').write_text('# c-check: plain.c\n')
        with self.assertRaisesRegex(ValueError, r'names plain\.c'):
            compile_c.configurations(self.root)
        (self.root / 'a/x.c').write_text('#include "layout.h"\n')
        (self.root / 'a/probe.sh').write_text('# c-check: x.c -O2\n')
        with self.assertRaisesRegex(ValueError, r"not \['-O2'\]"):
            compile_c.configurations(self.root)

    def test_every_probe_line_names_a_runtime_source(self):
        self.assertTrue(compile_c.configurations())


class HeaderTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_offline_inputs_fail_closed_before_compilation(self):
        package = self.root / 'bad.deb'
        with self.assertRaises(FileNotFoundError):
            compile_c.unpack(package, '0' * 64, self.root, False)
        package.write_bytes(b'corrupt')
        with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
            compile_c.unpack(package, '0' * 64, self.root, False)
        with patch.object(compile_c, 'unpack'), self.assertRaisesRegex(ValueError, 'include tree SHA-256 mismatch'):
            compile_c.headers(self.root, False)

    def test_only_the_selected_target_headers_and_defines_are_visible(self):
        source = self.root / 'host.c'
        ambient = self.root / 'ambient'
        ambient.mkdir()
        (ambient / 'entry.h').write_text('void kova_start(void);')
        self.enterContext(patch.dict(os.environ, CPATH=str(ambient), C_INCLUDE_PATH=str(ambient)))
        _, command = compile_c.compiler()
        arches = {'x86_64-linux-gnu': '__x86_64__', 'aarch64-linux-gnu': '__aarch64__'}
        self.assertEqual(arches.keys(), compile_c.TARGETS.keys())
        for target, arch in arches.items():
            with self.subTest(target=target):
                def check(text):
                    source.write_text('#include <entry.h>\n' + text)
                    return compile_c.compile_one(command, self.root, source, ('-DPROBE=1',), target)

                header = self.root / target / 'include/entry.h'
                header.parent.mkdir(parents=True)
                self.assertIn('file not found', check(''))
                header.write_text('#if !defined(' + arch + ') || !PROBE || !defined(_GNU_SOURCE) || !defined(_REENTRANT)'
                                  ' || __STDC_VERSION__ != 201112L || defined(__STRICT_ANSI__)\n#error wrong target or flags'
                                  '\n#endif\nvoid kova_start(void);')
                use = 'extern __typeof__(kova_start) rt_start;'
                self.assertIsNone(check(use))
                self.assertIn('incompatible pointer', check('int *p; double *q(void) { return p; }'))
                self.assertIn('undeclared function', check('void f(void) { missing(); }'))
                self.assertIn('integer to pointer', check('int *p = 2;'))
                header.write_text('#error wrong sysroot')
                self.assertIn('wrong sysroot', check(use))
                header.write_text('')
                self.assertIn('kova_start', check(use))


if __name__ == '__main__':
    unittest.main()

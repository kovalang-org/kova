"""Which configurations compile_c.py builds, without invoking a compiler."""

from pathlib import Path
import tempfile
import unittest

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


if __name__ == '__main__':
    unittest.main()

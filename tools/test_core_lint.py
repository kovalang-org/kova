"""Negative cases for the checked-expression tag lint."""
import pathlib
import tempfile
import unittest

import core_lint


class CheckedTagReads(unittest.TestCase):
    def test_disallows_computed_field_name_alongside_local_dispatch(self):
        local = 'switch (ptr.kind) {'
        source = local + '\n    const field = "ki" ++ "nd";\n    return @field(arg, field);\n}\n'
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / 'facts.zig'
            path.write_text(source)
            with self.assertRaisesRegex(AssertionError, 'unexpected.*@field'):
                core_lint.check(path, core_lint.accesses(local))

    def test_prefix_proof_does_not_rediscover_first_call_from_checked_body(self):
        # The range checker must receive the proof from a checked call edge,
        # not reconstruct it by peeking through the resulting body.
        root = pathlib.Path(core_lint.__file__).resolve().parents[1]
        loops = (root / 'src/checker/loops.zig').read_text()
        self.assertNotRegex(loops, r'\.body\s*\[\s*0\s*\]')

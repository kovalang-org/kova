"""checker_size.py: what it counts, and what fails."""
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

SCRIPT = Path(__file__).with_name('checker_size.py').read_text()


class CheckerSize(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        for name in ('src/checker/a.kova', 'src/tables/a.kova', 'src/diag/a.kova', 'src/fixes.kova'):
            self.write(name, 10)
        self.limit(40)
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'submodule.recurse', 'true')  # some users have it
        self.commit('a')
        self.git('switch', '-qc', 'b')

    def write(self, name, lines):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('x\n' * lines)

    def limit(self, lines):
        self.write('tools/checker_size.py', 0)
        (self.root / 'tools/checker_size.py').write_text(re.sub(r'(?m)^LINES = .*', f'LINES = {lines}', SCRIPT))

    def git(self, *args):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args], cwd=self.root, check=True,
                       capture_output=True)

    def commit(self, message):
        self.git('add', '.')
        self.git('commit', '-qm', message)

    def judged(self, status, words):
        ran = subprocess.run([sys.executable, '-B', self.root / 'tools/checker_size.py'], capture_output=True, text=True)
        self.assertEqual((ran.returncode, words in ran.stdout), (status, True), ran.stdout + ran.stderr)

    def test_growth_over_the_limit_fails_but_not_a_correctness_fix_or_a_deletion(self):
        self.write('src/checker/deep/test_image.kova', 2)
        self.write('src/checker/a.test.kova', 100)
        self.write('src/core/c.kova', 100)
        self.judged(0, ': 42 lines, +2 against main; +5.0% since the last clean-up, at most 42\n')
        self.write('src/diag/new.kova', 3)
        self.judged(1, 'needs a clean-up before its next feature')
        self.commit('fix: b\n\nCorrectness: a program that crashed the checker')
        self.judged(0, ': 45 lines, +5 against main')
        self.git('switch', '-qC', 'main')
        self.git('switch', '-qc', 'c')
        (self.root / 'src/diag/a.kova').write_text('x\n' * 9)
        self.judged(0, ': 44 lines, -1 against main')

    def test_a_raised_number_and_a_place_that_is_gone_fail(self):
        self.limit(41)
        self.judged(1, 'LINES went up from 40')
        (self.root / 'src/fixes.kova').unlink()
        self.judged(1, 'no code in src/fixes.kova')


if __name__ == '__main__':
    unittest.main()

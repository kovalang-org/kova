"""Only src/host starts, ends and judges processes: what tells one apart, how it is asked to end and what the system
says of its end differ from one system to the next, so no other module of the compiler may name them."""
from pathlib import Path
import re
import unittest

SRC = Path(__file__).resolve().parents[1] / 'src'
KOVA = re.compile(r'c::kovac_host_(?:spawn|fork|wait|exit_|exited|kill|ask_to|status|track|raise|pid|adopt|sub'
                  r'reaper|hold|guard|scope|signal|crash)\w*|\bpid\b|\bwaitpid\b')
C = re.compile(r'\b(?:v?fork|kill|killpg|wait(?:pid|id|3|4)?|posix_spawnp?|exec[lv]\w*|setpgid|setsid|getppid)\(')


def named(root):
    """The lines outside `root`/host that name what only it may."""
    found = []
    for path in sorted(root.rglob('*')):
        rule = {'.kova': KOVA, '.c': C, '.h': C}.get(path.suffix)
        if rule is None or path.relative_to(root).parts[0] == 'host':
            continue
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if hit := rule.search(re.sub(r'"(?:\\.|[^"\\])*"|//.*', '', line)):
                found.append(f'src/{path.relative_to(root)}:{number}: {hit[0]}')
    return found


class ProcessSeam(unittest.TestCase):
    def test_only_the_host_module_names_a_process_by_the_systems_means(self):
        self.assertTrue((SRC / 'host/child.kova').is_file())
        self.assertEqual(named(SRC), [], 'use the interface of src/host/child.kova')


if __name__ == '__main__':
    unittest.main()

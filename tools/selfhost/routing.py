"""Which of the compiler package's tests an edit needs, and the reviewed command rows.

A module is a directory, not a file. Only narrow the run for input layouts we understand.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys

sys.path.append(str(Path(__file__).resolve().parents[1] / 'gate'))
from verdicts import unit_selection  # noqa: E402


# What every module is built with.
SHARED = ('kova.toml', 'c.h', 'tools/std_demand.txt')
# The rows of cases-ratchet.tsv: retiring one lowers this number with it.
CHECK_KEYS = 505
# The parts of a module's C, folders with no Kova and no tests (src/host/host.c): the module's tests are theirs.
C_PARTS = re.compile(r'(src/host(?:ed)?/)(?:core|os)/.*')


def test_modules(paths):
    """Edited modules and individual tests of external inputs, or None for the whole package."""
    modules = set()
    for path in paths:
        if path.startswith(('src/', 'cmd/')):
            relative = Path(C_PARTS.sub(r'\1c', path))
            if 'testdata' in relative.parts:
                relative = Path(*relative.parts[:relative.parts.index('testdata') + 1])
            modules.add(relative.parent.as_posix())
        elif path.startswith('lib/std/') and path.endswith('.kova'):
            # Reads every body in std to check what each public function needs of its target.
            modules.add('src/std_needs.test.kova')
        elif path in SHARED:
            return None
    return sorted(modules)


def test_targets(files, modules):
    """Use directory selectors where they don't also select unaffected tests."""
    outside = {parent for file in files if file.parent not in modules for parent in file.parents}
    targets = {file if file.parent in outside else file.parent for file in files if file.parent in modules}
    targets.update(files & modules)
    return sorted(target for target in targets if targets.isdisjoint(target.parents))


def declaring_files(package):
    return [path.relative_to(package).as_posix() for path in (package / 'src').rglob('*.test.kova')]


def run_tests(kova, package, modules, cold):
    command = [kova, 'test', *(['--no-cache'] if cold else [])]
    listing = subprocess.run([kova, 'test', '--list', package], stdout=subprocess.PIPE, text=True)
    if listing.returncode:
        return listing.returncode
    files = set()
    for line in listing.stdout.splitlines():
        path, sep, _ = line.partition(': ')
        if not sep or not path.endswith('.test.kova'):
            raise ValueError(f'unrecognized test listing: {line!r}')
        files.add(Path(path))
    # As the package lane of `main` does: every test a file declares is one that Kova lists.
    if errors := unit_selection(package, listing.stdout.splitlines(), sorted(declaring_files(package))):
        raise ValueError(errors[0])
    edited = set(map(Path, modules))
    # A new, moved or deleted module may have no tests of its own.
    if not edited or edited - files - {file.parent for file in files}:
        return subprocess.call([*command, package])
    targets = test_targets(files, edited)
    return subprocess.call([*command, *(package / target for target in targets)])


def command_ratchet(root):
    """Read the case/command/fixture/occurrence keys that must stay equal in the command comparison."""
    path = root / 'tools/selfhost/cases-ratchet.tsv'
    entries = {}
    for line in path.read_text(encoding='utf-8').splitlines():
        if not line or line.startswith('#'):
            continue
        case, command, label, occurrence = line.split('\t')
        key = (case, command, label, int(occurrence))
        if key in entries or not case or command not in ('check', 'build', 'run', 'test') or not label or key[-1] < 1:
            raise ValueError(f'invalid or duplicate command ratchet row: {line!r}')
        entries[key] = None
    return entries.keys()  # Membership and the reviewed fixture order.


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Run compiler tests in the selected modules')
    parser.add_argument('kova')
    parser.add_argument('package', type=Path)
    parser.add_argument('modules', nargs='+')
    parser.add_argument('--no-cache', action='store_true')
    args = parser.parse_args()
    raise SystemExit(run_tests(args.kova, args.package, args.modules, args.no_cache))

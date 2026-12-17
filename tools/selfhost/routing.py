"""Conservative module dependencies for fast's self-host checks.

A module is a directory, not a file. Take the union of its imports across
platforms. Only narrow checks for input layouts we understand.
"""

import argparse
import os
from pathlib import Path
import re
import subprocess
import tomllib


class Uncertain(ValueError):
    pass


# Imports precede declarations. Like the compiler, accept spaces around `::`.
NAME = r'[a-z_][a-z_0-9]*'
IMPORT = re.compile(rf'import[ \t]+({NAME}(?:[ \t]*::[ \t]*{NAME})*)(?:[ \t]+as[ \t]+{NAME})?')


def imports(file):
    for line in file.read_text(encoding='utf-8').splitlines():
        line = line.split('//', 1)[0].strip()
        if not line:
            continue
        if not re.match(r'import\b', line):
            break
        match = IMPORT.fullmatch(line)
        if not match:
            raise Uncertain(f'unrecognized import in {file}')
        yield re.sub(r'[ \t]', '', match[1])


def sources(directory):
    if not directory.is_dir() or directory.is_symlink():
        raise Uncertain(f'not a source directory: {directory}')

    def fail(error):
        raise error

    for parent, dirs, files in os.walk(directory, onerror=fail):
        dirs[:] = [d for d in dirs if d != 'testdata']
        if any((Path(parent) / d).is_symlink() for d in dirs):
            raise Uncertain(f'linked source directory in {parent}')
        for name in files:
            if name.endswith('.kova'):
                file = Path(parent) / name
                if file.is_symlink() or not file.is_file():
                    raise Uncertain(f'not a regular source: {file}')
                yield file


def module(name, parts):
    return '::'.join((name, *parts))


def users(graph, changed):
    """The changed modules and every module that transitively imports one."""
    affected = set(changed)
    while more := {name for name, deps in graph.items() if deps & affected} - affected:
        affected.update(more)
    return affected


def manifest(package):
    return tomllib.loads((package / 'kova.toml').read_text(encoding='utf-8'))


def package_modules(package, *, tests=False):
    spec = manifest(package)
    name = spec['name']
    if not re.fullmatch(NAME, name) or spec.get('deps'):
        raise Uncertain('expected a compiler package with no package dependencies')
    graph = {}
    for file in sources(package / 'src'):
        if tests or not file.name.endswith('.test.kova'):
            key = module(name, file.parent.relative_to(package / 'src').parts)
            graph.setdefault(key, set()).update(imports(file))
    return name, graph


def changed_module(package, name, path):
    parts = path.parts
    if (parts[0] != 'src' or not path.name.endswith('.kova') or 'testdata' in parts
            or not (package / path).is_file()):
        raise Uncertain(f'not a module source edit: {path}')
    return module(name, parts[1:-1])


def test_modules(root, paths):
    """Affected package or command directories, or None for a package-wide run."""
    try:
        package = root / 'compiler'
        name, graph = package_modules(package, tests=True)
        if (cmd := package / 'cmd').exists():
            for file in sources(cmd):
                relative = file.relative_to(package)
                if len(relative.parts) != 3:
                    raise Uncertain(f'not a command source: {relative}')
                graph.setdefault(relative.parent.as_posix(), set()).update(imports(file))
        changed = set()
        for path in paths:
            relative = Path(path).relative_to('compiler')
            if (len(relative.parts) == 3 and relative.parts[0] == 'cmd' and relative.name.endswith('.kova')
                    and (package / relative).is_file()):
                changed.add(relative.parent.as_posix())
            else:
                changed.add(changed_module(package, name, relative))
        return sorted(key if key.startswith('cmd/') else '/'.join(('src', *key.split('::')[1:]))
                      for key in users(graph, changed))
    except (KeyError, OSError, TypeError, ValueError):
        return None


def test_targets(files, modules):
    """Use directory selectors where they don't also select unaffected tests."""
    outside = {parent for file in files if file.parent not in modules for parent in file.parents}
    targets = {file if file.parent in outside else file.parent for file in files if file.parent in modules}
    return sorted(target for target in targets if targets.isdisjoint(target.parents))


def run_tests(kova, package, modules, cold):
    command = [kova, 'test', *(['--no-cache'] if cold else [])]
    listing = subprocess.run([kova, 'test', '--list', package], capture_output=True, text=True)
    if listing.returncode:
        return subprocess.call([*command, package])
    files = set()
    for line in listing.stdout.splitlines():
        path, sep, _ = line.partition(': ')
        if not sep or not path.endswith('.test.kova'):
            return subprocess.call([*command, package])
        files.add(Path(path))
    targets = test_targets(files, set(map(Path, modules)))
    # A catalog without any selected tests does not establish that the affected
    # modules' test files are valid. Let the package-wide check decide.
    for target in targets or [Path('.')]:
        if rc := subprocess.call([*command, package / target]):
            return rc
    return 0


def receipt_paths(package):
    return sorted((package / 'tests').glob('*/receipt.toml'))


def receipt_imports(driver, compiler):
    spec = manifest(driver)
    if spec.get('deps') != {compiler: {'path': '../..'}} or (driver / 'cmd').exists():
        raise Uncertain('expected one local dependency and one driver program')
    return {dep for file in sources(driver / 'src') if not file.name.endswith('.test.kova')
            for dep in imports(file)}


def receipt_uses_other_inputs(declaration, driver_edit):
    spec = tomllib.loads(declaration.read_text(encoding='utf-8'))
    # A generator is executable code, not a list of inputs. Likewise a
    # declaration can pass a driver another program or package to read.
    if 'generate' in spec:
        return True
    record = spec.get('record', {})
    if isinstance(record, str):
        return True
    inputs = [spec['argv'], [entry['source'] for entry in record.values()]]
    areas = ('{root}/compiler/', '{dir}/..') if driver_edit else ('{root}/compiler/src/', '{dir}/../../')
    return any(area in text for group in inputs for text in group for area in areas)


def receipt_selection(root, paths):
    """Return (selected, unaffected) driver names, or None to run all."""
    try:
        package = root / 'compiler'
        local = [Path(path).relative_to('compiler') for path in paths]
        compiler, graph = package_modules(package)
        edited_drivers, edited_modules = set(), set()
        for path in local:
            if len(path.parts) > 2 and path.parts[0] == 'tests':
                edited_drivers.add(path.parts[1])
            else:
                edited_modules.add(changed_module(package, compiler, path))
        affected = users(graph, edited_modules)
        selected, unaffected = [], []
        for declaration in receipt_paths(package):
            driver = declaration.parent
            try:
                run = (driver.name in edited_drivers
                       or bool(affected & receipt_imports(driver, compiler))
                       or receipt_uses_other_inputs(declaration, edited_drivers))
            except (KeyError, OSError, TypeError, ValueError):
                run = True
            (selected if run else unaffected).append(driver.name)
        return selected, unaffected
    except (KeyError, OSError, TypeError, ValueError):
        return None


def command_ratchet(root):
    """Read the case/command/fixture/occurrence keys that must stay equal in fast."""
    path = root / 'tools/selfhost/cases-ratchet.tsv'
    entries = set()
    for line in path.read_text(encoding='utf-8').splitlines():
        if not line or line.startswith('#'):
            continue
        case, command, label, occurrence = line.split('\t')
        key = (case, command, label, int(occurrence))
        if key in entries or not case or command not in ('check', 'build', 'run', 'test') or not label or key[-1] < 1:
            raise ValueError(f'invalid or duplicate command ratchet row: {line!r}')
        entries.add(key)
    return entries


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Run compiler tests in the selected modules')
    parser.add_argument('kova')
    parser.add_argument('package', type=Path)
    parser.add_argument('modules', nargs='+')
    parser.add_argument('--no-cache', action='store_true')
    args = parser.parse_args()
    raise SystemExit(run_tests(args.kova, args.package, args.modules, args.no_cache))

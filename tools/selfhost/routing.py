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


def package_modules(package):
    spec = manifest(package)
    name = spec['name']
    if not re.fullmatch(NAME, name) or spec.get('deps'):
        raise Uncertain('expected a compiler package with no package dependencies')
    graph = {}
    for file in sources(package / 'src'):
        if not file.name.endswith('.test.kova'):
            key = module(name, file.parent.relative_to(package / 'src').parts)
            graph.setdefault(key, set()).update(imports(file))
    return name, graph


def changed_module(package, name, path):
    parts = path.parts
    if (parts[0] != 'src' or not path.name.endswith('.kova') or 'testdata' in parts
            or not (package / path).is_file()):
        raise Uncertain(f'not a module source edit: {path}')
    return module(name, parts[1:-1])


def test_modules(paths):
    """Edited modules, or None for inputs shared by the whole package."""
    modules = set()
    for path in paths:
        if path.startswith(('compiler/src/', 'compiler/cmd/')):
            relative = Path(path).relative_to('compiler')
            if 'testdata' in relative.parts:
                relative = Path(*relative.parts[:relative.parts.index('testdata') + 1])
            modules.add(relative.parent.as_posix())
        elif (path.startswith('compiler/') and not path.endswith('.md')
              and not path.startswith(('compiler/tests/', 'compiler/pilots/'))):
            # The manifest, shared header or an unfamiliar package input.
            return None
    return sorted(modules)


def test_targets(files, modules):
    """Use directory selectors where they don't also select unaffected tests."""
    outside = {parent for file in files if file.parent not in modules for parent in file.parents}
    targets = {file if file.parent in outside else file.parent for file in files if file.parent in modules}
    return sorted(target for target in targets if targets.isdisjoint(target.parents))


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
    if not files:
        raise ValueError('empty compiler test listing')
    edited = set(map(Path, modules))
    # A new, moved or deleted module may have no tests of its own.
    if not edited or edited - {file.parent for file in files}:
        return subprocess.call([*command, package])
    targets = test_targets(files, edited)
    # `kova test` accepts one path. A module with unaffected descendants
    # needs a build per test file; four root builds already cost more than
    # the whole package. Don't count cheap, independent directory selectors.
    if sum(target.suffix == '.kova' for target in targets) >= 4:
        return subprocess.call([*command, package])
    for target in targets:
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


# The compiler entry module and the fixture readers expose several independent
# pipelines. Importing a recorded result isn't running the pipeline that made it.
# An audited driver names which of these stages it reaches through those APIs.
STAGE_APIS = {'parser': ('', 'seam', 'checker'), 'mir': ('',), 'opt': ('',)}


def receipt_stage(package, path):
    if len(path.parts) == 3:
        directory = path.parts[1]
        if directory in STAGE_APIS:
            return directory
        if directory == 'checker' and path.name.startswith('engine_'):
            # Other checker APIs (including the row hash used by fixture readers)
            # can live beside engine methods. Don't narrow a mixed or unknown file.
            lines = (package / path).read_text(encoding='utf-8').splitlines()
            public = [line for line in lines if re.match(r'\s*pub\b', line)]
            if public and all(re.match(r'pub fn \(\w+: (?:mut )?Engine\)', line) for line in public):
                return 'checker.Engine'
    return None


def receipt_users(compiler, graph, key, stage):
    """Return unconditional users and those reached through an audited API."""
    reached = users(graph, {key})
    if stage is None:
        return reached, set()
    if stage == 'checker.Engine':
        return set(), reached
    # A direct import, or a new path through another module, still counts.
    apis = {module(compiler, [api]) if api else compiler for api in STAGE_APIS[stage]}
    other = {name: deps - {key} if name in apis else deps for name, deps in graph.items()}
    return users(other, {key}), reached


def receipt_uses_other_inputs(spec, edited_drivers, drivers):
    # Generators are opaque unless they declare all their other inputs under
    # compiler/. A generated recording table is part of that same contract.
    record = spec.get('record', {})
    if 'generate' in spec or isinstance(record, str):
        reads = spec.get('generator_reads')
        if not isinstance(reads, list) or not drivers.issuperset(reads) or edited_drivers.intersection(reads):
            return True
        if isinstance(record, str):
            record = {}
    if not isinstance(record, dict):
        return True
    for text in [*spec['argv'], *(entry['source'] for entry in record.values())]:
        if '{root}/compiler/' in text or '{dir}/..' in text:
            sibling = re.match(r'(?:\{root\}/compiler/tests/|\{dir\}/\.\./)(\w+)/(.+)$', text)
            if not sibling or '..' in sibling[2] or sibling[1] not in drivers or sibling[1] in edited_drivers:
                return True
    return False


def receipt_selection(root, paths):
    """Return (selected, unaffected) driver names, or None to run all."""
    try:
        package = root / 'compiler'
        compiler, graph = package_modules(package)
        edited_drivers, edits = set(), {}
        for name in paths:
            path = Path(name).relative_to('compiler')
            if len(path.parts) > 2 and path.parts[0] == 'tests':
                # A change to the driver or generator can invalidate its input declarations.
                if (not (package / path).is_file() or path.parts[2] == 'src'
                        or path.suffix in ('.py', '.toml')):
                    return None
                edited_drivers.add(path.parts[1])
            else:
                key = changed_module(package, compiler, path)
                stage = receipt_stage(package, path)
                if (key, stage) not in edits:
                    edits[key, stage] = receipt_users(compiler, graph, key, stage)
        uncovered = set(edits)
        declarations = receipt_paths(package)
        drivers = {d.parent.name for d in declarations}
        if not drivers.issuperset(edited_drivers):
            return None
        stages = {*STAGE_APIS, 'checker.Engine'}
        selected, unaffected = [], []
        for declaration in declarations:
            driver = declaration.parent
            try:
                spec = tomllib.loads(declaration.read_text(encoding='utf-8'))
                deps = receipt_imports(driver, compiler)
                via = spec.get('via', list(stages))
                if not isinstance(via, list) or not stages.issuperset(via):
                    raise Uncertain('unknown receipt stage')
                hits = {edit for edit, (required, optional) in edits.items()
                        if deps & required or (edit[1] in via and deps & optional)}
                uncovered.difference_update(hits)
                run = (driver.name in edited_drivers or hits
                       or receipt_uses_other_inputs(spec, edited_drivers, drivers))
            except (KeyError, OSError, TypeError, ValueError):
                run = True
            (selected if run else unaffected).append(driver.name)
        # Neither another edit nor an opaque generator can vouch for an unclaimed module.
        return (selected, unaffected) if selected and not uncovered else None
    except (KeyError, OSError, TypeError, ValueError):
        return None


def command_ratchet(root):
    """Read the case/command/fixture/occurrence keys that must stay equal in the command comparison."""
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

"""Select an explicit compiler target from a fixture directory."""

import tomllib


def source_target(path):
    """Keep package directories and explicit files; otherwise select the sole file pair."""
    if not path.is_dir() or (path / 'kova.toml').is_file():
        return path
    sources, tests = [], []
    for file in sorted(path.glob('*.kova')):
        if file.is_file():
            (tests if file.name.endswith('.test.kova') else sources).append(file)
    if len(sources) > 1 or len(tests) > 1 or (sources and tests and tests[0].stem != sources[0].stem + '.test'):
        raise ValueError(f'{path}: multiple sources need a kova.toml')
    if not (files := sources or tests):
        raise ValueError(f'{path}: no kova.toml or standalone file')
    return files[0]


def program_name(target):
    """Name written by `kova build` for a package root or standalone file."""
    if target.is_dir():
        return tomllib.loads((target / 'kova.toml').read_text())['name']
    return target.name.removesuffix('.kova').removesuffix('.test')

"""Read-only expectations for the Linux x86-64, absent-sidecar check projection.

The fixture determines the schedule, the ratchet determines which comparisons
are mandatory, and reviewed vectors supply results. None comes from the trace.
"""

from collections import Counter
from dataclasses import dataclass, field
import os
import re
import stat
import sys

import baseline
import cases_runner as runner
from compare import difference, first_difference
import oracle

sys.path.append(str(oracle.ROOT / 'tools/gate'))
import case_files
from run_cases import lines, variant


@dataclass(frozen=True)
class Step:
    key: tuple
    argv: list
    obligation: str


def schedule(case):
    target = case_files.target(case)
    dev = case.name.startswith('dev_')
    for line in lines(case / 'tests.txt'):
        kind, flags, _, _ = variant(line)
        if kind == 'check':
            if not any(not flag.startswith('-') for flag in flags):
                flags.append(target)
            yield line, flags if dev else ['--release', *flags]
    # A fresh copy for the formatter, but the same program TMPDIR and cache.
    if not dev and not (case / 'internals.txt').is_file():
        yield 'default check', ['--release', target]
    if dev or case.name.startswith('fmt_'):
        yield 'format check', [target]
        yield 'format check', [target]
    else:
        yield 'format probe', ['--internal-format-probe', target]


def plan(case, required):
    """required is this case's subset of command_ratchet, without the lane."""
    name = f'{case.parent.name}/{case.name}'
    seen = Counter()
    pending = set(required)
    steps = []
    for label, flags in schedule(case):
        seen[label] += 1
        key = (name, 'check', label, seen[label])
        if key in pending:
            pending.remove(key)
            obligation = 'equal'
        else:
            obligation = 'state' if pending else 'health'
        steps.append(Step(('absent', *key), ['<kova>', 'check', *flags], obligation))
    if pending:
        raise ValueError(f'unscheduled ratchet keys: {sorted(pending)}')
    return steps


@dataclass(frozen=True)
class Expectation:
    label: str
    occurrence: int
    rows: bytes
    exit: bytes = b'0'
    stdout: bytes = b''
    stderr: bytes = b''
    # Absolute delta from the original workspace and empty scratch, not the
    # previous action. Path = file (including mode), bytes = link target,
    # int = directory mode, None = removal. Names include workspace/ or scratch/.
    changes: dict = field(default_factory=dict)


def tree_inputs(root):
    for path in sorted(root.rglob('*')):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            # Linux gives every link these permissions, macOS the umask's; no open reads them.
            mode, value = stat.S_IFLNK | 0o777, os.readlink(path)
        elif stat.S_ISREG(mode):
            value = baseline.file_digest(path)
        elif stat.S_ISDIR(mode):
            value = None
        else:
            raise ValueError(f'unsupported fixture input: {path}')
        yield path.relative_to(root).as_posix(), mode, value


def fixture(case):
    """Digest of what a check reads: every file but the two that say what the case should print."""
    files = [entry for entry in tree_inputs(case) if entry[0] not in ('expected.txt', 'expected-docs.txt')]
    return baseline.digest([case.parent.name, case.name, files])


def inputs(case, setup, sidecars):
    """Bind the original fixture, producer manifest and inventory schema, not a candidate install."""
    oracle.require_local_links(case)
    return {
        'fixture': fixture(case),
        'setup': baseline.digest([case_files.HOST, oracle.EPOCH, setup]),
        'sidecars': baseline.digest([oracle.SIDECARS, sidecars]),
        'schema': baseline.digest(['check-v1', 'checked-bodies-3', 'workspace+scratch-v1',
                                   list(Step.__annotations__), list(Expectation.__annotations__)]),
    }


def check_entries(root, files, directories):
    for path in root.iterdir():
        if not path.is_symlink():
            if path.name in files and path.is_file():
                continue
            if directories(path.name) and path.is_dir():
                continue
        raise ValueError(f'unexpected trace entry: {path}')


def inventory(root, prefix):
    for name, value in oracle.inventory(root):
        if value == 'directory':
            value = stat.S_IMODE((root / name).stat().st_mode)
        yield f'{prefix}/{name}', value


def expected_files(original, changes):
    files = original.copy()
    for name, value in changes.items():
        if value is None:
            if name not in files:
                raise ValueError(f'cannot remove absent input: {name}')
            del files[name]
        else:
            files[name] = value
    return files


# The digest of no types: a body without a tree. (The next digest has its header too, so it differs from body to body.)
NO_TYPES = b'af1349b9f5f9a1a6a0404dea36dcc949'
# What the resolving of such a body ends in.
RESOLVED_NOTHING = [b'resolve', b'walked', b'436ec2265c465c1309bf8ae129ed188a']
ERROR = re.compile(rb'^(\S[^\n]*?):(\d+):(\d+): error\[', re.M)


def error_places(case, expectations):
    """{file: byte offsets} of the errors the reference reports in the fixture as it is."""
    places = {}
    for expected in expectations:
        if expected.label == 'default check':
            for name, line, column in ERROR.findall(expected.stdout + b'\n' + expected.stderr):
                path = case / os.fsdecode(name)
                if path.is_file():
                    before = path.read_bytes().splitlines(True)[:int(line) - 1]
                    places.setdefault(name, []).append(sum(map(len, before)) + int(column) - 1)
    return places


def without_refused(expected, observed, errors):
    """Both rows without the payload of each body that `observed` has no tree of, if the reference reports an error in it. The checker
    keeps no tree of a body it refuses, so it resolves nothing in it either; the reference keeps what it had until then. Key and status
    still have to match."""
    def split(data):
        return [line.split(b'\t') for line in data.split(b'\n')]

    def refused(row):
        return row[9] == NO_TYPES and any(int(row[4]) <= at <= int(row[5]) for at in errors.get(bytes.fromhex(row[3].decode()), ()))
    left, right = split(expected), split(observed)
    bodies = {tuple(row[1:8]) for row in right if row[0] == b'body' and refused(row)}
    empty = {(row[1], *row[3:9]) for row in right if row[0] == b'event' and row[9:] == RESOLVED_NOTHING} & bodies
    for rows in (left, right):
        for row in rows:
            if row[0] == b'body' and tuple(row[1:8]) in bodies:
                row[9:] = [b'-'] * len(row[9:])
            elif row[0] == b'event' and (row[1], *row[3:9]) in empty and row[9:11] == RESOLVED_NOTHING[:2]:
                row[11] = b'-'
    return tuple(b'\n'.join(b'\t'.join(row) for row in rows) for rows in (left, right))


def check_rows(step, expected, trace, reference, errors=None):
    path = trace / 'bodies.tsv'
    if runner.checked_rows(expected) != expected:
        raise ValueError('expected rows include cache observations')
    warm = step.key == runner.WARM_ARRAY
    if warm:
        if expected != runner.warm_array_pin('zig'):
            raise ValueError('warm array reference rows changed')
        if not reference:
            expected = runner.warm_array_pin('kova')
    # The compiler records no checked bodies: a candidate owes the exit, the streams and the files.
    allow_gap = not reference
    if allow_gap and not path.exists():
        return 'unhandled', 'rows', 'candidate lacks checked-body dump'
    data = path.read_bytes()
    if allow_gap and runner.missing_rows(data):
        return 'unhandled', 'rows', data.decode().rstrip()
    observed = runner.checked_rows(data)
    if errors and not reference:
        expected, observed = without_refused(expected, observed, errors)
    if delta := difference(expected, observed):
        raise ValueError(f'rows: {delta}')
    return 'equal', '', ''


def validate(case, required, trace, bindings, expectations, *, setup, sidecars, reference=False,
             lane_root=None, inventory_reader=None):
    """Check a completed trace. Reference vectors include prerequisite results;
    candidates owe only the resulting state at those steps, not stream parity.
    Health-only cases need no result vectors.
    """
    if sidecars:
        raise ValueError('check contract requires absent sidecars')
    if trace.name != case.name:
        raise ValueError(f'wrong trace for {case}: {trace}')
    steps = plan(case, required)
    if required:
        actual = inputs(case, setup, sidecars)
        if bindings != actual:
            stale = sorted(k for k in bindings.keys() | actual.keys() if bindings.get(k) != actual.get(k))
            raise ValueError(f'stale check inputs: {stale}')
    expected_keys = [step.key[3:] for step in steps if step.obligation != 'health']
    if [(e.label, e.occurrence) for e in expectations] != expected_keys:
        raise ValueError(f'expected ordered vectors for {expected_keys}')
    check_entries(trace, {'complete', 'run-eligible'}, str.isdecimal)
    actions = runner.actions(trace, lane_root)
    keys = [step.key[2:] for step in steps]
    if list(actions) != keys:
        raise ValueError(f'{case}: ordered checks: expected {keys}, got {list(actions)}')
    original = dict(inventory(case, 'workspace')) if required else {}
    errors = error_places(case, expectations)
    failures, rows = [], []
    for index, (step, action) in enumerate(zip(steps, actions.values(), strict=True)):
        try:
            check_entries(action.trace, {'argv', 'label', 'exit', 'stdout', 'stderr', 'bodies.tsv'},
                          lambda name: name in ('workspace', 'scratch'))
            for name in ('workspace', 'scratch'):
                if not (action.trace / name).is_dir():
                    raise ValueError(f'missing {name} inventory')
            if (action.trace / 'label').read_bytes() != step.key[3].encode():
                raise ValueError('nonliteral fixture label')
            if step.argv != action.argv:
                raise ValueError(f'argv: expected {step.argv}, got {action.argv}')
            if problem := action.skip or runner.check_health(action.fields, inventory_reader):
                raise ValueError(problem)
            if step.obligation == 'health':
                continue
            expected = expectations[index]
            files = expected_files(original, expected.changes)
            observed = dict(inventory(action.trace / 'workspace', 'workspace'))
            observed.update(inventory(action.trace / 'scratch', 'scratch'))
            if reference or step.obligation == 'equal':
                files.update(exit=expected.exit, stdout=expected.stdout, stderr=expected.stderr)
                observed.update(action.fields)
            key, delta = first_difference(files, observed)
            if key:
                raise ValueError(f'{key}: {delta}')
            if reference or step.obligation == 'equal':
                verdict = check_rows(step, expected.rows, action.trace, reference, errors)
                if step.obligation == 'equal':
                    rows.append((*step.key, *verdict, True))
        except (ValueError, OSError) as error:
            failures.append(f'{step.key}: {error}')
    if failures:
        raise ValueError('\n'.join(failures))
    return len(actions), rows

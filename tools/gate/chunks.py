"""Exact case chunks, with row coverage checks."""

from collections import deque
from dataclasses import dataclass
from itertools import count
from pathlib import Path
import json
import re
import shutil
import sys
from tempfile import TemporaryDirectory

import verdicts

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from kova_output import has_test_rows  # noqa: E402

CASE_SHARDS = ('cases-1', 'cases-2', 'cases-3', 'cases-4')
PYTHON_RUNNER = Path(__file__).with_name('check_cases.py')
CASE_JOBS = 3  # Width of one case admission, shared by working-tree and committed checks.


def case_paths(root):
    paths = {}
    for snapshot in (root / 'tests/cases').glob('*/*/expected.txt'):
        if not snapshot.is_file():
            continue
        case = snapshot.parent
        if case.name in paths:
            raise ValueError(f'duplicate case {case.name}: {paths[case.name]} and {case}')
        paths[case.name] = case
    return paths


def diagnostic_only(path):
    # Treat any program section in the snapshot conservatively as code-producing.
    snapshot = (path / 'expected.txt').read_text()
    return not (has_test_rows(snapshot) or re.search(r'^(?:run: |host:$)', snapshot, re.M))


def stage_cases(paths, dest, names):
    dest.mkdir()
    for name in names:
        shutil.copytree(paths[name], dest / name, symlinks=True)


def select(names, filters):
    """The `names` the case runner's `--filter` selects: each part a substring, or after `=` a whole name."""
    return {name for name in names
            if any(name == part[1:] if part.startswith('=') else part and part in name for part in filters)}


FILTER_FORMS = ('a part selects each case whose name contains it, `=NAME` the case of that name alone, and '
                'SUBJECT/NAME or tests/cases/SUBJECT/NAME the case at that path')


def case_filter(parts, paths):
    """A `--filter`'s `parts` as `select` takes them, each path (`SUBJECT/NAME`, `tests/cases/SUBJECT/NAME`) as
    `=NAME`; ValueError naming the parts that select no case of `paths` (`case_paths`): a filter that selects nothing
    would pass having checked nothing."""
    picked, unmatched = [], []
    for typed in parts:
        part = typed
        if '/' in typed:  # no case name holds a slash: a path
            subject, _, name = typed.rstrip('/').removeprefix('./').removeprefix('tests/cases/').partition('/')
            part = '=' + name if name in paths and paths[name].parent.name == subject else ''
        if part and select(paths, [part]):
            picked.append(part)
        else:
            unmatched.append(typed)
    if unmatched:
        raise ValueError(f'--filter: no case under tests/cases/ matches {", ".join(unmatched)}: {FILTER_FORMS}')
    return picked


def chunks(names, size):
    if size < 1:
        raise ValueError('chunk size must be positive')
    names = sorted(set(names))
    for i in range(0, len(names), size):
        yield names[i:i + size]


def case_rows(path, targets):
    rows = {}
    for line in path.read_text().splitlines():
        row = json.loads(line)
        if not isinstance(row, dict) or not isinstance(row.get('case'), str):
            raise ValueError(f'{path}: invalid case row')
        name = row['case']
        if name in rows:
            raise ValueError(f'{path}: duplicate case {name}')
        rows[name] = row
    if rows.keys() != set(targets):
        raise ValueError(f'{path}: missing {sorted(set(targets) - rows.keys())}; '
                         f'unexpected {sorted(rows.keys() - set(targets))}')
    return rows


@dataclass(frozen=True)
class Lane:
    name: str
    names: set[str]
    size: int
    route: str | None = None
    env: dict | None = None


# Lanes that run as several, each with a name of its own.
GROUPS = {'bench-': 'bench', 'tls-': 'tls-suites', 'native-accept-': 'native-accept'}


def group(lane):
    return next((name for prefix, name in GROUPS.items() if lane.startswith(prefix)), lane)


def development_group(config, lane):
    return group(lane) in config.get('development_groups', ())


def subject(config, lane):
    return 'development' if development_group(config, lane) else config.get('compiler')


def compiler(gate, prefix, lane):
    return gate.candidate if subject(gate.config, lane) else prefix / 'bin/kova'


def case_runner(gate, lane=None):
    # Only x86-64 Linux runs these lanes. main --branch also schedules the release sweep.
    tier = gate.config.get('tier', 'full' if gate.config.get('full') else 'main')
    lane = lane or gate.config.get('only') or ''
    if tier == 'main' or lane == 'release-compile' or development_group(gate.config, lane):
        return [sys.executable, '-B', PYTHON_RUNNER]
    return [gate.prefix / 'bin/cases']


def run_chunk(gate, lane, label, targets, jobs):
    receipt = gate.artifacts / lane.name / f'{label}.jsonl'
    runner = case_runner(gate, lane.name)
    python = PYTHON_RUNNER in runner
    mode = lane.route or 'ordinary'
    # --filter matches substrings. Stage exact copies so no chunk can run a
    # longer name in another chunk or a different lane partition.
    with TemporaryDirectory(prefix='chunk-', dir=gate.tmp) as scratch:
        cases = Path(scratch) / 'cases'
        argv = [*runner, compiler(gate, gate.prefix, lane.name), cases, f'--jobs={min(jobs, len(targets))}',
                f'--report={receipt}']
        if python or lane.route:
            argv.append(f'--mode={mode}')
        # The reference has these checks compiled in. The development
        # compiler selects them per invocation for the sweep and all full case lanes.
        verify_lowered = (development_group(gate.config, lane.name)
                          or (mode == 'release-compile' and bool(subject(gate.config, lane.name))))
        if verify_lowered:
            argv.append('--verify-lowered')

        selected = {}

        def stage():
            paths = case_paths(gate.root)
            selected.update((name, paths[name]) for name in targets)
            stage_cases(selected, cases, targets)

        step = gate.run(lane.name, label, argv, kind='cases',
                        suite_cap=True, prepare=stage, env=lane.env, evidence=(receipt,))
    rows, failures = {}, []
    if step.rc in (0, 1, 125):
        try:
            rows = case_rows(receipt, targets)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            failures.append(str(exc))
    rejected = {name for name, row in rows.items() if row.get('status') == 'fail'}
    row_errors = check_rows(rows, lane.route, verdicts.target_skips(step.summary))
    # Retry only the failed cases if the runner accounts for the whole chunk.
    # A decline, a skip but by a case's `targets:` mark, a killed runner or an inconsistent verdict
    # makes the whole chunk red.
    if python:
        import check_cases
        failures += check_cases.validate(receipt, selected, step.summary, mode, retry=rejected,
                                         verify_lowered=verify_lowered)
    else:
        failures += verdicts.cases(step.summary, lane.route, len(targets), len(rejected))
    if step.rc != int(bool(rejected)):
        failures += [f'exit {step.rc} inconsistent with {len(rejected)} failed case rows']
    if step.wall is None or step.cpu is None:
        failures.append('missing wall/CPU receipt')
    if len(row_errors) != len(rejected):
        failures.append('unreliable case verdicts')
    bad = set(targets) if failures else rejected
    return rows, bad, [f'{label}: {error}' for error in failures] + row_errors


class CaseRun:
    def __init__(self, gate, lane, jobs):
        self.gate, self.lane, self.jobs = gate, lane, jobs
        self.folder = gate.artifacts / lane.name
        self.folder.mkdir(exist_ok=True)
        self.rows, self.errors = {}, []
        self.failed = gate.directory / lane.name / 'failed-cases'
        self.red = ({p.name for p in self.failed.iterdir()} & lane.names
                    if self.failed.is_dir() else set())

    def run(self, index, targets):
        self.gate.check_interrupt()
        label = f'{index:04}'
        if self.gate.verbose:
            print(f'{self.lane.name}/{label}: {", ".join(targets)}', flush=True)
        rows, bad, errors = run_chunk(self.gate, self.lane, label, targets, self.jobs)
        if errors:
            self.gate.alarm(self.lane.name, label, errors)
        # Keep scheduling hints only. Record them before honoring an interrupt
        # so even a completed chunk in an unfinished lane can be retried first.
        if bad:
            self.failed.mkdir(parents=True, exist_ok=True)
            for name in bad:
                (self.failed / name).touch()
        for name in self.red.intersection(targets) - bad:
            (self.failed / name).unlink()
        return rows, errors

    def collect(self, result):
        rows, errors = result
        if self.rows.keys() & rows.keys():
            self.errors.append('duplicate case across chunks')
        self.rows.update(rows)
        self.errors.extend(errors)
        return not self.errors

    def finish(self):
        if not self.errors and self.rows.keys() != self.lane.names:
            self.errors.append('case receipts disagree with the lane selection')
        self.gate.write_jsonl(self.folder / 'cases.jsonl', (self.rows[n] for n in sorted(self.rows)))
        self.gate.finish(self.lane.name, self.errors)


class CaseLanes:
    """A run's case lanes, each in chunks: previously red cases first (`retry`), then the rest (`run`)."""

    def __init__(self, gate, lanes, jobs):
        self.gate, self.lanes, self.index = gate, lanes, count()
        self.runs = []
        for lane in lanes:
            if not lane.names:
                gate.skip(lane.name, 'no matching cases')
                continue
            self.runs.append(CaseRun(gate, lane, jobs))

    def retry(self):
        """One chunk at a time, with only previously red cases (never their siblings); a red stops the run."""
        for run in self.runs:
            if run.red:
                self.gate.start(run.lane.name)
            for targets in chunks(run.red, run.lane.size):
                if not run.collect(run.run(next(self.index), targets)):
                    run.finish()
                    self.gate.stop_retry(run.lane.name)

    def run(self, pool):
        """Every other chunk on `pool`; each lane's rows by case."""
        queue = deque()
        futures = []
        for run in self.runs:
            self.gate.start(run.lane.name)
            queue.append((run, iter(chunks(run.lane.names - run.red, run.lane.size))))
        # Round-robin admission: a large lane can't make every other lane wait for its whole queue.
        # Free slots help the remaining lanes as others drain.
        while queue:
            run, batches = queue.popleft()
            if (targets := next(batches, None)) is not None:
                futures.append((run, pool.submit(run.run, next(self.index), targets)))
                queue.append((run, batches))
        for run, future in futures:
            run.collect(future.result())
        for run in self.runs:
            run.finish()
        return dict.fromkeys((lane.name for lane in self.lanes), {}) | {run.lane.name: run.rows for run in self.runs}


def check_rows(rows, route, skipped=frozenset()):
    """Each row's verdict: a pass, or not run in a supplemental route or by the case's `targets:` mark (`skipped`)."""
    errors = []
    for name, row in rows.items():
        if row.get('class') not in CLASSES:
            errors.append(f'{name}: missing or invalid case class')
        status = row.get('status')
        if status != 'pass' and not ((route or name in skipped) and status == 'not-run'):
            why = f': {row["first_blocker"]}' if row.get('first_blocker') else ''
            errors.append(f'{name}: missing or non-passing {route or "ordinary"} verdict: {status!r}{why}')
    return errors


CLASSES = ('eligible', 'host-only', 'sanitizer-only')


def class_counts(rows):
    counts = dict.fromkeys(CLASSES, 0)
    for row in rows:
        cls = row.get('class')
        if cls not in counts:
            raise ValueError(f'invalid case class: {cls!r}')
        counts[cls] += 1
    return counts

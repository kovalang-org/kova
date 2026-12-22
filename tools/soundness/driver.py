"""Bounded compiler invocations and the driver protocol."""

import concurrent.futures as cf
from contextlib import contextmanager
from enum import Enum, auto
import json
from pathlib import Path
import re
from selectors import DefaultSelector, EVENT_READ
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Event
from time import monotonic

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from kova_output import PANIC, TIMED_OUT, blockers, diagnostic_codes, test_report  # noqa: E402
from process_group import signal_group  # noqa: E402
from source_layout import source_target  # noqa: E402

KOVA = Path(__file__).resolve().parents[2] / 'zig-out/bin/kova'
CHECK_BATCH = '--internal-check-batch'
CHECKED_HEAP = '--internal-checked-heap'
MAX_SECONDS = 570  # Leave time to persist completed rows and release a 10-minute token.
COLUMNS = ('id', 'expected', 'verdict', 'codes', 'run', 'outcome', 'class')
GOOD = {'pass', 'expected-reject'}

# The ownership verdicts: the codes of the move, view, borrow, narrowing and task rules these tools
# probe. Any other code says the program itself is wrong (a removed form, a typo, a type error), not
# the rule it asks about: a row or a probe rejected with one proves nothing (a SLIP), unless its
# expect line names the code, as `reject[not-optional] …`; a fuzz program rejected with one is a
# generator bug (fuzz.py). An allowlist, so a code new to the checker, or a form the language
# removed, fails loudly rather than reading as a verdict. Add a code here only for a rule of that kind;
# a code that also names a mistake of another kind (`own-new`: `own` of a new value or of a view;
# `assign-let`: a write through a view or through a `let` owner; `optional-value`: null safety) stays
# out, and a row that asks about it names it (fuzz.py, which has no expect line, adds the first two).
OWNERSHIP = frozenset({
    "moved", "move-field", "move-item", "move-parameter", "capture-move", "capture-change", "error-temp",
    "own-view", "own-items",
    "borrowed", "borrow-counter", "borrow-item", "borrow-let", "borrow-parameter", "loop-borrow",
    "loop-change", "same-place", "same-value", "place-return",
    "view-lies", "view-outlives", "view-owner", "view-return", "view-store", "view-temp", "view-var",
    "narrowing-ended", "narrowing-loop", "narrowing-scope", "maybe-null", "maybe-error",
    "borrowed-by-task", "spawn-borrow", "spawn-view",
})

# The checker can't decide the program and refuses it: right where it must be rejected, whatever the rule, a failure where it must be accepted.
UNDECIDED = 'cannot-check'


def too_many_undecided(undecided, valid, accepted, limit):
    """What is wrong with a run of random valid programs, or ''. Some are rarer than what the checker can decide, so up to `limit` of
    them may be given up; without a limit, a checker that gives up on everything would pass."""
    if valid and not accepted:
        return f'none of {valid} valid programs was accepted'
    if undecided > limit * valid:
        return f'{undecided} of {valid} valid programs given up as {UNDECIDED}, {undecided / valid:.1%}: the limit is {limit:.1%}'
    return ''

SAN = re.compile(r'(?:ERROR|WARNING|SUMMARY): (?:Address|Leak|UndefinedBehavior|Thread)Sanitizer'
                 r'|AddressSanitizer:DEADLYSIGNAL|runtime error: |^      heap check:', re.M)
# A failed expect, or the checking heap's report (runtime/core/checked_heap.h), is no expected panic.
BAD_PANIC = re.compile(r'^(?:expect|double free|resize of freed|.*freed (?:memory|block)'
                       r'|.*no block the heap gave out)')


class Stop:
    def __init__(self, seconds):
        # Leave room to reap children and flush completed rows inside the requested wall budget.
        self.deadline = monotonic() + seconds - min(1, seconds / 10) if seconds else float('inf')
        self.event = Event()

    def requested(self):
        return self.event.is_set() or monotonic() >= self.deadline


def call(argv, pkg, env, timeout, stop):
    """Bound the check as well as the run. A slice stop isn't a row failure."""
    if stop.requested():
        return None
    deadline = monotonic() + timeout
    try:
        child = subprocess.Popen(argv, cwd=pkg, env=env, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True, encoding='utf-8', errors='replace')
    except OSError as exc:
        return -1, '', str(exc)
    while True:
        try:
            out, err = child.communicate(timeout=max(0, min(.2, deadline - monotonic(), stop.deadline - monotonic())))
            return child.returncode, out, err
        except subprocess.TimeoutExpired:
            cancelled = stop.requested()
            if not cancelled and monotonic() < deadline:
                continue
            signal_group(child.pid, signal.SIGKILL)
            out, err = child.communicate()
            return None if cancelled else (None, out, err)


def run_result(rc, out, err):
    """Trust the test summary and exit status as well as its diagnostics; no test is not a pass."""
    if rc is None:
        return 'timeout'
    if SAN.search(out + '\n' + err):
        return 'sanitizer'
    if rc != 0 and TIMED_OUT in out.splitlines():
        return 'timeout'
    report = test_report(out)
    if report is None:
        return f'exit{rc}-no-test-report'
    counts, rows = report
    if err and len(blockers(err, 'test')) == len(err.splitlines()):
        if rc == 125 and counts.failed == 0:
            return 'unsupported'
        return 'partial-native-failure'
    if err:
        return 'unexpected-stderr'
    if rc == 0 and counts.failed == 0:
        return 'pass' if counts.total else 'skip:no-tests'
    # Every failed test ended in one panic, none of them a failed expect or a heap report.
    if rc == 1 and counts.failed and all(
            len(panics := PANIC.findall('\n'.join(row.details))) == 1 and not BAD_PANIC.match(panics[0][0])
            for row in rows if row.status == 'FAIL'):
        return 'panic'
    return 'fail'


def execute(rows, jobs, stop, work, record):
    """Keep only a worker's worth of rows in flight, and checkpoint as they finish."""
    with cf.ThreadPoolExecutor(jobs) as pool:
        todo = iter(rows)
        pending = set()
        while True:
            while len(pending) < jobs and not stop.requested():
                row = next(todo, None)
                if row is None:
                    break
                pending.add(pool.submit(work, row))
            if not pending:
                return
            done, pending = cf.wait(pending, return_when=cf.FIRST_COMPLETED)
            for task in done:
                if (row := task.result()) is not None:
                    record(row)


@contextmanager
def staged_census(env, census):
    # A slice can kill a check mid-write. Publish its reports only with its verdict,
    # before permitting the next row; interrupted attempts leave nothing for resume.
    key = 'KOVA_INTERNAL_FACTS_CENSUS'
    if key not in env:
        yield env, lambda: None
        return
    reports = Path(env[key])
    with TemporaryDirectory(dir=reports) as pending:
        def publish():
            # A formatter recheck can produce multiple reports for one verdict.
            files = list(Path(pending).glob('*.json'))
            if not files:
                raise ValueError('incomplete facts census: no report for completed check')
            for report in files:
                try:
                    json.loads(report.read_text())
                except ValueError as exc:
                    raise ValueError(f'incomplete facts census: {report.name}: {exc}') from exc
            for report in files:
                report.rename(reports / report.name)
            if census is not None:
                census.append([report.name for report in files])

        yield {**env, key: pending}, publish


def single_check(kova, pkg, env, timeout, stop, census=None):
    with staged_census(env, census) as (child_env, publish):
        checked = call([kova, 'check', source_target(pkg).relative_to(pkg)], pkg, child_env, timeout, stop)
        if checked is not None and checked[0] in (0, 1):
            publish()
    if checked is None:
        return None
    rc, out, err = checked
    if rc == 1 and PANIC.search(err):
        rc = 'PANIC'
    return rc, diagnostic_codes(out + '\n' + err, 'error'), out + err


def batch_record(line, index):
    if not line.endswith(b'\n') or line.count(b'\n') != 1:
        raise ValueError(f'invalid check batch framing at {index}')
    record = json.loads(line)
    if (not isinstance(record, dict) or set(record) != {'index', 'status', 'codes', 'output'}
            or type(record['index']) is not int or record['index'] != index
            or type(record['status']) is not int or record['status'] not in (0, 1)
            or not isinstance(record['codes'], list)
            or any(not isinstance(c, str) or not re.fullmatch(r'[a-z0-9-]+', c) for c in record['codes'])
            or (record['status'] == 0 and record['codes'])):
        raise ValueError(f'invalid check batch record {index}')
    output = record['output']
    if isinstance(output, list) and all(type(b) is int and 0 <= b <= 255 for b in output):
        output = bytes(output).decode('utf-8', errors='replace')
    if not isinstance(output, str):
        raise ValueError(f'invalid check batch output {index}')
    return record['status'], set(record['codes']), output


class BatchEnd(Enum):
    REPLAY = auto()  # No valid frame; check this row alone from its original bytes.
    INTERRUPTED = auto()  # Slice ended during this row, not a verdict.


def batch_check(kova, paths, cwd, env, timeout, stop, prepare=None, census=None):
    """Return committed records and any recovery needed for the first uncommitted row.

    The child checks nothing until a permit byte arrives, then sends one line and
    waits again. Only the permitted row can be interrupted or time out.
    Prepare each copy outside its check cap; a stopped copy has not started a check.
    """
    with staged_census(env, census) as (child_env, publish):
        return _batch_check(kova, paths, cwd, child_env, timeout, stop, prepare, publish)


def _batch_check(kova, paths, cwd, env, timeout, stop, prepare, publish):
    records = []
    if stop.requested():
        return records, None
    if prepare is not None and (not prepare(0) or stop.requested()):
        return records, None
    deadline = monotonic() + timeout  # Include process startup in the first row's cap.
    try:
        # Stderr can carry traces or a crash report, never a verdict frame.
        # The affected row's standalone replay captures its own stderr.
        child = subprocess.Popen([kova, 'check', CHECK_BATCH, *paths], cwd=cwd, env=env,
                                 start_new_session=True, bufsize=0, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return records, BatchEnd.REPLAY
    with child, DefaultSelector() as readable:
        try:
            readable.register(child.stdout, EVENT_READ)
            for index in range(len(paths)):
                if stop.requested():
                    return records, None
                if index:
                    if prepare is not None and (not prepare(index) or stop.requested()):
                        return records, None
                    deadline = monotonic() + timeout
                try:
                    child.stdin.write(b'\n')
                except BrokenPipeError:
                    return records, BatchEnd.REPLAY
                line = bytearray()
                while not stop.requested():
                    left = deadline - monotonic()
                    if left <= 0:
                        records.append((None, set(), f'check exceeded {timeout} s\n'))
                        return records, None
                    if not readable.select(min(.2, left, stop.deadline - monotonic())):
                        continue
                    if stop.requested() or monotonic() >= deadline:
                        continue
                    chunk = child.stdout.read(65536)
                    if not chunk:
                        return records, BatchEnd.REPLAY
                    line.extend(chunk)
                    if b'\n' not in chunk:
                        continue
                    try:
                        records.append(batch_record(line, index))
                    except ValueError:
                        return records, BatchEnd.REPLAY
                    publish()
                    break
                else:
                    return records, BatchEnd.INTERRUPTED
            try:
                child.wait(timeout=max(0, min(.2, stop.deadline - monotonic(), deadline - monotonic())))
            except subprocess.TimeoutExpired:
                pass  # Every row has already committed; just reap the driver.
            return records, None
        finally:
            if child.returncode is None:
                signal_group(child.pid, signal.SIGKILL)


def verdict(row, expect, checked):
    rc, codes, log = checked
    verdict = '-'

    def result(outcome, detail):
        return (row, expected, verdict, ','.join(sorted(codes)), '-', outcome, detail), log

    match = re.fullmatch(r'(accept|reject|either|panic)(?:\[([a-z0-9,|-]+)\])?', expect[0]) if expect else None
    if not match:
        raise ValueError(f'{row}/expect: invalid expectation')
    expected = match[1]
    named = [set(g.split('|')) for g in match[2].split(',')] if match[2] else []
    if rc != 0:
        if rc != 1 or not codes:
            return result('fail', 'CHECKTIMEOUT' if rc is None else f'CHECKEXIT{1 if rc == "PANIC" else rc}')
        verdict = 'reject'
        if UNDECIDED in codes and expected in ('reject', 'either'):
            return result('expected-reject', 'ok')
        if codes - {UNDECIDED} - OWNERSHIP - set().union(*named) or not all(g & codes for g in named):
            return result('fail', 'SLIP')
        if expected in ('reject', 'either'):
            return result('expected-reject', 'ok')
        return result('fail', 'STRICT')
    verdict = 'accept'
    return result('fail', 'HOLE') if expected == 'reject' else result('accepted', 'ok')

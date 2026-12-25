"""Isolate test namespaces when packing, and validate the driver's per-test receipts."""

from dataclasses import dataclass
import hashlib
import re

from driver import CHECKED_HEAP, SAN
from kova_output import TIMED_OUT, blockers, test_report

SOURCE = 'p.test.kova'
TEST = re.compile(rb'^test "(p|same call)" (?:\{|\()', re.M)
NONLOCAL = re.compile(rb'^(?:export\b|c (?:fn|struct)\b|#|fn main\(|import (?!std(?:\n|::)))', re.M)
THREAD = re.compile(rb'\bspawn\s')
MODES = {
    'heap': (CHECKED_HEAP,),
    'address': ('--sanitize',),
    'thread': ('--sanitize=thread',),
}
MANIFEST = 'name = "matrix"\nversion = "0.1.0"\n'


@dataclass(frozen=True)
class Shape:
    group: str
    test: str | None
    thread: bool

    @property
    def modes(self):
        return ('heap', 'address', 'thread') if self.thread else ('heap', 'address')


def shape(row, expected, source):
    """Exact bytes are a safe conservative key, not an IR-equivalence claim.

    Only generator-shaped tests move into modules. No renaming declarations or tests: the
    latter changes the default simulated-I/O seed. Every other program runs in isolation.
    """
    test = None
    thread = False
    if source is not None:
        thread = bool(THREAD.search(source))
        matches = TEST.findall(source)
        if expected != 'panic' and len(matches) == 1 and not NONLOCAL.search(source):
            test = matches[0].decode('ascii')
    if test is None:
        return Shape('row:' + row, None, thread)
    return Shape('source:' + hashlib.sha256(source).hexdigest(), test, thread)


def place(pkg, index, shape, source):
    # A Kova module is a directory. Files in different modules may reuse helper and test names.
    relative = f'src/row_{index}/{SOURCE}'
    path = pkg / relative
    path.parent.mkdir(parents=True)
    path.write_bytes(source)
    return f'{relative} "{shape.test}"'


def classify(rc, out, err, labels):
    """Return a result per label. Invalid or incomplete driver reports never earn credit."""
    def all_failed(why):
        return dict.fromkeys(labels, why)

    if rc is None:
        return all_failed('timeout')
    if rc not in (0, 1, 125):
        return all_failed(f'exit{rc}')
    if (report := test_report(out)) is None:
        return all_failed('sanitizer' if SAN.search(out + '\n' + err) else 'invalid-test-report')
    counts, rows = report
    statuses = {}
    for row in rows:
        if row.label in statuses:
            return all_failed('duplicate-test-report')
        statuses[row.label] = ('sanitizer' if SAN.search('\n'.join(row.details)) else
                               'pass' if row.status != 'FAIL' else
                               'timeout' if TIMED_OUT in row.details else 'fail')
    if SAN.search(err):
        return all_failed('sanitizer')
    declined = blockers(err, 'test')
    if len(declined) != len(err.splitlines()) or any(not label for _, label in declined):
        return all_failed('unexpected-stderr')
    for _, label in declined:
        if label in statuses:
            return all_failed('duplicate-test-report')
        statuses[label] = 'native-blocked'
    expected_rc = 1 if counts.failed else 125 if declined else 0
    if set(statuses) != set(labels) or rc != expected_rc:
        return all_failed('invalid-test-report')
    return statuses

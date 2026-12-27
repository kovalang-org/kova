#!/usr/bin/env python3
"""Run a folder's `test_*.py` modules side by side and report them as one unittest run.

`python3 -m unittest discover` runs a folder's modules one after another, so its wall time is their sum. Here a
few worker processes take the modules, the largest file first (the largest modules are the slow ones), so the wall
time is about the slowest module's, for about the same CPU. Each module's output (its dots, warnings, failures and
whatever its tests and their commands write) is kept together, the failing modules' last; then one summary in
unittest's words (`Ran N tests in …`, then `OK` or `FAILED (…)`) counts the tests of every module. A module that
fails to import is a failed test, as under `discover`; the exit status is 0 only when every test passed.

    cd tools && python3 -B gate/unittests.py    # the tests of the current folder
"""
from collections import Counter
import os
import sys
import tempfile
import time
import unittest
import warnings
from concurrent.futures import ProcessPoolExecutor
from concurrent.futures.process import BrokenProcessPool
from multiprocessing import get_context
from pathlib import Path

# In each folder today the largest module takes about as long as all the others: two workers, one each, are as
# fast as more, and each worker is another process.
WORKERS = 2


def run_module(folder, pattern, log):
    """One module's tests, with this process's stdout and stderr sent to the file `log`: its output and counts."""
    with open(log, 'w+b') as log:
        sys.stdout.flush()
        sys.stderr.flush()
        saved = os.dup(1), os.dup(2)
        os.dup2(log.fileno(), 1)
        os.dup2(log.fileno(), 2)
        try:
            result = unittest.TextTestResult(unittest.runner._WritelnDecorator(sys.stderr), True, 1)
            with warnings.catch_warnings():
                warnings.simplefilter('default')  # as unittest's own runner does
                unittest.TestLoader().discover(folder, pattern).run(result)
            result.printErrors()
            for test, reason in result.skipped:
                print(f'SKIP {test.id()}: {reason}', file=sys.stderr)
        finally:
            sys.stdout.flush()
            sys.stderr.flush()
            for fd, copy in zip((1, 2), saved):
                os.dup2(copy, fd)
                os.close(copy)
        log.seek(0)
        output = log.read().decode(errors='replace')
    return output, result.wasSuccessful(), Counter({
        'run': result.testsRun, 'failures': len(result.failures), 'errors': len(result.errors),
        'skipped': len(result.skipped), 'expected failures': len(result.expectedFailures),
        'unexpected successes': len(result.unexpectedSuccesses)})


def outcome(future, log):
    """A module's output and counts. When a worker process dies (a test killed it or called `os._exit`), the pool
    stops and every module not finished by then, the one that killed it among them, is an error after what it wrote."""
    try:
        return future.result()
    except BrokenProcessPool:
        written = log.read_text(errors='replace') if log.exists() else ''
        return (f'{written}\n{unittest.TextTestResult.separator1}\nERROR: {log.name}: no result, a worker process '
                f'died before it finished\n', False, Counter(run=1, errors=1))


def main():
    folder = Path.cwd()
    sys.path[0] = str(folder)  # as under `python3 -m unittest`: the folder's modules, not this one's
    selected = [folder / name for name in sys.argv[1:]] or folder.glob('test_*.py')
    modules = sorted(selected, key=lambda path: (-path.stat().st_size, path.name))
    cpus = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count() or 1
    started = time.monotonic()
    # Forked or spawned, the workers are this process's children, so their CPU counts as this command's; under
    # Linux's default (a fork server) it would count nowhere. A fork, with no thread started yet, skips the new
    # interpreter and imports a spawned worker costs (about a third of the CPU the workers add); macOS spawns.
    context = get_context('fork' if sys.platform == 'linux' else 'spawn')
    with tempfile.TemporaryDirectory() as logs, \
            ProcessPoolExecutor(max(1, min(WORKERS, cpus, len(modules))), context) as pool:
        logs = [Path(logs, path.name) for path in modules]
        futures = [pool.submit(run_module, str(folder), path.name, log) for path, log in zip(modules, logs)]
        results = [outcome(future, log) for future, log in zip(futures, logs)]
    seconds = time.monotonic() - started
    for output, passed, _ in sorted(results, key=lambda result: not result[1]):
        print(output, end='', file=sys.stderr)
    total = sum((counts for _, _, counts in results), Counter())
    ok = total['run'] > 0 and all(passed for _, passed, _ in results)
    words = [f'{key}={total[key]}' for key in ('failures', 'errors', 'skipped', 'expected failures',
                                               'unexpected successes') if total[key]]
    print(f'{unittest.TextTestResult.separator2}\nRan {total["run"]} test{"s" * (total["run"] != 1)} in '
          f'{seconds:.3f}s\n\n{"OK" if ok else "FAILED" if total["run"] else "NO TESTS RAN"}'
          + (f' ({", ".join(words)})' if words else ''), file=sys.stderr)
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())

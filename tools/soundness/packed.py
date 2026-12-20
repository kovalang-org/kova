"""Run the two passes, with independently resumable check and execution receipts."""

from collections import Counter
from contextlib import ExitStack, closing, contextmanager
from itertools import batched, chain
import json
from pathlib import Path
import resource
import shutil
import sqlite3
import tempfile
from time import monotonic

from driver import BatchEnd, COLUMNS, GOOD, batch_check, call, execute, run_result, single_check, verdict
from packs import MANIFEST, MODES, SOURCE, Shape, classify, place, shape
import slices
from source_layout import source_target

CHECK_CHUNK = 32


@contextmanager
def receipts(path, plan):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute('CREATE TABLE IF NOT EXISTS receipt (kind TEXT, id TEXT, data TEXT, PRIMARY KEY (kind, id))')
        db.execute('CREATE TABLE IF NOT EXISTS plan (id TEXT PRIMARY KEY)')
        db.execute('CREATE TABLE IF NOT EXISTS check_retry (id TEXT PRIMARY KEY)')
        identity = slices.plan_id(plan)
        db.execute('INSERT OR IGNORE INTO plan VALUES (?)', (identity,))
        if db.execute('SELECT id FROM plan').fetchall() != [(identity,)]:
            raise ValueError(f'{path}: receipts belong to a different plan')
        db.commit()
        yield db


def load(db):
    checks, runs = {}, {}
    for kind, key, data in db.execute('SELECT kind, id, data FROM receipt'):
        if kind not in ('check', 'run'):
            raise ValueError(f'unknown receipt kind {kind!r}')
        value = json.loads(data)
        if kind == 'run':
            if not isinstance(value, dict) or not {'representative', 'status', 'log'} <= value.keys():
                raise ValueError(f'{key}: incomplete run receipt')
            rep, status, log_name = (value[f] for f in ('representative', 'status', 'log'))
            if (not isinstance(rep, str) or not rep or not isinstance(status, str) or not status or
                    not ((log_name is None and status == 'pass') or (isinstance(log_name, str) and log_name))):
                raise ValueError(f'{key}: invalid run receipt')
            runs[key] = value
        else:
            checks[key] = value
    return checks, runs


def recorder(db, kind, cache):
    n = 0

    def record(entries):
        nonlocal n
        db.executemany('INSERT INTO receipt VALUES (?, ?, ?)',
                       ((kind, key, json.dumps(value)) for key, value in entries.items()))
        cache.update(entries)
        n += len(entries)
        if kind == 'run' or n >= 64:
            db.commit()
            n = 0

    return record


def log(directory, name, text):
    directory.mkdir(exist_ok=True)
    (directory / name).write_text(text, encoding='utf-8')


class Runner:
    def __init__(self, root, scratch, logs, kova, env, stop, plan):
        self.root = root
        self.scratch = scratch
        self.logs = logs
        self.kova = kova
        self.env = env
        self.stop = stop
        self.plan = plan

    def copy_row(self, row, pkg):
        source = self.root / row
        for path in slices.row_files(source):
            slices.checkpoint(self.stop.requested)
            (pkg / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source / path, pkg / path)
        if slices.row_digest(pkg, self.stop.requested) != self.plan['inputs_sha256'][row]:
            raise ValueError(f'{source}: inputs changed after planning; use a new receipt directory')

    def check_result(self, row, expect, src, checked):
        result, output = verdict(row, expect, checked)
        if result[5] == 'fail':
            log(self.logs, f'{row}.check.out', output)
        key = shape(row, result[1], src) if result[5] == 'accepted' else None
        if key is not None and not self.plan['pack']:
            key = Shape('row:' + row, None, key.thread)
        if key is not None and src is None:
            # Unknown package inputs may start tasks through other files.
            key = Shape(key.group, None, True)
        return [result, [key.group, key.test, key.thread] if key else None]

    def check(self, rows, standalone):
        with ExitStack() as clean:
            # Keep the same parent/depth as standalone copies, including for `..`.
            paths = [Path(clean.enter_context(tempfile.TemporaryDirectory(dir=self.scratch))) for _ in rows]
            targets = [path / source_target(self.root / row).relative_to(self.root / row)
                       for row, path in zip(rows, paths, strict=True)]
            items = {}
            census = []

            def finish(i, checked):
                row, expect, src = items[i]
                receipt = self.check_result(row, expect, src, checked)
                if census:
                    receipt.append([str(paths[i]), census.pop(0)])
                results[row] = receipt

            def prepare(i):
                row, pkg = rows[i], paths[i]
                try:
                    self.copy_row(row, pkg)
                except slices.Stopped:
                    return False
                files = {p.name for p in pkg.iterdir()}
                items[i] = (row, (pkg / 'expect').read_text().split(),
                            (pkg / SOURCE).read_bytes() if files == {'expect', SOURCE} else None)
                return True

            timeout = self.plan['timeout']
            results = {}
            if standalone:
                if not prepare(0):
                    return None
                checked = single_check(self.kova, paths[0], self.env, timeout, self.stop, census)
                if checked is None:
                    return results, rows[0]  # Rotate another interrupted check to the tail.
                finish(0, checked)
                return results, None

            index = 0
            while index < len(rows) and not self.stop.requested():
                start = index
                records, recover = batch_check(self.kova, targets[start:], self.scratch, self.env, timeout, self.stop,
                                               prepare=lambda i: prepare(start + i), census=census)
                for checked in records:
                    finish(index, checked)
                    index += 1
                if recover is None:
                    continue  # Complete, or a row timed out and its untouched suffix gets a new child.
                row = rows[index]
                if recover == BatchEnd.INTERRUPTED:
                    return results, row
                # Only the row without a valid frame needs replay. Restore what
                # formatting may have changed in its copy before checking alone.
                pkg = paths[index]
                shutil.rmtree(pkg)
                pkg.mkdir()
                try:
                    self.copy_row(row, pkg)
                except slices.Stopped:
                    return results, row
                checked = single_check(self.kova, pkg, self.env, timeout, self.stop, census)
                if checked is None:
                    return results, row
                finish(index, checked)
                index += 1
            return results, None

    def run_pack(self, batch):
        mode, entries = batch
        with tempfile.TemporaryDirectory(dir=self.scratch) as tmp:
            pkg = Path(tmp)
            labels = {}
            standalone = entries[0][1].test is None
            try:
                if standalone:
                    row, key, expected = entries[0]
                    self.copy_row(row, pkg)
                else:
                    (pkg / 'kova.toml').write_text(MANIFEST)
                    for i, (row, key, expected) in enumerate(entries):
                        slices.checkpoint(self.stop.requested)
                        src = (self.root / row / SOURCE).read_bytes()
                        if shape(row, expected, src) != key:
                            raise ValueError(f'{row}: source changed after checking; use a new receipt directory')
                        labels[place(pkg, i, key, src)] = key.group
            except slices.Stopped:
                return None
            timeout = self.plan['timeout']
            flags = [*MODES[mode], f'--internal-test-timeout={timeout}']
            if self.plan['verify_lowered']:
                flags.append('--internal-verify-lowered')
            argv = [self.kova, 'test', *flags, source_target(pkg).relative_to(pkg)]
            # Allow every child its own budget, plus time to build, reap and report.
            # The enclosing slice deadline still caps the invocation.
            result = call(argv, pkg, self.env, timeout + len(entries) * (timeout + 5), self.stop)
            if result is None:
                return None
        rc, out, err = result
        if standalone:
            outcome = run_result(rc, out, err)
            if outcome == ('panic' if expected == 'panic' else 'pass'):
                outcome = 'pass'
            elif outcome == 'pass':
                outcome = 'missing-panic'
            results = {key.group: outcome}
        else:
            results = {labels[label]: value for label, value in classify(rc, out, err, labels).items()}
        failures = [g for g, status in results.items() if status != 'pass']
        if failures:
            name = entries[0][0] + '.' + mode + '.run.out'
            mapping = '\n'.join(f'{label}\t{row}\t{key.group}' for label, (row, key, _) in
                                zip(labels or ['standalone'], entries))
            log(self.logs, name, mapping + '\n' + out + err)
        return {run_id(mode, key.group): {'status': results[key.group], 'representative': row,
                                         'flags': flags, 'log': name if failures else None}
                for row, key, _ in entries}


def run_id(mode, group):
    return mode + ':' + group


def modes(key, selected):
    return (selected,) if selected else key.modes


def batches(rows, checks, runs, size, selected):
    pending = {mode: [] for mode in MODES}
    seen = set()
    for row in rows:
        result, fields = checks[row][:2]
        if fields is None:
            continue
        key = Shape(*fields)
        if key.group in seen:
            continue
        seen.add(key.group)
        entry = (row, key, result[1])
        for mode in modes(key, selected):
            if run_id(mode, key.group) in runs:
                continue
            if key.test is None:
                yield mode, [entry]
                continue
            group = pending[mode]
            group.append(entry)
            if len(group) == size:
                yield mode, group
                pending[mode] = []
    for mode, group in pending.items():
        if group:
            yield mode, group


def timed(phase, n, unit, task):
    start = monotonic()
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    task()
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    elapsed = monotonic() - start
    cpu = (after.ru_utime - before.ru_utime) + (after.ru_stime - before.ru_stime)
    print(f'{phase}: {n()} {unit}; {elapsed:.2f} s wall; {cpu:.2f} s child CPU', flush=True)


def work(root, rows, directory, kova, env, stop, plan, jobs, verdict_only):
    with slices.lock(directory / 'packed.lock'), receipts(directory / 'packed.sqlite3', plan) as db, \
            tempfile.TemporaryDirectory(prefix='kova-matrix-', dir='/var/tmp') as scratch:
        # Keep compiler temporary output off the host's small /tmp tmpfs too.
        runner = Runner(root, scratch, directory / 'logs', kova, dict(env, TMPDIR=scratch), stop, plan)
        checks, runs = load(db)
        before = len(checks)
        record = recorder(db, 'check', checks)
        retry_order = [row for row, in db.execute('SELECT id FROM check_retry ORDER BY rowid')]
        retries = set(retry_order)
        selected = set(rows) if retries else set()
        # Never let a row cut off by the previous slice hold its neighbors again.
        # Give untouched rows the batch slots; run deferred rows alone in FIFO order.
        fresh = batched((r for r in rows if r not in checks and r not in retries), CHECK_CHUNK)
        deferred = ((r,) for r in retry_order if r in selected and r not in checks)

        def save(result):
            entries, retry = result
            if retry is not None:
                # REPLACE gives an existing retry a new rowid at the end of the queue.
                db.execute('INSERT OR REPLACE INTO check_retry VALUES (?)', (retry,))
            db.executemany('DELETE FROM check_retry WHERE id = ?', ((r,) for r in entries if r in retries))
            record(entries)

        timed('verdict', lambda: len(checks) - before, 'rows',
              lambda: execute(chain(fresh, deferred), jobs, stop, lambda batch: runner.check(batch, batch[0] in retries), save))
        db.commit()
        if any(r not in checks for r in rows):
            return 75
        if verdict_only:
            totals = Counter(checks[r][0][5] for r in rows)
            print(f"{len(rows)} verdicts: {totals['accepted']} accepted, "
                  f"{totals['expected-reject']} expected rejects, {totals['fail']} failed", flush=True)
            return int(totals['fail'] != 0)
        before = len(runs)
        todo = list(batches(rows, checks, runs, plan['pack_size'], plan['mode']))
        timed('execution', lambda: len(runs) - before, 'group-mode receipts',
              lambda: execute(todo, jobs, stop, runner.run_pack, recorder(db, 'run', runs)))
        return 75 if len(runs) - before < sum(len(entries) for _, entries in todo) else 0


def coverage(plan, checks, runs):
    rows, results, groups = {}, [], {}
    planned_rows = set(plan['rows'])
    for row in plan['rows']:
        if row not in checks:
            rows[row] = {'group': None, 'outcome': 'missing-verdict'}
            results.append((row, '-', '-', '', '-', 'missing-verdict', 'INCOMPLETE'))
            continue
        result, fields = checks[row][:2]
        if (len(result) != len(COLUMNS) or result[0] != row or
                result[5] not in ('accepted', 'expected-reject', 'fail') or
                (fields is not None) != (result[5] == 'accepted')):
            raise ValueError(f'{row}: invalid verdict receipt')
        if fields is None:
            rows[row] = {'group': None, 'outcome': result[5]}
        else:
            key = Shape(*fields)
            group = groups.setdefault(key.group, {'runs': {
                mode: runs.get(run_id(mode, key.group)) for mode in modes(key, plan['mode'])}})
            got = group['runs']
            for mode, value in got.items():
                if value is None:
                    continue
                representative = value['representative']
                rep = checks.get(representative)
                if representative not in planned_rows or not rep or rep[1] != fields or rep[0][5] != 'accepted':
                    raise ValueError(f'{key.group}: invalid {mode} receipt')
            failures = [mode for mode, value in got.items() if value is not None and value['status'] != 'pass']
            missing = [mode for mode, value in got.items() if value is None]
            outcome, detail = (('fail', 'RUNFAIL') if failures else ('missing-run', 'INCOMPLETE')
                               if missing else ('pass', 'ok'))
            status = ','.join(f"{mode}:{value['status'] if value is not None else 'missing'}" for mode, value in got.items())
            result = [*result[:4], status, outcome, detail]
            rows[row] = {'group': key.group, 'outcome': outcome}
        results.append(result)
    missing = [r for r, v in rows.items() if v['outcome'].startswith('missing-') or
               (v['group'] and any(run is None for run in groups[v['group']]['runs'].values()))]
    wanted_runs = {run_id(mode, g) for g, entry in groups.items() for mode in entry['runs']}
    return {
        'plan': slices.plan_id(plan), 'rows': rows, 'groups': groups,
        'covered': sorted(rows.keys() - set(missing)), 'missing': missing,
        'unexpected': sorted(checks.keys() - rows.keys()),
        'unexpected_runs': sorted(runs.keys() - wanted_runs),
    }, results


def merge(plan, directory, out=None):
    out = out or directory
    with slices.lock(directory / 'packed.lock'), receipts(directory / 'packed.sqlite3', plan) as db:
        checked, ran = load(db)
        report, results = coverage(plan, checked, ran)
        path = out / 'coverage.json'
        slices.atomic_write(path, slices.json_text(report))
        slices.atomic_write(out / 'results.tsv', '\t'.join(COLUMNS) + '\n' +
                            ''.join('\t'.join(r) + '\n' for r in results))
    fields = ('covered', 'missing', 'unexpected', 'unexpected_runs', 'groups')
    print('coverage: ' + ', '.join(f'{len(report[k])} {k}' for k in fields) + f'; {path}')
    by = Counter(r[5] for r in results)
    print(f'{len(results)} programs: ' + ', '.join(f'{k} {v}' for k, v in sorted(by.items())), flush=True)
    for row in results:
        if row[5] not in GOOD:
            print('\t'.join(row))
    return int(bool(by.keys() - GOOD or any(report[k] for k in fields[1:4])))

#!/usr/bin/env python3
"""Check the unchanged Lox interpreter against the frozen scoreboard actions."""

import json
import os
from pathlib import Path
import shutil
import sys

from core_check import ROOT, oracle, outcome, run_command

sys.path.insert(0, str(ROOT / 'bench'))
import scoreboard_inputs as score

DIAGNOSTICS = ('lox-suite/assignment/grouping.lox', 'lox-suite/call/num.lox', 'lox-cli-numeric')


def stable_output(action, output):
    score.oracle(action, 'core', output)
    rows = output.splitlines(keepends=True)
    name = action['benchmark']
    if name in ('equality', 'string_equality'):
        return rows[::2]
    if name == 'zoo_batch':
        # The elapsed-time loop chooses the number of batches. The frozen
        # oracle checks both counters and requires the exact work per batch.
        return []
    return rows[:-1]


def check(kova, out):
    out.mkdir()
    manifest = score.open_frozen(out, (*score.LOX_ROWS, *DIAGNOSTICS), references=False)
    package = ROOT / 'bench/lox/kova'
    env = dict(os.environ, LC_ALL='C', XDG_CACHE_HOME=str(out / 'cache'))
    artifacts = {}
    for flag in ('--internal-checked-heap', '--sanitize'):
        for route in ('core', 'llvm'):
            lane = f'{route}-{flag[2:]}'
            work = out / lane
            source = out / (lane + '-source') / 'lox'
            shutil.copytree(package, source)
            if route == 'llvm':
                built = oracle(kova, work, source, env, flags=[flag])
            else:
                reports = work / 'reports'
                reports.mkdir(parents=True)
                built = run_command([kova, 'build', '--out-dir=.', flag, source], cwd=work, capture_output=True, timeout=60,
                                    env=dict(env, KOVA_INTERNAL_BACKEND_REPORT=str(reports)))
                assert built.returncode == 0, (lane, built)
                report, = reports.glob('*.jsonl')
                row = json.loads(report.read_bytes())
                assert row['built'] and row['nonempty_roots'] == [True], row
                assert row['closure_complete'] and not row['gaps'], row
                print(lane, f'{row["covered_checked_entries"]}/{row["checked_entries"]} checked entries, '
                            f'{row["generated_entries"]} recipes', flush=True)
            assert built.returncode == 0, (lane, built)
            artifacts[lane] = (work / 'lox', flag)
    for key in (*score.LOX_ROWS, *DIAGNOSTICS):
        action = score.action(out, manifest, key) if key in score.LOX_ROWS else manifest['actions'][key]
        argv = [out / 'final/oracle' / action['input']] if 'input' in action else action['argv']
        stable = {}
        full = key.endswith('/full')
        for lane, (exe, flag) in artifacts.items():
            # Smoke and full use the same interpreter image. Keep ASan on the
            # short inputs and diagnostics; the full inputs run with heap checks.
            if full and flag == '--sanitize':
                continue
            got = run_command([exe, *argv], cwd=exe.parent, env=env, capture_output=True, timeout=180,
                              input=action.get('stdin', '').encode())
            if action['kind'] == 'lox':
                assert (got.returncode, got.stderr) == (0, b''), (key, lane, got)
                stable[lane] = stable_output(action, got.stdout)
            else:
                err = action.get('stderr')
                if err is None:
                    err = ''.join(f'[line {line}] {error}\n' for line, error in action['errors'])
                assert outcome(got) == (action['status'], action['stdout'].encode(), err.encode()), (key, lane, got)
        if stable:
            assert all(rows == next(iter(stable.values())) for rows in stable.values()), (key, stable)
        checks = 'heap' if full else 'heap and ASan'
        print(f'core: {key} matches the frozen oracle on core and LLVM ({checks})', flush=True)


if __name__ == '__main__':
    check(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve())

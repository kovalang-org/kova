#!/usr/bin/env python3
"""One smoke reading on x86-64 Linux and a Windows VM on that host: bench/windows.py VM OUT."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import time


def sample(argv, cwd, action=None):
    action = action or {}
    discard = action.get('discard_stdout')
    start = time.perf_counter_ns()
    run = subprocess.run(argv, cwd=cwd, env=os.environ | action.get('env', {}), timeout=300,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL if discard else subprocess.PIPE,
                         stderr=subprocess.PIPE)
    elapsed = time.perf_counter_ns() - start
    if run.returncode or (action and run.stderr and not discard):
        raise ValueError(f'exit {run.returncode}: {(run.stderr or run.stdout or b"")[:300]!r}')
    output = run.stderr if discard else run.stdout
    if 'expected_sha256' in action:
        if hashlib.sha256(output).hexdigest() != action['expected_sha256']:
            raise ValueError('output digest differs')
        output = b''
    return elapsed, output


def measure(folder, kova):
    """The same commands on both systems. The guest has just this file and the Python standard library."""
    rows = json.loads((folder / 'rows.json').read_text())
    results = {}
    for verb in ('check', 'build', 'test'):
        try:
            elapsed, _ = sample([kova, verb, '--no-cache', 'streams'], folder)
            results[verb] = dict(ns=elapsed)
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            results[verb] = dict(error=str(exc))
    for name, actions in rows.items():
        try:
            _, built = sample([kova, 'build', '--release', f'--out-dir=out/{name}', f'src/{name}'], folder)
            path, = built.decode().splitlines()
            exe = folder / path
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            results.update({key: dict(error=f'build: {exc}') for key in actions})
            continue
        for key, action in actions.items():
            try:
                argv = [exe, *action['argv']]
                first, warm = sample(argv, folder, action)
                elapsed, output = sample(argv, folder, action)
                results[key] = dict(ns=elapsed, first_ns=first,
                                    outputs=[base64.b64encode(data).decode() for data in (warm, output)])
            except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
                results[key] = dict(error=str(exc))
    return dict(system=platform.platform(), cpus=os.cpu_count(), results=results)


def fixtures(folder):
    import targets
    import scoreboard_inputs as inputs
    from common import ROOT

    shutil.copytree(ROOT / 'tests/cases/effects/streams', folder / 'streams')
    selected = set(inputs.select(None, False))
    rows = {}
    for src, name, keys in inputs.packages():
        shutil.copytree(src, folder / 'src' / name)
        actions = rows[name] = {}
        for key in keys:
            if key in selected:
                action = targets.row_action(key, folder)
                action['argv'] = [arg.removeprefix(f'{folder}/') for arg in action['argv']]
                actions[key] = action
    (folder / 'rows.json').write_text(json.dumps(rows))
    return {key: action for actions in rows.values() for key, action in actions.items()}


def report(out, sha, actions, linux, windows, loads):
    import scoreboard_inputs as inputs
    from common import table

    lines, errors = [], []
    for key in ['check', 'build', 'test', *actions]:
        times = []
        for system in (linux, windows):
            row = system['results'][key]
            if key in actions and 'error' not in row:
                warm, measured = row.pop('outputs')
                if 'expected_sha256' not in actions[key]:
                    try:
                        for data in (warm, measured):
                            inputs.oracle(actions[key], 'native', base64.b64decode(data, validate=True))
                    except ValueError as exc:
                        row['error'] = str(exc)
            if 'error' in row:
                errors.append(f'{key} ({system["system"]}): {row["error"]}')
                # Diagnostics can include local paths. Keep them on stderr, not in the receipt.
                row.clear()
                row['error'] = 'not measured'
                times.append(None)
            else:
                times.append(row['ns'])
        ratio = f'{times[1] / times[0]:.2f}×' if all(times) else '—'
        lines.append([key, *(f'{t/1e6:.3f}' if t else '—' for t in times), ratio])
    out.mkdir(exist_ok=True, parents=True)
    receipt = dict(commit=sha, host_load=loads, linux=linux, windows=windows)
    (out / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n')
    (out / 'REPORT.md').write_text(f'# Windows x86-64 vs Linux at {sha[:9]}\n\n'
                                   'Wall time, one run. Compiler: `streams` without caches. Programs: release, after one warm-up.\n\n'
                                   + table('Row,Linux ms,Windows ms,Windows / Linux', lines) + '\n')
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


def main():
    import targets
    from common import ROOT, kova_at
    from windows_cases import on_vm

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('vm')
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    sha = kova_at.resolve('HEAD')
    kova = kova_at.install(sha) / 'bin/kova'
    with tempfile.TemporaryDirectory() as scratch:
        folder = Path(scratch) / 'cases'
        actions = fixtures(folder)
        shutil.copy(__file__, folder)
        subprocess.run([sys.executable, ROOT / 'tools/windows_compiler.py', folder / 'bin'],
                       env=dict(os.environ, KOVA=str(kova)), check=True)
        loads = [targets.gate(targets.MAX_LOAD, targets.load, 'Linux')['load']]
        results = folder.with_name('results.json')
        on_vm(args.vm, folder, results, script='windows.py')
        windows = json.loads(results.read_bytes())
        loads.append(targets.gate(targets.MAX_LOAD, targets.load, 'Linux')['load'])
        linux = measure(folder, kova)
        loads.append(targets.load())
        return report(args.out, sha, actions, linux, windows, loads)


if __name__ == '__main__':
    if os.name == 'nt':
        folder = Path(sys.argv[1]).resolve()
        Path(sys.argv[2]).write_text(json.dumps(measure(folder, folder / 'bin/kova.exe')))
    else:
        sys.exit(main())

#!/usr/bin/env python3
"""Check the unchanged Lox interpreter against the frozen scoreboard actions."""

import json
import os
from pathlib import Path
import shutil
import sys

from core_check import ROOT, run_command

sys.path.insert(0, str(ROOT / 'bench'))
import scoreboard_inputs as score

MODES = {'heap': '--internal-checked-heap', 'asan': '--sanitize'}


def inventory(root, mode):
    directory = root / 'bench/frozen/oracle'
    manifest = json.loads((directory / 'manifest.json').read_bytes())
    for key in (*score.LOX_ROWS, *score.LOX_DIAGNOSTICS):
        if mode == 'asan' and key.endswith('/full'):
            continue
        action = manifest['actions'][score.action_key(key)]
        if 'input' in action:
            path = directory / action['input']
            if score.digest(path) != manifest['files']['oracle/' + action['input']]:
                raise ValueError(f'{key}: changed input')
            argv = [str(path)]
        else:
            argv = action['argv']
        yield dict(key=key, argv=argv, stdin=action.get('stdin', '')), action


def check_output(action, result):
    status, stdout, stderr = result
    if action['kind'] != 'lox':
        err = action.get('stderr')
        if err is None:
            err = ''.join(f'[line {line}] {error}\n' for line, error in action['errors'])
        if (status, stdout, stderr) != (action['status'], action['stdout'], err):
            raise ValueError(f'unexpected diagnostic: {result!r}')
        return
    if status != 0 or stderr != '':
        raise ValueError(f'interpreter failed: {result!r}')
    # Check field counts, finite times and (for zoo_batch) positive integral
    # batches and the exact work per batch. Only the times and batch count vary.
    score.oracle(action, 'core', stdout.encode())
    name = action['benchmark']
    if name == 'zoo_batch':
        return
    rows = stdout.splitlines(keepends=True)
    stable = rows[::2] if name in ('equality', 'string_equality') else rows[:-1]
    # The scoreboard records zoo numerically; retain the exact spelling from
    # the LLVM interpreter as well as the independent numeric check above.
    expected = ['1.0000002E7'] if name == 'zoo' and action['size'] == 'full' else action['expected']
    if stable != [line + '\n' for line in expected]:
        raise ValueError(f'unexpected stable rows: {stable!r}')


def command(mode, work):
    return ['build', '--internal-verify-lowered', '--out-dir=.', MODES[mode], str(work / 'lox-source/lox')]


def validate(path, digest, out, root=ROOT):
    """Recheck raw results, not the runner's exit status or a count of passes."""
    try:
        builds = json.loads(path.read_bytes())
        for mode, build in zip(MODES, builds, strict=True):
            args = command(mode, out / mode)
            if build['compiler_sha256'] != digest or build['args'] != args:
                return [f'{mode}: wrong compiler or build command']
            if build['binary'] != score.digest(out / mode / 'lox'):
                return [f'{mode}: interpreter changed']
            image = build['image']
            link, target, runtime = (('written', 'x86_64_linux_musl', {'checked_heap': {}}) if mode == 'heap'
                                     else ('system', 'x86_64_linux_gnu', {'sanitized': 'address'}))
            if (image['input'] != args[-1] or image['action'] != 'build' or image['tier'] != 'dev'
                    or (image['link'], image['target'], image['runtime']) != (link, target, runtime)
                    or not image['built'] or not image['closure_complete'] or image['gaps'] or image['unresolved']
                    or image['requested_roots'] != ['main'] or image['admitted_roots'] != ['main']
                    or image['nonempty_roots'] != [True]):
                return [f'{mode}: wrong or incomplete backend report']
            for (spec, action), run in zip(inventory(root, mode), build['runs'], strict=True):
                if run['spec'] != spec or run['binary'] != build['binary']:
                    return [f'{mode}: wrong interpreter or action for {spec}']
                check_output(action, run['result'])
    except (OSError, ValueError, TypeError, KeyError, AttributeError) as error:
        return [f'invalid Lox receipt: {error}']
    return []


def check(kova, out, receipt):
    out.mkdir()
    env = dict(os.environ, LC_ALL='C', XDG_CACHE_HOME=str(out / 'cache'))
    digest = score.digest(kova)
    builds = []
    for mode in MODES:
        work = out / mode
        reports = work / 'reports'
        reports.mkdir(parents=True)
        args = command(mode, work)
        shutil.copytree(ROOT / 'bench/lox/kova', args[-1])
        built = run_command([kova, *args], cwd=work, capture_output=True, timeout=60,
                            env=dict(env, KOVA_INTERNAL_BACKEND_REPORT=str(reports)))
        if built.returncode or any(line.startswith(b'unhandled:') for line in built.stderr.splitlines()):
            raise ValueError(built)
        report, = reports.glob('*.jsonl')
        image = json.loads(report.read_bytes())
        print(mode, f'{image["covered_checked_entries"]}/{image["checked_entries"]} checked entries, '
                    f'{image["generated_entries"]} recipes', flush=True)
        exe = work / 'lox'
        runs = []
        builds.append(dict(compiler_sha256=digest, args=args, image=image, binary=score.digest(exe), runs=runs))
        for spec, action in inventory(ROOT, mode):
            got = run_command([exe, *spec['argv']], cwd=work, env=env, capture_output=True, timeout=180,
                              input=spec['stdin'].encode())
            result = [got.returncode, got.stdout.decode(), got.stderr.decode()]
            runs.append(dict(spec=spec, binary=score.digest(exe), result=result))
            print(mode, spec['key'], flush=True)
            check_output(action, result)
    receipt.write_text(json.dumps(builds))
    if errors := validate(receipt, digest, out):
        raise ValueError(errors)


if __name__ == '__main__':
    check(Path(sys.argv[1]).resolve(strict=True), Path(sys.argv[2]).resolve(), Path(sys.argv[3]))

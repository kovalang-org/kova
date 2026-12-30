#!/usr/bin/env python3
"""The lane of programs for a browser, `browser-wasm`:

  tools/browser_lane.py KOVA REPORT [--sample]

It runs every case's programs in node, or with `--sample` those of a fixed sample (`pass_sample`), whose rows go to
REPORT and are judged by tests/targets/browser-wasm.txt (target_cases.py), difftest's seeds, seven programs of bench/, development and release, in headless Chrome and
Firefox, whose output must be that of the native program, a page that waits for JavaScript (`tests/probes/page-promises`)
there too, the playground compiler in a Worker, and the runtime's own suite in all three
(runtime_conformance.py). It fails on a machine that lacks one of the browsers, node or Emscripten's `emcc`, which the
cases with C need."""

import difflib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import browser
import runtime_browser
import target_cases

ROOT = target_cases.ROOT
TARGET = 'browser-wasm'
PROGRAMS = ('sort', 'lru', 'map', 'spectralnorm', 'nbody', 'json', 'trees')
SECONDS = 900  # for all of them in one browser


def cases(kova, report, sampled):
    names = target_cases.pass_sample(target_cases.PASSES[TARGET], target_cases.case_paths()) if sampled else None
    only = ['--filter=' + ','.join(f'={name}' for name in sorted(names))] if sampled else []
    ran = subprocess.run([*target_cases.DELEGATED, sys.executable, '-B', 'tools/gate/check_cases.py', kova, 'tests/cases',
                          *target_cases.PASSES[TARGET].flags, *only, f'--jobs={target_cases.CASE_JOBS}', f'--report={report}'],
                         cwd=ROOT, env=os.environ | target_cases.run_env(TARGET))
    judged = target_cases.check(TARGET, report, scope=names, sampled=sampled)
    sys.stdout.flush()  # Before what the next command writes.
    return judged == 0 and ran.returncode in (0, 1, 125)


def built(kova, scratch):
    """Each program's module, by its name, and what the native program printed."""
    files, printed = [], {}
    for name in PROGRAMS:
        package = scratch / name
        shutil.copytree(ROOT / f'bench/{name}/kova', package, ignore=shutil.ignore_patterns('kova-out'))
        for mode, flags in ('dev', []), ('release', ['--release']):
            native = subprocess.run([kova, 'run', *flags], cwd=package, stdout=subprocess.PIPE, text=True, check=True)
            subprocess.run([kova, 'build', *flags, f'--target={TARGET}'], cwd=package,
                           env=os.environ | target_cases.run_env(TARGET), check=True)
            files.append(Path(shutil.copy(package / f'kova-out/{TARGET}/{mode}/app.wasm', scratch / f'{name}-{mode}.wasm')))
            printed[files[-1].name] = native.stdout.rstrip()
    return files, printed


def programs(kova):
    with tempfile.TemporaryDirectory(prefix='kova-browser-lane-') as scratch:
        files, printed = built(kova, Path(scratch))
        wrong = 0
        for engine in browser.BROWSERS:
            try:
                ran = runtime_browser.in_browser(engine, browser.find(engine), files, SECONDS)
            except browser.Failed as error:
                print(f'FAIL: browser programs in {engine}: {error}')
                wrong += len(files)
                continue
            for file, (said, passed) in zip(files, ran, strict=True):
                if not passed or said.rstrip() != printed[file.name]:
                    wrong += 1
                    print(f'FAIL: {file.name} in {engine}: {json.dumps(said[:500])}, not {json.dumps(printed[file.name][:500])}')
    print(f'browser programs: {len(files)} in {" and ".join(browser.BROWSERS)}, {wrong} unlike native', flush=True)
    return wrong == 0


def pages(kova):
    """The page of the probe `page-promises`, which says in a browser what it says in node."""
    probe = ROOT / 'tests/probes/page-promises'
    wanted = (probe / 'expected.txt').read_text()
    script = 'const { check, MODES } = await import("/check.mjs"); await give(await check("/page", MODES));'
    wrong = 0
    with tempfile.TemporaryDirectory(prefix='kova-browser-lane-') as scratch:
        for mode, flags in ('dev', []), ('release', ['--release']):
            page = Path(scratch) / mode
            subprocess.run([kova, 'build', *flags, f'--target={TARGET}', f'--out-dir={page}', probe],
                           env=os.environ | target_cases.run_env(TARGET), check=True)
            files = {f'/page/{path.relative_to(page)}': path.read_bytes() for path in page.rglob('*') if path.is_file()}
            files['/check.mjs'] = (probe / 'check.mjs').read_bytes()
            for engine in browser.BROWSERS:
                try:
                    said = browser.run(browser.find(engine), engine, files, script, SECONDS)
                except browser.Failed as error:
                    said = f'{error}\n'
                if said != wanted:
                    wrong += 1
                    print(f'FAIL: page-promises, {mode}, in {engine}:')
                    print(''.join(difflib.unified_diff(wanted.splitlines(True), said.splitlines(True), 'expected.txt', engine)))
    print(f'browser pages: 2 in {" and ".join(browser.BROWSERS)}, {wrong} wrong', flush=True)
    return wrong == 0


def main(kova, report, sampled):
    missing = runtime_browser.missing() or ', '.join(
        [*(name for name, path in runtime_browser.engines().items() if not path), *target_cases.missing_cross_c_tools(TARGET)])
    if missing:
        print(f'FAIL: {TARGET}: this machine lacks {missing}')
        return 1
    kova = str(Path(kova).resolve())
    parts = [cases(kova, Path(report).resolve(), sampled),
             subprocess.run([sys.executable, '-B', 'tools/difftest.py', kova, f'--target={TARGET}',
                             f'--seeds={target_cases.DIFFTEST_SEEDS}', '--memory=0..15'], cwd=ROOT).returncode == 0,
             programs(kova),
             pages(kova),
             subprocess.run([sys.executable, '-B', 'tools/playground/smoke.py', kova], cwd=ROOT,
                            env=os.environ | target_cases.run_env(TARGET)).returncode == 0,
             subprocess.run([sys.executable, '-B', 'tools/runtime_conformance.py', TARGET], cwd=ROOT).returncode == 0]
    return int(not all(parts))


if __name__ == '__main__':
    if len(sys.argv) not in (3, 4) or sys.argv[3:] not in ([], ['--sample']):
        sys.exit(__doc__)
    sys.exit(main(*sys.argv[1:3], sampled=len(sys.argv) == 4))

"""Run the Android cases on ANDROID_SERIAL, with the development compiler and NDK r28+."""

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import android_app
import build_android
import runtime_conformance
import target_cases
from gate import case_files, case_program, check_cases

TARGETS = {'android-arm64': 'aarch64-linux-android29', 'android-x86_64': 'x86_64-linux-android29'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=TARGETS)
    parser.add_argument('report', type=Path)
    parser.add_argument('--filter')
    parser.add_argument('--jobs', type=int, default=os.cpu_count())
    args = parser.parse_args()
    target = args.target
    triple = TARGETS[target]
    kova = Path(os.environ.get('KOVA', target_cases.DEV_COMPILER)).resolve(strict=True)
    paths = target_cases.case_paths()
    names = target_cases.select(paths, target_cases.case_filter(args.filter.split(','), paths)) if args.filter else set(paths)
    with ExitStack() as cleanup:
        scratch = Path(cleanup.enter_context(tempfile.TemporaryDirectory()))
        folder = runtime_conformance.android_device(triple, cleanup)
        tools = build_android.toolchain()
        dest = kova.parent / 'kova-runtime' / triple
        if not dest.exists():
            build_android.build(tools, triple, scratch, dest)
        android_app.run(kova, target, triple, tools, scratch)
        cases = scratch / 'cases'
        target_cases.stage_cases(paths, cases, sorted(names))
        env = dict(os.environ, ANDROID_NDK_HOME=str(tools.parents[4]))
        before = scratch / 'environment'
        before.write_text(json.dumps(env))
        env['KOVA_INTERNAL_RUNNER'] = f'{sys.executable} {Path(__file__).with_name("android_relay.py")} {folder} {before}'
        args.report.unlink(missing_ok=True)
        ran = subprocess.run([*target_cases.DELEGATED, sys.executable, '-B', 'tools/gate/check_cases.py', kova, cases,
                              *target_cases.PASSES[target].flags, f'--jobs={args.jobs}', f'--report={args.report}'],
                             env=env, stdout=subprocess.PIPE, text=True, errors='replace')
        print(ran.stdout, end='')
        if ran.returncode not in (0, 1):
            return ran.returncode
        errors = check_cases.validate(args.report, {n: paths[n] for n in names}, ran.stdout.splitlines(),
                                      'written-static', target)
        if errors:
            raise SystemExit('\n'.join(errors))
        for name, row in sorted(target_cases.chunks.case_rows(args.report, names).items()):
            case = paths[name]
            if row['status'] == 'decline':
                for blocker in sorted(set(row['blockers'])):
                    print(f'declined {name}: {blocker}')
            if row['status'] == 'not-run':
                only = next((line for line in case_files.needs(case) if line.startswith('targets:')), None)
                reason = only or ('C library host' if row['class'] == 'host-only' else 'no executable test or run in expected.txt')
                print(f'not run {name}: {reason}')
            elif row['written_static']['actions']['skipped']:
                for line in case_program.lines(case / 'runs.txt'):
                    if line.endswith('> /dev/full'):
                        print(f'not run {name}: {line}: Android denies the shell access to /dev/full')
        return target_cases.check(target, args.report, scope=names)


if __name__ == '__main__':
    sys.exit(main())

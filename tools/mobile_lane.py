"""One written-static pass, validated against the unstaged fixtures."""

import json
from pathlib import Path
import subprocess
import sys

import target_cases
from gate import case_files, case_program, check_cases


def run(args, kova, target, scratch, env, relay, device):
    paths = target_cases.case_paths()
    names = target_cases.select(paths, target_cases.case_filter(args.filter.split(','), paths)) if args.filter else set(paths)
    cases = scratch / 'cases'
    target_cases.stage_cases(paths, cases, sorted(names))
    before = scratch / 'environment'
    before.write_text(json.dumps(env))
    env['KOVA_INTERNAL_RUNNER'] = f'{sys.executable} {Path(__file__).with_name(relay)} {device} {before}'
    if target == 'ios-arm64':
        env['KOVA_INTERNAL_IOS_RUNNER'] = env['KOVA_INTERNAL_RUNNER']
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
                    print(f'not run {name}: {line}: /dev/full unavailable on this target')
    return target_cases.check(target, args.report, scope=names)

#!/usr/bin/env python3
"""The cases by `kova.exe` on Windows: what each command does there, held to what the compiler here does with the same.

  tools/compiler_cases.py DIR [--target=windows-arm64]    write into DIR what Windows needs: the cases, what the compiler here does, compiler_run.py

DIR also needs `kova.exe` and its `kova-runtime`, as windows_compiler.py makes them. Then, there, with nothing but Python, and git for the cases that fetch:
`python compiler_run.py kova.exe .` runs the cases and prints the verdict.

Each case is checked as its own lane does, for a release and with every fix tried, and then twice as a person would, so that
the first one's edits are compared and the second one's silence, always for Windows; so is each line of `check` in its
`tests.txt` for the target it names if it names one, and each question to `doc` in its `docs.txt`. As `run NAME`, a case whose program runs is tested, built and run
for the machine itself, as its own lane does it (`program_commands`), and built for Windows and Linux in both modes, to the
same bytes. The other cases of the corpus hold the compiler here to `expected.txt`, so equal bytes are right ones. A case
passes if every exit code, byte of output and file written is the same, but for what no two systems share: a signal's end has
another code, and a replay line other quotes. tests/targets/windows-compiler.txt names each case that isn't, with why, and as
`test NAME` each unit test of the compiler's (`windows_compiler.py --tests`) that fails there.

The compiler here is kova-out/compiler's (dev_compiler.py), or `$KOVA`.
"""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import target_cases  # also puts tools/gate on the path
import case_files
from case_program import lines, plain, words
import case_snapshot as snapshot
import run_cases
from executable import copy_executable
from windows_target import DEFAULT, TARGETS

TOOLS = Path(__file__).resolve().parent
# What a line of `tests.txt` may set there: the rest names tools of Unix.
VARIABLES = {'KOVA_INTERNAL_OPT', 'KOVA_INTERNAL_OUT_OF_LINE', 'KOVA_TEST_LONG_DIGEST', 'SOURCE_DATE_EPOCH'}
KNOWN = target_cases.ROOT / 'tests/targets/windows-compiler.txt'


def commands(case, target):
    """The case's commands: each its words, the directory it runs in and what it adds to the environment."""
    here = case_files.target(case)
    internals = case / 'internals.txt'
    check = ['check', f'--target={target}', *([f'--internals={internals.read_text().strip()}'] if internals.exists() else [])]
    yield [*check, '--release', '--fixes', here], '.', {}
    yield [*check, here], '.', {}
    yield [*check, here], '.', {}
    for line in lines(case / 'tests.txt'):
        kind, flags, env, _ = run_cases.variant(line)
        if kind == 'check':
            to = [] if any(flag.startswith('--target') for flag in flags) else [f'--target={target}']
            source = [] if any(not f.startswith('-') for f in flags) else [here]
            yield ['check', *to, *([] if '--release' in flags else ['--release']), *flags, *source], '.', env
    if (case / 'expected-doc.txt').is_file():
        yield ['doc', '--list'], '.', {}
    for line in lines(case / 'docs.txt'):
        args, cwd = list(map(plain, words(line))), '.'
        if args[:1] == ['cd'] and args[2:3] == ['&&']:
            cwd, args = args[1], args[3:]
        yield ['doc', *args], cwd, {}


def program_commands(case, out_of, windows):
    """What builds and runs the case's program, as its own lane does and, for `out_of`, the lines that stay out. The program
    built for Windows must have the same bytes on both machines."""
    here = case_files.target(case)
    development = case.name.startswith('dev_')
    internals = case / 'internals.txt'
    shared = [f'--internals={internals.read_text().strip()}'] if internals.exists() else []
    release = [] if development else ['--release']
    env = dict(TMPDIR='$TMPDIR', LC_ALL='C', KOVA_INTERNAL_REUSE='off', KOVA_TEST_FRESH='1', KOVA_INTERNAL_TEST_NOTICE_SECONDS='0')
    yield ['test', *release, *shared, here], '.', env
    for mode in ([], ['--release']) if any(lines(case / 'runs.txt')) else ():  # else it has no `main`
        for target in (windows, 'linux-x86_64'):
            # An install has `std`'s ready-made code for its own machine alone, which lies elsewhere in a program.
            yield (['build', f'--target={target}', f'--out-dir=built-{target}', *mode, here], '.',
                   env | {'KOVA_INTERNAL_NO_STD_PACK': '1'})
    for line in lines(case / 'tests.txt'):
        kind, flags, more, _ = run_cases.variant(line)
        if kind == 'check':  # one of `commands`
            continue
        if kind == 'build' or any(flag.startswith(('--sanitize', '--target')) for flag in flags) or not more.keys() <= VARIABLES:
            out_of['a line of `tests.txt` for a build, a sanitizer, another target or a tool of Unix'] += 1
            continue
        source = [] if any(not flag.startswith('-') for flag in flags) else [here]
        yield ['test', *([] if kind == 'dev' or '--release' in flags else release), *shared, *flags, *source], '.', env | more
    for line in lines(case / 'runs.txt'):
        flags, args = run_cases.program.run_args(line)
        args, more = list(args), {}
        while args and run_cases.variable(args[0]):
            name, value = plain(args.pop(0)).split('=', 1)
            more[name] = value
        args, stdin = [plain(arg) for arg in args], None
        if args[-2:-1] == ['<']:
            stdin = args[-1]
            del args[-2:]
        # Even with no window the child on Windows can open CONIN$. The bare `tty` asks for no terminal at all.
        if (case.name == 'tty' or set(args) & {'<', '>', '|', '&'}
                or any(flag.startswith(('--sanitize', '--target')) for flag in flags)):
            out_of['a line of `runs.txt` with a terminal, a signal, a pipe or a sanitizer'] += 1
            continue
        words = ['run', *([] if '--release' in flags else release), '--internal-report-run-fault', *flags, here]
        yield [*words, *(['--', *args[1:]] if len(args) > 1 else [])], '.', env | more, stdin


def no_program(case):
    """Why the case's program isn't built and run there, or None."""
    if not snapshot.executable(case):
        return 'has no program that runs'
    if any(not line.startswith('targets:') for line in case_files.needs(case)):
        return 'needs a tool, a library or a CPU'
    if any(case.rglob('*.[ch]')) or any(re.search(r'^(import c$|export c )', path.read_text(), re.M) for path in case.rglob('*.kova')):
        return 'has C'


def left_out(case, target):
    """Why the case has no commands there, or None."""
    for line in case_files.needs(case):
        if line.startswith('targets:') and case_files.target_skip(line, target):
            return 'is for other targets'
    if any(path.is_symlink() for path in case.rglob('*') if path.relative_to(case).parts[0] != 'repos'):
        return 'has a symbolic link in its folder'


def variables(case, out, scratch):
    """What its commands have in their environment. A case that fetches gets the repositories that its own lane makes, whole,
    and a cache of its own; `$REPOS` is where they are there."""
    if not (case / 'repos').is_dir():
        return {}
    env = case_files.environment(case, scratch, [])
    made = scratch / 'repos' / case.name
    shutil.copytree(made, out / 'repos' / case.name)
    # Whoever unpacked them there is their owner, and git reads another's only if told to.
    env.update(XDG_CACHE_HOME='$CACHE', GIT_CONFIG_COUNT='3', GIT_CONFIG_KEY_2='safe.directory', GIT_CONFIG_VALUE_2='*')
    return {name: value.replace(str(made), '$REPOS') for name, value in env.items() if name.startswith('GIT_') or name == 'XDG_CACHE_HOME'}


def pack(out, scratch, target, sampled=False):
    (out / 'cases').mkdir(parents=True)
    plan, out_of = {}, Counter()
    paths = target_cases.case_paths()
    names = target_cases.sample(paths, paths, target_cases.TARGET_SAMPLE_PER_SUBJECT)
    if sampled:
        paths = {name: paths[name] for name in names}
    for name, case in sorted(paths.items()):
        if why := left_out(case, target):
            out_of[why] += 1
            continue
        run_cases.copy_case(case, out / 'cases' / name)
        shared = variables(case, out, scratch)
        # Only git needs these, and has them in what it made. An ordinary user of Windows can't unpack one.
        for link in [path for path in (out / 'cases' / name).rglob('*') if path.is_symlink()]:
            link.unlink()
        plan[name] = [(words, cwd, shared | env, None) for words, cwd, env in commands(case, target)]
        if why := no_program(case):
            out_of[f'as a program: {why}'] += 1
            continue
        plan[f'run {name}'] = [(words, cwd, shared | env, *(stdin or [None]))
                               for words, cwd, env, *stdin in program_commands(case, out_of, target)]
    sample = [key for key in plan if key.removeprefix('run ') in names]
    (out / 'sample.json').write_text(json.dumps(sample), encoding='utf-8')
    (out / 'commands.json').write_text(json.dumps(plan, indent=1), encoding='utf-8')
    for tool in ('compiler_run.py', 'windows_receipts.py', 'windows_target.py', 'llvm_mingw.py', 'pinned.py'):
        shutil.copy(TOOLS / tool, out)
    known = dict(line.split(': ', 1) for line in lines(KNOWN))
    if not sampled and (gone := {name for name in known if not name.startswith('test ')} - plan.keys()):
        sys.exit(f'{KNOWN.name} names what is no case there: {" ".join(sorted(gone))}')
    (out / 'known.json').write_text(json.dumps(known, indent=1), encoding='utf-8')
    print(f'{len(plan)} cases, {sum(map(len, plan.values()))} commands')
    for why, count in out_of.most_common():
        print(f'left out: {count}: {why}')


def answers(kova, out):
    """What the compiler here does with them."""
    subprocess.run([sys.executable, out / 'compiler_run.py', kova, out, '--record'], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('dir', type=Path)
    parser.add_argument('--target', choices=TARGETS, default=DEFAULT.name)
    parser.add_argument('--sample', action='store_true', help='a few cases of each subject')
    args = parser.parse_args()
    out = args.dir.absolute()
    target = TARGETS[args.target]
    try:
        target.check_compiler(out / 'kova.exe')
    except (OSError, ValueError) as error:
        parser.error(str(error))
    with tempfile.TemporaryDirectory(prefix='kova-repos-') as scratch:
        pack(out, Path(scratch), args.target, args.sample)
        # Use the very archives of the install under test, without touching the Linux installation.
        source = Path(os.environ.get('KOVA') or target_cases.DEV_COMPILER).resolve(strict=True)
        kova = Path(scratch) / 'kova'
        copy_executable(source, kova)
        assets = kova.with_name('kova-runtime')
        assets.mkdir()
        kit = out / 'kova-runtime' / target.runtime
        (assets / kit.name).symlink_to(kit.resolve(strict=True))
        for file in source.with_name('kova-runtime').iterdir():
            if file.name != kit.name:
                (assets / file.name).symlink_to(file)
        answers(kova, out)


if __name__ == '__main__':
    main()

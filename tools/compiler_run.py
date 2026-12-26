"""Run a compiler over the commands that compiler_cases.py wrote down, and compare what it does with what another did.

  python compiler_run.py KOVA CASES [NAME...]      compare with CASES/answers.json, and print the verdict
  python compiler_run.py KOVA CASES --record       write that file

It runs on the machine of the compiler, Windows or not, with nothing but Python and, from the same folder,
llvm_mingw.py and pinned.py, which fetch the pinned toolchain, up to 190 MB, into the user's cache. Each case gets a fresh copy of its folder, and its commands run there one after
another; many cases run at once, over one cache. An answer has the exit code, both streams and the files the command changed.
The copy's own path reads `$DIR` in them, as it is another on each machine.
"""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import difflib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import llvm_mingw

SECONDS = 120
LATE = 'time limit'  # in place of an exit code
ABORTED = 0xc0000409  # how Windows shows a panic's end
SHOWN = 40  # differences, at most, printed whole


def environment(mingw, scratch):
    """This one, with an empty cache, and the pinned toolchain at the end of the `PATH`: C for Windows reads its headers. On
    Windows the `PATH` has nothing else but git, as a machine may have another there."""
    windows = os.name == 'nt'
    before = os.path.dirname(shutil.which('git') or '') if windows else os.environ['PATH']
    return os.environ | {'PATH': f'{before}{os.pathsep}{mingw}', 'LOCALAPPDATA' if windows else 'XDG_CACHE_HOME': str(scratch / 'cache')}


def files(folder):
    """What is in it; a directory ends in `/`."""
    return {f'{path.relative_to(folder).as_posix()}{"/" * path.is_dir()}': b'' if path.is_dir() else path.read_bytes()
            for path in folder.rglob('*')}


def text(data):
    """Each byte beyond UTF-8 as itself, and `\\r` so that it shows."""
    return data.decode('utf-8', 'backslashreplace').replace('\r', '\\r')


def run(kova, cases, scratch, mingw, name, commands):
    """What the commands of a case did, as a person reads it: a text for each."""
    source, folder = cases / 'cases' / name, scratch / name
    repos, cache = (cases / 'repos' / name).as_posix(), scratch / f'{name}.cache'
    # `file:///C:/…`: a URL's path starts with `/`.
    places = {'$REPOS': repos if repos.startswith('/') else f'/{repos}', '$CACHE': str(cache)}
    shutil.copytree(source, folder)
    # The toolchain's own folders for its headers are others in each system's archive.
    names = {folder.as_posix(): '$DIR', cache.as_posix(): '$CACHE', repos: '$REPOS'} | {
        (mingw.parent / part / 'include').as_posix(): '$MINGW' for part in ('x86_64-w64-mingw32', 'generic-w64-mingw32', '')}
    done = []
    base, before = environment(mingw, scratch), files(folder)
    for words, cwd, env in commands:
        env = dict(env)
        for place, path in places.items():
            env = {name: value.replace(place, path) for name, value in env.items()}
        try:
            ran = subprocess.run([kova, *words], cwd=folder / cwd, env=base | env, stdin=subprocess.DEVNULL,
                                 capture_output=True, timeout=SECONDS)
            code, streams = ran.returncode & 0xffffffff, (ran.stdout, ran.stderr)
        except subprocess.TimeoutExpired as late:
            code, streams = LATE, (late.stdout or b'', late.stderr or b'')
        after = files(folder)
        shown = [text(stream) for stream in streams]
        for path, stands in names.items():
            shown = [stream.replace(path, stands) for stream in shown]
        changed = [f'removed {file}\n' if file not in after else f'wrote {file}\n{text(after[file])}'
                   for file in sorted(before.keys() | after.keys()) if before.get(file) != after.get(file)]
        before = after
        done.append(f'$ kova {" ".join(words)}\n{shown[0]}--- stderr\n{shown[1]}--- exit {code}\n{"".join(changed)}')
    for made in (folder, cache):
        shutil.rmtree(made, ignore_errors=True)
    return done


def verdict(answers, wanted, known):
    if missing := wanted.keys() - answers.keys():
        print('FAIL not run:', *sorted(missing))
        return 1
    different = {name: [''.join(difflib.unified_diff(a.splitlines(True), b.splitlines(True), 'wanted', 'got', n=2))
                        for a, b in zip(wanted[name], got, strict=True) if a != b] for name, got in answers.items()}
    different = {name: diffs for name, diffs in different.items() if diffs}
    new, cured = sorted(different.keys() - known.keys()), sorted((known.keys() & answers.keys()) - different.keys())
    for name in new[:SHOWN]:
        print(f'FAIL {name}\n{"".join(different[name])[:3000]}')
    if len(new) > SHOWN:
        print('FAIL too:', *new[SHOWN:])
    for name in cured:
        print(f'FAIL {name}: the same now, though named as another')
    for why, count in Counter(known[name] for name in different if name in known).most_common():
        print(f'known: {count} cases: {why}')
    refused = {name for name in answers if '\n--- exit 0\n' not in wanted[name][0]}
    print(f'{len(answers) - len(different)} of {len(answers)} cases the same, of them '
          f'{len(refused - different.keys())} of the {len(refused)} that `check` refuses')
    return 1 if new or cured else 0


def test(program, scratch, place, name, panics):
    """What went wrong with the test at that place in its program, or nothing."""
    try:
        ran = subprocess.run([program, str(place), '', '', ''], cwd=scratch, stdin=subprocess.DEVNULL, capture_output=True, timeout=SECONDS)
    except subprocess.TimeoutExpired:
        return 'time limit\n'
    code = ran.returncode & 0xffffffff
    if (code == ABORTED and panics.encode() in ran.stderr) if panics else code == 0:
        return ''
    return f'{text(ran.stdout)}{text(ran.stderr)}exit 0x{code:x}\n'


def tests(cases, scratch, pool, known):
    """The unit tests that windows_compiler.py built, if it did."""
    if not (cases / 'tests.json').exists():
        return 0
    programs = json.loads((cases / 'tests.json').read_text(encoding='utf-8'))
    jobs = {f'test {name}': pool.submit(test, str(cases / program), scratch, place, name, panics)
            for program, listed in programs.items() for place, (name, panics) in enumerate(listed)}
    failed = {name: job.result() for name, job in jobs.items() if job.result()}
    new, cured = sorted(failed.keys() - known.keys()), sorted((known.keys() & jobs.keys()) - failed.keys())
    for name in new:
        print(f'FAIL {name}\n{failed[name][:3000]}')
    for name in cured:
        print(f'FAIL {name}: passes now, though named as one that fails')
    for name in failed.keys() & known.keys():
        print(f'known: {name}: {known[name]}')
    print(f'{len(jobs) - len(failed)} of {len(jobs)} unit tests pass')
    return 1 if new or cured else 0


def main():
    kova, cases, *names = sys.argv[1:]
    record = names == ['--record']
    names = [] if record else names
    cases = Path(cases).resolve()
    read = lambda name: json.loads((cases / name).read_text(encoding='utf-8'))
    sys.stdout.reconfigure(encoding='utf-8')
    plan = {name: commands for name, commands in read('commands.json').items() if not names or name in names}
    mingw = Path(llvm_mingw.programs())
    # The real path: Windows may give the temporary directory by a short name.
    with tempfile.TemporaryDirectory(prefix='kova-cases-') as scratch, ThreadPoolExecutor(os.cpu_count()) as pool:
        scratch = Path(os.path.realpath(scratch))
        jobs = {name: pool.submit(run, str(Path(kova).resolve()), cases, scratch, mingw, name, commands)
                for name, commands in plan.items()}
        answers = {name: job.result() for name, job in jobs.items()}
        known = {} if record else read('known.json')
        failed = 0 if record or names else tests(cases, scratch, pool, known)
    if record:
        # An answer cut short says nothing, and two of them would be the same.
        if late := [name for name, done in answers.items() if any(f'\n--- exit {LATE}\n' in did for did in done)]:
            sys.exit(f'over {SECONDS} s: {" ".join(late)}')
        (cases / 'answers.json').write_text(json.dumps(answers, indent=1), encoding='utf-8')
        return 0
    wanted = read('answers.json')
    return verdict(answers, {name: wanted[name] for name in names} if names else wanted, known) or failed


if __name__ == '__main__':
    sys.exit(main())

"""Run a compiler over the commands that compiler_cases.py wrote down, and compare what it does with what another did.

  python compiler_run.py KOVA CASES [NAME...]      compare with CASES/answers.json, and print the verdict
  python compiler_run.py KOVA CASES --sample       compare just the commands in sample.json
  python compiler_run.py KOVA CASES --record       write that file

It runs on the machine of the compiler, Windows or not, with nothing but Python and, from the same folder,
windows_target.py, llvm_mingw.py and pinned.py. It fetches the pinned toolchain into the user's cache.
Each case gets a fresh copy of its folder, and its commands run there one after
another; many cases run at once, over one cache. An answer has the exit code, both streams and the files the command changed.
The copy's own path reads `$DIR` in them, as it is another on each machine.
"""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import difflib
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import llvm_mingw
from windows_target import TARGETS, native

SECONDS = 120
ABORTED = 0xc0000409  # how Windows shows a panic's end
# What a program ends with there that a signal ends elsewhere, and 128 and that signal's number.
ENDS = {ABORTED: 134, 0xc0000005: 139, 0xc00000fd: 139, 0xc000001d: 132, 0xc0000094: 136, 0xc000014b: 141}
# A quoted executable needs a line per shell. Fold the pair only if the command, arguments and input agree.
PAIR = re.compile(r'^    replay \(cmd\): ("[^"\n]+") test (.*) ("?)([^"\n]+)\3\n'
                  r'    replay \(PowerShell\): & \1 test \2 "\4"$', re.M)
REPLAY = re.compile(r'^    replay: .+? test (.*)$', re.M)
DEEP = re.compile(r'(^ +panic: stack overflow at .*\n +in .* × )\d{3,}$', re.M)  # how deep a stack overflow got, which each system's frames decide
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


def ended(code):
    """An exit code, with the death of a program as a shell of Unix shows it, which is how `kova run` does there."""
    if code < 0 and os.name != 'nt':
        return 128 - code
    return ENDS.get(code & 0xffffffff, code & 0xffffffff)


def replay(line):
    """Keep the arguments, not the compiler's path. Spell Windows' quoted words as the Unix compiler does,
    preserving literal apostrophes and double quotes as different characters."""
    def quoted(word):
        return "'" + word.replace("'", r"'\''") + "'"

    args = line[1]
    if os.name == 'nt':
        args = re.sub(r'"([^"\n]*)"', lambda match: quoted(match[1]), args)
        args = re.sub(r'^((?:--[^ ]+ )*)--internal-name-hex=([0-9a-f]+) ',
                      lambda m: m[1] + '--name=' + quoted(bytes.fromhex(m[2]).decode()) + ' ', args)
    return '    replay: $KOVA test ' + args


def paired_replays(message, kova):
    def fold(pair):
        if pair[1] != f'"{kova}"':
            return pair[0]
        return f'    replay: $KOVA test {pair[2]} {pair[3]}{pair[4]}{pair[3]}'

    return PAIR.sub(fold, message)


def header_driver(message, mingw, windows):
    prefix = 'C for Windows uses the headers of `'
    if prefix in message:
        for target in TARGETS.values():
            driver = f'{target.mingw}-clang'
            path = mingw / (driver + ('.exe' if windows else ''))
            message = message.replace(f'{prefix}{path.as_posix()}`', f'{prefix}$MINGW/bin/{driver}`')
    return message


def content(data):
    return f'{len(data)} bytes, SHA-256 {hashlib.sha256(data).hexdigest()}\n' if b'\0' in data else text(data)


def run(kova, cases, scratch, mingw, name, commands):
    """What the commands of a case did, as a person reads it: a text for each."""
    case, folder = name.removeprefix('run '), scratch / name.replace(' ', '-')
    source, temporary = cases / 'cases' / case, scratch / f'{folder.name}.tmp'
    repos, cache = (cases / 'repos' / case).as_posix(), scratch / f'{folder.name}.cache'
    temporary.mkdir()
    # `file:///C:/…`: a URL's path starts with `/`.
    places = {'$REPOS': repos if repos.startswith('/') else f'/{repos}', '$CACHE': str(cache),
              '$TMPDIR': temporary.as_posix()}
    shutil.copytree(source, folder)
    names = {folder.as_posix(): '$DIR', cache.as_posix(): '$CACHE', repos: '$REPOS',
             temporary.as_posix(): '$TMPDIR'} | {
        (mingw.parent / part / 'include').as_posix(): '$MINGW'
        for part in ('generic-w64-mingw32', '')}
    done = []
    base, before = environment(mingw, scratch), files(folder)
    for words, cwd, env, stdin in commands:
        env, given = dict(env), b''
        for place, path in places.items():
            env = {name: value.replace(place, path) for name, value in env.items()}
            words = [word.replace(place, path) for word in words]
            stdin = stdin and stdin.replace(place, path)
        if stdin and (folder / stdin).is_file():  # else a line that is left out makes it
            given = (folder / stdin).read_bytes()
        try:
            ran = subprocess.run([kova, *words], cwd=folder / cwd, env=base | env, input=given,
                                 capture_output=True, timeout=SECONDS)
            code = ended(ran.returncode) if words[0] == 'run' else ran.returncode & 0xffffffff
            streams = ran.stdout, ran.stderr
        except subprocess.TimeoutExpired:
            sys.exit(f'{name}: over {SECONDS} s: kova {" ".join(words)}')
        after = files(folder)
        shown = [header_driver(text(stream), mingw, os.name == 'nt') for stream in streams]
        shown.append(text(' '.join(words).encode()))
        # Only the requested processor's include directory aliases the shared headers.
        for target in TARGETS.values():
            if f'--target={target.name}' in words:
                include = (mingw.parent / target.mingw / 'include').as_posix()
                shown = [stream.replace(include, '$MINGW') for stream in shown]
        for path, stands in names.items():
            shown = [stream.replace(path, stands) for stream in shown]
        changed = [f'removed {file}\n' if file not in after else f'wrote {file}\n{content(after[file])}'
                   for file in sorted(before.keys() | after.keys()) if before.get(file) != after.get(file)]
        before = after
        if words[0] == 'test':
            if os.name == 'nt':
                shown[0] = paired_replays(shown[0], kova)
            shown[0] = DEEP.sub(r'\1many', REPLAY.sub(replay, shown[0]))
        done.append(f'$ kova {shown[2]}\n{shown[0]}--- stderr\n{shown[1]}--- exit {code}\n{"".join(changed)}')
    for made in (folder, cache, temporary):
        shutil.rmtree(made, ignore_errors=True)
    return done


def verdict(answers, wanted, known):
    if missing := wanted.keys() - answers.keys():
        print('FAIL not run:', *sorted(missing))
        return 1
    different = {name: [''.join(difflib.unified_diff(a.splitlines(True), b.splitlines(True), 'wanted', 'got', n=2))
                        for a, b in zip(wanted[name], got, strict=True) if a != b] for name, got in answers.items()}
    different = {name: diffs for name, diffs in different.items() if diffs}
    # A known difference in what a program does never excuses different bytes in a build of it.
    builds = {name for name in different.keys() & known.keys()
              if any(a.startswith('$ kova build ') and a != b for a, b in zip(wanted[name], answers[name], strict=True))}
    new = sorted((different.keys() - known.keys()) | builds)
    cured = sorted((known.keys() & answers.keys()) - different.keys())
    for name in new[:SHOWN]:
        print(f'FAIL {name}\n{"".join(different[name])[:3000]}')
    if len(new) > SHOWN:
        print('FAIL too:', *new[SHOWN:])
    for name in cured:
        print(f'FAIL {name}: the same now, though named as another')
    for why, count in Counter(known[name] for name in different.keys() - set(new)).most_common():
        print(f'known: {count} cases: {why}')
    refused = {name for name in answers if not name.startswith('run ') and '\n--- exit 0\n' not in wanted[name][0]}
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
    manifest = cases / 'tests.json'
    programs = json.loads(manifest.read_text(encoding='utf-8')) if manifest.exists() else {}
    jobs = {f'test {name}': pool.submit(test, str(cases / program), scratch, place, name, panics)
            for program, listed in programs.items() for place, (name, panics) in enumerate(listed)}
    if missing := {name for name in known if name.startswith('test ')} - jobs.keys():
        print('FAIL not run:', *sorted(missing))
        return 1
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
    if names == ['--sample']:
        names = read('sample.json')
        if not names:
            sys.exit('empty compiler sample')
    plan = {name: commands for name, commands in read('commands.json').items() if not names or name in names}
    if os.name == 'nt':
        try:
            native().check_compiler(Path(kova))
        except (OSError, ValueError) as error:
            sys.exit(str(error))
    mingw = Path(llvm_mingw.programs())
    # The real path: Windows may give the temporary directory by a short name. It also keeps the
    # folder of a program that is still ending, which mustn't cost the verdict.
    with tempfile.TemporaryDirectory(prefix='kova-cases-', ignore_cleanup_errors=True) as scratch, ThreadPoolExecutor(os.cpu_count()) as pool:
        scratch = Path(os.path.realpath(scratch))
        if os.name == "nt" and not names and not record:
            import windows_receipts
            windows_receipts.check(Path(kova).resolve(), scratch, environment(mingw, scratch), native().name)
        jobs = {name: pool.submit(run, str(Path(kova).resolve()), cases, scratch, mingw, name, commands)
                for name, commands in plan.items()}
        answers = {name: job.result() for name, job in jobs.items()}
        known = {} if record else read('known.json')
        failed = 0 if record or names else tests(cases, scratch, pool, known)
    if record:
        (cases / 'answers.json').write_text(json.dumps(answers, indent=1), encoding='utf-8')
        return 0
    wanted = read('answers.json')
    return verdict(answers, {name: wanted[name] for name in names} if names else wanted, known) or failed


if __name__ == '__main__':
    sys.exit(main())

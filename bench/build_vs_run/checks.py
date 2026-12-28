"""Inputs and untimed output comparisons."""
from contextlib import contextmanager
import hashlib
import importlib.util
from itertools import groupby
import json
import os
from pathlib import Path
import pty
import re
import resource
import shutil
import signal
import subprocess as sp
import tempfile
import termios
from typing import NamedTuple

from build_vs_run.builds import HERE, run, source
from scoreboard_inputs import digest

ENV = dict(PATH='/usr/bin:/bin', HOME='/nonexistent', LC_ALL='C.UTF-8', TZ='UTC')


class Case(NamedTuple):
    args: tuple = ()
    stdin: str | Path = ''
    count: int = 1


@contextmanager
def one_cpu():
    """Checks and timed runs alike: an answer may depend on how many threads a program can start."""
    allowed = os.sched_getaffinity(0)
    os.sched_setaffinity(0, {min(allowed)})
    try:
        yield
    finally:
        os.sched_setaffinity(0, allowed)


def verify(path, expected):
    if digest(path) != expected:
        raise ValueError(f'unexpected input: {path.name}')


def own_tests(folder):
    """(filter, input, results) of jq's own tests; None for the results of a filter that jq refuses."""
    for path in sorted(folder.glob('*.test')):
        for skipped, lines in groupby(path.read_text().split('\n'), lambda line: line.lstrip(' \t')[:1] in ('', '#')):
            if not skipped:
                first, *rest = lines
                yield (rest[0], 'null', None) if first.startswith('%%FAIL') else (first, rest[0], rest[1:])


def values(lines):
    """JSON texts in one form, numbers as floats."""
    def number(text):
        return float(text) + 0.  # -0 is 0
    return [json.dumps(json.loads(line, parse_int=number, parse_float=number), sort_keys=True) for line in lines]


def limits():  # some wrong answers never end
    for what, most in (resource.RLIMIT_CPU, 10), (resource.RLIMIT_DATA, 4 << 30), (resource.RLIMIT_FSIZE, 4 << 20):
        resource.setrlimit(what, (most, most))


def passes(argv, folder, source, data, wanted):
    with tempfile.TemporaryFile() as out:
        code = sp.run([*argv, '-c', '-L', folder / 'modules', '--', source], input=data.encode(), stdout=out,
                      stderr=sp.DEVNULL, env=dict(ENV, PAGER='less'), preexec_fn=limits).returncode  # a test reads PAGER
        out.seek(0)
        text = out.read().decode(errors='replace')
    if wanted is None:
        return code == 3 or code != 0 and not text
    try:
        return values(text.rstrip('\n').split('\n') if text else []) == values(wanted)
    except (ValueError, RecursionError):
        return False


def blood_events():
    """cli_gen_events of Blood's corpus.blood"""
    s1, s2, lines = 23, 17, []
    for i in range(1, 100001):
        s1, s2 = (s1 * 251 + 11) % 32749, (s2 * 241 + 7) % 32719
        r = s1 * 32719 + s2
        status = 500 if r % 10 == 0 else 404 if r % 5 == 0 else 200
        lines.append(f'{{"id":{i},"level":"{("info", "warn", "error", "debug")[r % 4]}","status":{status},"ms":{r % 900 + 1},"user":"u{r % 99999:05}",'
                     f'"path":"/api/v1/items/{r % 5000}","shard":{r % 64},"ok":{"true" if status == 200 else "false"},"message":"request {i} completed"}}')
    return lines


def filters(work):
    examples = source('jaq') / 'examples'
    (work / 'defs.jq').write_bytes(b'def a: 0;\n' * 100000 + b'empty\n')
    cases = {
        'empty': Case(('-n', 'empty'), count=512),
        'bf-fib': Case(('-sRrf', examples / 'bf.jq', examples / 'fib.bf')),
        'defs': Case(('-n', '-f', work / 'defs.jq')),
    }
    for line in (examples / 'benches.json').read_text().splitlines():
        spec = json.loads(line)
        name = spec['name']
        query = (examples / 'benches' / f'{name}.jq').read_text().rstrip('\n')
        cases[name] = Case((query + ' | length',), f"{spec['n']}\n")

    zq = source('zq') / 'benchmarks/data'
    for name, size in [('huge', '1000000'), ('huge_wide', '100000')]:
        script = f'{name}.generator.sh'
        shutil.copy(zq / script, work)
        run(['bash', script], cwd=work, env={**ENV, name.upper() + '_LINES': size})
    huge = work / 'huge.jsonl'
    wide = work / 'huge_wide.jsonl'
    verify(huge, '1dc4b4a476d943d021717b94e38e3b6cde54fceaeb588101d0c1b1b958909308')
    verify(wide, '7e700cc8ccc9001f2404457a726d0d56acbdb1b949529572c6d630255f9a3b73')
    events, array = work / 'events.ndjson', work / 'array15m.json'
    lines = blood_events()
    events.write_text('\n'.join(lines) + '\n')
    array.write_text('[' + ','.join(lines) + ']\n')
    verify(events, 'ca25d73500cfdbb3433aba9c949a497a42019a85e24788ba2d73484ad4b5a446')
    verify(array, '5953804a64bacc258fb5e09f4c6d46663cb25acbdb90eca970b05aaf0f0a4edc')
    cases.update({
        'zq-tiny': Case(('.a', zq / 'tiny.json'), count=100),
        'zq-id': Case(('-c', '.id', huge)),
        'zq-complex': Case(('-c', '{id: .id, mod3: (.id % 3), big: (.id > 7500000), '
                                 'kind: (.values // .meta // .data // "none" | type)}', huge)),
        'zq-select': Case(('-c', 'select(.id > 750000) | .id', huge)),
        'zq-select-wide': Case(('-c', 'select(.id > 75000)', wide)),
        'blood-levels': Case(('-r', '.level', events)),
        'blood-select': Case(('-c', 'select(.status >= 400) | {id, level, ms}', events)),
        'blood-array': Case(('-r', '.[] | select(.status >= 500) | .id', array)),
    })
    if len(cases) != 38:
        raise ValueError('expected 38 filters')
    return cases


def stopped(code):
    # Go can handle SIGXCPU. At the hard limit the kernel sends SIGKILL.
    return code in (-signal.SIGXCPU, -signal.SIGKILL)


def answer(cmd, case):
    proc = sp.run(['prlimit', '--cpu=240:240', f'--data={16 << 30}', *cmd, *case.args],
                  input=case.stdin.encode(), capture_output=True, env=ENV, timeout=1440)
    if stopped(proc.returncode):
        return 'stopped'
    if proc.returncode:
        return f'exit {proc.returncode}'
    return hashlib.sha256(proc.stdout).hexdigest()


def jq_checks(work, programs):
    tests = source('jq') / 'tests'
    own = list(own_tests(tests))
    cases = filters(work)
    reference = programs['jq']
    want = {key: answer(reference, case) for key, case in cases.items()}
    # jq itself refuses defs. The definitions are followed by `empty`.
    expected = dict(want, defs=hashlib.sha256(b'').hexdigest())
    if any(len(h) != 64 for h in expected.values()):
        raise ValueError('jq failed a reference filter')
    checks = {}
    for name, cmd in programs.items():
        passed = sum(passes(cmd, tests, *test) for test in own)
        if len(own) != 879 or passed < (879 if name == 'jq' else 600):
            raise ValueError(f'{name}: {passed}/{len(own)} jq tests')
        wrong = {}
        for key, case in cases.items():
            got = want[key] if name == 'jq' else answer(cmd, case)
            if got == expected[key]:
                continue
            if name == 'gojq' and key != 'defs' and len(got) == 64 and got == answer([*reference, '-S'], case):
                continue
            wrong[key] = got if len(got) != 64 else 'other output'
        checks[name] = dict(own=passed, wrong=wrong)
        print(name, checks[name], flush=True)
    return cases, checks


class Digest:
    """The `output` of cmark's HTML normaliser as a running hash: it appends and strips trailing space, which on one
    string takes quadratic time. `"` and `&quot;` are the same text."""

    def __init__(self):
        self.parts, self.hash = [], hashlib.sha256()

    def __iadd__(self, text):
        self.parts.append(text)
        if len(self.parts) > 100_000:
            text = ''.join(self.parts)
            body = text.rstrip()
            self.hash.update(body.replace('&quot;', '"').encode())
            self.parts = [text[len(body):]]
        return self

    def rstrip(self):
        while self.parts:
            self.parts[-1] = self.parts[-1].rstrip()
            if self.parts[-1]:
                break
            self.parts.pop()
        return self

    def value(self):
        self.hash.update(''.join(self.parts).replace('&quot;', '"').encode())
        return self.hash.hexdigest()


def normaliser(path):
    """cmark's test/normalize.py, with the parser writing to a Digest."""
    spec = importlib.util.spec_from_file_location('cmark_normalize', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    class Parser(module.MyHTMLParser):
        def __init__(self):
            super().__init__()
            self.output = Digest()

    module.MyHTMLParser = Parser
    return lambda text: module.normalize_html(text).value()


def examples(spec):
    """(Markdown, HTML) of each example in the specification's text."""
    fence = '`' * 32
    found = re.findall(rf'^{fence} example\n(.*?)^\.\n(.*?)^{fence}$', spec, re.M | re.S)
    return [tuple(part.replace('→', '\t') for part in pair) for pair in found]


OWN = re.compile(rb'<a href="([^"]*)">([^<]*)</a>|<x-equation>([^<]*)</x-equation>')


def without_dialect(output, reference):
    """`output` with what md4x's fixed dialect adds taken back, line by line: links that show their own address and
    `$...$` equations, where `reference` has the plain text. Also how many there were of each. Any other difference
    stays in."""
    ours, theirs, counts = output.split(b'\n'), reference.split(b'\n'), dict(bare_links=0, equations=0)
    if len(ours) != len(theirs):
        return output, counts
    for n, (line, wanted) in enumerate(zip(ours, theirs)):
        if line == wanted:
            continue
        parts, start, at = [], 0, 0
        for own in OWN.finditer(line):
            parts.append(line[start:own.start()])
            at += len(parts[-1])
            address, text, equation = own.groups()
            plain, kind = (text, 'bare_links') if equation is None else (b'$' + equation + b'$', 'equations')
            if (wanted.startswith(own[0], at) or not wanted.startswith(plain, at)
                    or equation is None and address not in (text, b'http://' + text, b'mailto:' + text)):
                plain = own[0]
            else:
                counts[kind] += 1
            parts.append(plain)
            at += len(plain)
            start = own.end()
        ours[n] = b''.join([*parts, line[start:]])
    return b'\n'.join(ours), counts


def markdown_checks(work, programs):
    cmark, book = source('cmark'), source('progit')
    languages = re.search(r'for lang in ([^;]+);', (cmark / 'Makefile').read_text())[1].split()
    path = work / 'progit.md'
    path.write_bytes(b'\n' + b''.join(p.read_bytes() for lang in languages
                                     for p in sorted((book / lang).glob('*/*.markdown'))))
    verify(path, '8dc1cbfdefa64a971da544cad03b510a507673faa0b12792fcad95057fd12635')
    normal = normaliser(cmark / 'test/normalize.py')
    spec = examples((cmark / 'test/spec.txt').read_text())
    checks, seen = {}, {}

    def html(raw):
        key = hashlib.sha256(raw).digest()
        if key not in seen:
            seen[key] = normal(raw.decode())
        return seen[key]

    for name, cmd in programs.items():
        failed = []
        for number, (text, expected) in enumerate(spec, 1):
            proc = sp.run(cmd, input=text.encode(), capture_output=True, env=ENV, timeout=60)
            if proc.returncode or normal(proc.stdout.decode()) != normal(expected):
                failed.append(number)
        allowed = [608, 611, 612] if name == 'md4x' else []
        if len(spec) != 652 or not set(failed) <= set(allowed):
            raise ValueError(f'{name}: {len(spec)} examples, failures: {failed}')
        with path.open('rb') as stream:
            raw = sp.check_output(cmd, stdin=stream, env=ENV, timeout=240)
        if name == 'cmark':
            reference = raw
        checks[name] = dict(failed=failed, wrong={})
        if name == 'md4x':
            raw, checks[name]['dialect'] = without_dialect(raw, reference)
        if raw != reference and html(raw) != html(reference):
            raise ValueError(f'{name}: Pro Git HTML differs from cmark')
        print(name, checks[name], flush=True)
    return {'progit': Case(stdin=path, count=25)}, checks


def generate(script):
    """vtebench scripts ask the controlling tty for its size; capture stdout separately."""
    if not script.exists():
        return b''
    with tempfile.TemporaryFile() as out:
        pid, fd = pty.fork()
        if not pid:
            termios.tcsetwinsize(0, (24, 80))
            os.dup2(out.fileno(), 1)
            os.execve('/bin/bash', ['bash', str(script)], dict(ENV, TERM='xterm-256color'))
        _, status = os.waitpid(pid, 0)
        os.close(fd)
        if status:
            raise ValueError(f'generator failed: {script}')
        out.seek(0)
        return out.read().replace(b'\n', b'\r\n')


def recordings(work):
    cases = {}
    drop = {int(x, 16) for x in (HERE / 'unicode-dropped.txt').read_text().split()}
    for key, spec in json.loads((HERE / 'vtebench.json').read_text()).items():
        folder = source('vtebench') / 'benchmarks' / key
        setup, body = generate(folder / 'setup'), generate(folder / 'benchmark')
        if key == 'unicode':
            body = ''.join(c for c in body.decode() if ord(c) not in drop).encode()
        unit = setup + body
        if len(setup) != spec['setup'] or hashlib.sha256(unit).hexdigest() != spec['sha256']:
            raise ValueError(f'generator differs: {key}')
        for point in range(1, 9):
            at = len(unit) * point // 8
            while at < len(unit) and unit[at] != 27 and unit[at - 1] != 10:
                at += 1
            (work / f'{key}.{point}').write_bytes(unit[:at])
        path = work / key
        path.write_bytes(setup + body * spec['repeats'])
        cases[key] = Case(('80', '24', path, '-q'))
    return cases


def screen(cmd, path):
    p = sp.run(['prlimit', '--cpu=240:240', f'--data={8 << 30}', *cmd, '80', '24', path],
               env=ENV, capture_output=True, timeout=1440)
    if p.returncode:
        return 'stopped' if stopped(p.returncode) else f'exit {p.returncode}'
    text, _, cursor = p.stdout.rstrip(b'\n').rpartition(b'\n')
    if not cursor.startswith(b'cursor ') or text.count(b'\n') != 23:
        return 'invalid screen'
    return hashlib.sha256(text).hexdigest()


def terminal_checks(work, programs, voters=None):
    from collections import Counter
    cases = recordings(work)
    checks = {name: dict(wrong={}) for name in programs}
    screens = {}
    for key in cases:
        for path in [*(work / f'{key}.{i}' for i in range(1, 9)), work / key]:
            outputs = {n: screen(cmd, path) for n, cmd in programs.items()}
            # Kova never votes, including on a refresh. Keep every peer answer, not just the winners:
            # two screens can tie, and a failed voter is not a vote for any answer.
            if voters is not None:
                outputs.update(voters[path.name])
            screens[path.name] = {n: h for n, h in outputs.items() if n != 'kvt'}
            votes = Counter(h for h in screens[path.name].values() if len(h) == 64)
            most = max(votes.values(), default=0)
            if most < 2:
                raise ValueError(f'{path.name}: no consensus: {outputs}')
            for name in programs:
                h = outputs[name]
                if votes[h] < most:
                    checks[name]['wrong'][key] = h if len(h) != 64 else f'different screen at {path.name}'
    if 'kvt' in checks:
        checks['kvt']['screens'] = screens
    for name, check in checks.items():
        print(name, check['wrong'], flush=True)
        if len(check['wrong']) > 4:
            raise ValueError(f'{name}: too few correct screens')
    return cases, checks


# These are regression expectations for check-only runs, never scoring exceptions.
KNOWN = {
    'jq': {'defs'},
    'gojq': {'reduce'},
    'bjq': {'upto', 'ex-implode', 'reduce', 'repeat', 'from', 'pyramid'},
    'cvt': {'unicode'},
}


def check_regressions(checks):
    for name, check in checks.items():
        new = check['wrong'].keys() - KNOWN.get(name, set())
        if new:
            raise ValueError(f'{name}: new failures on {sorted(new)}')

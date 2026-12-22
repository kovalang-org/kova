#!/usr/bin/env python3
"""Compare two checkers, or a checker with its own promise, on random functions full of states that meet.

    state_fuzz.py run --kova KOVA --out DIR [--count N] [--seed N] [--only for-let,match] [--known FILE] [-j 3]
    state_fuzz.py reduce --kova KOVA --out DIR [--only REGEX] [--each 2]
    state_fuzz.py sanitize --kova KOVA --out DIR [--threads]    run the functions `run --keep N` saved, with the address sanitizer
    state_fuzz.py values --kova KOVA --out DIR [--only view-write]    run functions under both engines and compare what they give

With `--against KOVA` the reference is another compiler (a release, or the parent of a change), each run as it is. Without it, `--kova` must hold
both engines, and `KOVA_CHECKER=compare` compares them.

One batch is a package of `--size` functions (`state_gen.py`). What the checker
refuses loses the refused statements and is tried again (`--repair` rounds), so most of what follows is valid; then
each accepted function is changed by one step (`--change` rounds). Every round is compared, and counts. At the end a few finds of each
signature are reduced; `OUT/new.txt` has those no row of `--known` explains, and the exit status is 1 if there are any.

A batch replays from its number with the same generator and compiler: `OUT/finds.jsonl` names both, and holds each
function found, whole. Kinds: `unsafe` (the new engine accepts, the old one refuses or warns), `verdict` (the reverse),
`output`, `state`, `crash`, `hang`, `diagnostic` (another first error). `later` and `wording` rows are only counted.
A function the new engine declines wasn't compared; `summary` counts those apart.
"""

import argparse
import collections
import concurrent.futures as cf
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
from difftest import Random  # noqa: E402
from no_core_dumps import no_core_dumps  # noqa: E402
import constructs  # noqa: E402
import state_gen  # noqa: E402

KIT = {name: (HERE / 'state_kit' / file).read_text() for name, file in (('kit.kova', 'kit.kova'), ('holds.kova', 'holds.kova'), ('guard/guard.kova', 'guard.kova'))}
STAMP = hashlib.sha256((HERE / 'state_gen.py').read_bytes() + Path(__file__).read_bytes() + ''.join(KIT.values()).encode()).hexdigest()[:12]
PER_FILE = 10  # the old engine reads the whole file for some errors
TIMEOUT = 120
ERROR = re.compile(r'^src/m(\d+)\.test\.kova:(\d+):\d+: (error|warning)\[([a-z-]+)\](?:.*?`(\w+)`)?')
TOP = re.compile(r'^(?:pub )?(?:fn|iterator|test)\b.*?\b(walk\d+)')
PANIC = re.compile(r'^\s+in (?:\w+::)?([\w.]+)', re.M)


def squeezed(line):
    """What the formatter doesn't change."""
    return re.sub(r'[\s(),{}]', '', line)


def text_of(func, name, test=True):
    lines = [l for l, _ in func.lines(name)]
    return '\n'.join(lines + [''] + (func.test(name) if test else [])) + '\n'


def signature(kind, detail, reports, codes):
    """What two finds of one cause share, roughly."""
    test = 'test: ' * detail.startswith('test: ')
    if kind in ('crash', 'hang', 'old crash'):
        return f'{kind} ' + re.sub(r'\d+ (is out of range for a length of) \d+', r'\1', detail.split(' < ')[0])
    first = {}
    for block in re.split('(?m)^--- ', reports)[1:]:
        side = block.split(':', 1)[0]
        levels = re.findall(r'(?m)^\S+:\d+:\d+: (error|warning)\[([a-z-]+)\]: (.*)', block)
        errors = [(c, m) for l, c, m in levels if l == 'error'] or [(c, m) for _, c, m in levels[:1]]
        if errors:
            first[side] = errors[0][0]
    old = '' if kind in ('unsafe', 'verdict') and not codes else first.get('old', ','.join(sorted({c for c, _ in codes or ()})[:1]))
    if kind == 'unsafe' and 'ordered warnings' in detail:
        return f'{kind} {detail}'
    if kind == 'output':
        a = re.search(r'lengths (\d+) vs (\d+)', detail)
        detail = 'wire, same length' if a and a[1] == a[2] else 'wire, other length' if a else detail
    if kind == 'verdict':
        detail = 'the old engine accepts'
    detail = re.sub(r'\d+:\d+ ', '', detail)
    return f'{kind} {test}{re.sub(chr(92) + "d+", "#", detail)[:60]} | {old} -> {first.get("new", "")}'


def write(package, funcs, tests=None):
    """The package of `funcs`; for each file its lines as (squeezed text, function, node)."""
    if package.exists():
        shutil.rmtree(package)
    (package / 'src').mkdir(parents=True)
    (package / 'kova.toml').write_text('name = "state"\nversion = "0.1.0"\n')
    (package / 'src/guard').mkdir()
    for name, text in KIT.items():
        (package / 'src' / name).write_text(text)
    files = []
    for m in range(0, len(funcs), PER_FILE):
        body, lines = [], []
        for i in range(m, min(m + PER_FILE, len(funcs))):
            name = f'walk{i}'
            for l, node in funcs[i].lines(name):
                lines.append((l, i, node))
            lines.append(('', None, None))
            lines += [(l, i, 'test') for l in (tests or state_gen.Func.test)(funcs[i], name)]
            lines.append(('', None, None))
        body = '\n'.join(l for l, _, _ in lines)
        heads = ['import std'] * ('std::' in body) + ['import std::mem'] * ('mem::' in body) + ['import std::testing'] * ('testing::' in body) + ['import state::guard'] * ('guard::' in body)
        lines = [(l, None, None) for l in heads + ['']] + lines
        (package / f'src/m{m // PER_FILE}.test.kova').write_text('\n'.join(l for l, _, _ in lines))
        files.append(lines)
    return files


def owners(path, lines):
    """For each line of the formatted file: (function, node)."""
    out, at, left = [None], 0, squeezed(lines[0][0])
    for line in path.read_text().split('\n'):
        rest = squeezed(line)
        while not left and at + 1 < len(lines) and rest:
            at += 1
            left = squeezed(lines[at][0])
        out.append(lines[at][1:] if rest else (None, None))
        while rest:
            n = min(len(rest), len(left))
            if rest[:n] != left[:n]:
                return None  # an edit was applied; positions mean nothing
            rest, left = rest[n:], left[n:]
            while rest and not left:
                at += 1
                if at == len(lines):
                    return None
                left = squeezed(lines[at][0])
    return out


class Result:
    def __init__(self):
        self.codes = collections.defaultdict(list)   # function -> [(code, node)] the reference's errors
        self.warned = collections.defaultdict(list)  # function -> [(code, node, name)]
        self.verdict = {}                            # function -> accept, refuse, decline (the new engine)
        self.reason = {}
        self.finds = []                              # (function, kind, detail, reports)
        self.slips = 0


def check(kova, package, funcs, mode='compare', timeout=TIMEOUT):
    files = write(package, funcs)
    log = package / 'd.tsv'
    env = dict(os.environ, KOVA_CACHE='0', LC_ALL='C')
    if mode:
        env.update(KOVA_CHECKER=mode, KOVA_CHECKER_DIFF=str(log))
    try:
        ran = subprocess.run([kova, 'check', '.'], cwd=package, env=env, stdout=-1, stderr=-1, timeout=timeout, text=True, errors='replace')
        status, out, err = ran.returncode, ran.stdout, ran.stderr
    except subprocess.TimeoutExpired:
        status, out, err = None, '', ''
    return status, out, err, files, log


def check_kit(kova, mode='old'):
    """An error in the kit would stand in every program: stop before the first."""
    with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
        status, out, err, *_ = check(kova, Path(scratch) / 'p', [], mode)
    if status != 0 or 'error[' in out:
        sys.exit(f'the kit itself is not accepted:\n{out}{err}')


def crashed(status, out, err):
    return status not in (0, 1) or 'panic: ' in err or 'error: internal' in out


def compare_two(kova, reference, package, funcs, want=None):
    """What `compare` finds, from the reports of two compilers."""
    r = Result()
    todo = [list(range(len(funcs)))]
    while todo:
        some = todo.pop()
        sides = {}
        for side, program in (('old', reference), ('new', kova)):
            status, out, err, files, log = check(program, package, [funcs[i] for i in some], mode=None)
            if crashed(status, out, err):
                break
            got = sides[side] = Result()
            read(got, some, out, files, log, package)
            read(got, some, out, files, log, package, texts=True)
            # What the checker can't check it leaves unsaid beside an error, of another function too: ask again without those.
            quiet = [i for i in some if not got.codes[i]]
            if quiet and len(quiet) < len(some):
                status, out, err, files, log = check(program, package, [funcs[i] for i in quiet], mode=None)
                if crashed(status, out, err):
                    break
                read(got, quiet, out, files, log, package)
            for i in some:
                if any(c == 'cannot-check' for c, _ in got.codes[i]):
                    got.codes[i] = [c for c in got.codes[i] if c[0] != 'cannot-check']
                    if not got.codes[i]:
                        got.verdict[i] = 'decline'
        else:
            old, new = sides['old'], sides['new']
            r.slips += old.slips
            for i in some:
                r.codes[i], r.warned[i] = old.codes[i], old.warned[i]
                r.verdict[i] = 'refuse' if new.codes[i] else new.verdict.get(i, 'accept')
                r.reason[i] = 0
                if 'decline' in (r.verdict[i], old.verdict.get(i)):
                    continue
                was, now = ([c for c, _ in side.codes[i]] for side in (old, new))
                reports = ''
                for side, got in sides.items():
                    texts = [t.replace('.kova:+', '.kova:') for t in got.texts[i]]
                    reports += f'--- {side}:\n' + ''.join(t for t in texts if not (was or now) or ': error[' in t.split('\n')[0])
                if was and not now:
                    r.finds.append((i, 'unsafe', 'reference reported', reports))
                elif now and not was:
                    r.finds.append((i, 'verdict', 'the reference accepts', reports))
                elif was and was[0] != now[0]:
                    r.finds.append((i, 'diagnostic', 'first error', reports))
                elif not was:
                    lost, more = (collections.Counter(c for c, _, _ in side.warned[i]) for side in (old, new))
                    if lost != more:
                        names = [','.join(sorted(c)) for c in (lost - more, more - lost)]
                        r.finds.append((i, 'unsafe', f'ordered warnings: lacks {names[0]}; adds {names[1]}', reports))
            continue
        if len(some) > 1:
            half = len(some) // 2
            todo += [some[half:], some[:half]]
            continue
        kind = 'old crash' if side == 'old' else 'hang' if status is None else 'crash'
        r.finds.append((some[0], kind, crash_line(status, err), err[-3000:]))
        r.verdict[some[0]] = kind
        if want == signature(kind, r.finds[-1][2], '', None):
            break
    return r


def crash_line(status, err):
    first = next((l for l in err.splitlines() if 'panic: ' in l), f'exit {status}')
    return f'{first} in {" < ".join(PANIC.findall(err)[:4])}'


def compare(kova, package, funcs, want=None):
    """Compare all; a crash or a hang is narrowed to its function. `want`: the crash that is enough."""
    if isinstance(kova, tuple):
        return compare_two(*kova, package, funcs, want)
    r = Result()
    todo = [list(range(len(funcs)))]
    while todo:
        some = todo.pop()
        status, out, err, files, log = check(kova, package, [funcs[i] for i in some])
        if crashed(status, out, err):
            if len(some) > 1:
                half = len(some) // 2
                todo += [some[half:], some[:half]]
            else:
                names = [n for n in PANIC.findall(err)]
                kind = 'hang' if status is None else 'old crash' if any('Engine.engine_' in n for n in names[:1]) else 'crash'
                r.finds.append((some[0], kind, crash_line(status, err), err[-3000:]))
                r.verdict[some[0]] = kind
                if want == signature(kind, r.finds[-1][2], '', None):
                    break
            continue
        read(r, some, out, files, log, package)
    loud = [i for i, kind, detail, _ in r.finds if detail == 'ordered warnings']
    if loud:
        # The log doesn't say which: print them from each engine alone.
        said = {}
        for mode in ('old', 'new'):
            _, out, _, files, log = check(kova, package, [funcs[i] for i in loud], mode)
            alone = Result()
            read(alone, loud, out, files, log, package, texts=True)
            said[mode] = alone.texts
        for at, (i, kind, detail, reports) in enumerate(r.finds):
            if detail == 'ordered warnings':
                old, new = said['old'].get(i, []), said['new'].get(i, [])
                lost = [t for t in old if t not in new]
                more = [t for t in new if t not in old]
                names = lambda ts: ','.join(sorted({re.search(r'\[([a-z-]+)\]', t)[1] for t in ts}))
                r.finds[at] = i, kind, f'{detail}: lacks {names(lost)}; adds {names(more)}', 'old only:\n' + ''.join(lost) + 'new only:\n' + ''.join(more)
    return r


def read(r, some, out, files, log, package, texts=False):
    maps = []
    for m, lines in enumerate(files):
        maps.append(owners(package / f'src/m{m}.test.kova', lines))
    if texts:
        r.texts = collections.defaultdict(list)
        for block in out.split('\n\n'):
            head = next((l for l in block.splitlines() if ERROR.match(l)), None)
            if head:
                m, at = int(ERROR.match(head)[1]), int(ERROR.match(head)[2])
                own = maps[m]
                if own and at < len(own) and own[at] and own[at][0] is not None:
                    start = next((n for n in range(at, 0, -1) if own[n] and own[n][0] == own[at][0] and own[n][1] is None), at)
                    r.texts[some[own[at][0]]].append(re.sub(r'(m\d+\.test\.kova):\d+', lambda f: f'{f[1]}:+{at - start}', block[block.index(head):]) + '\n')
        return
    now = None
    for line in out.splitlines():
        if (found := ERROR.match(line)):
            m, at, level, code = int(found[1]), int(found[2]), found[3], found[4]
            own = maps[m]
            now = own and at < len(own) and own[at] or None
            if now and now[0] is not None:
                if level == 'error':
                    r.codes[some[now[0]]].append((code, now[1]))
                    r.slips += now[1] == 'test'
                else:
                    r.warned[some[now[0]]].append((code, now[1], found[5]))
            now = now and now[0] is not None and level == 'warning' and (some[now[0]], code, now[1])
        elif now and 'so this error is a warning until' in line:
            r.codes[now[0]].append((now[1], now[2]))
    # Spans of the log are bytes of the formatted file.
    spans = {}
    reports = {}
    if (texts := log.with_name('d.tsv.reports')).exists():
        for block in re.split('(?m)^=== ', texts.read_text(errors='replace'))[1:]:
            if (key := re.match(r'(.+?:\d+:\d+) ', block)):
                reports[key[1]] = block
    if not log.exists():
        return
    whole = {}
    for line in log.read_text(errors='replace').splitlines():
        key, kind, detail, _, _, _, reason, family = line.split('\t')
        name, start, end = key.rsplit(':', 2)
        if kind == 'state' and start == '0':
            start = detail.split(':')[0]
        if not (found := re.fullmatch(r'src/m(\d+)\.test\.kova', name)):
            if kind != 'body':
                r.finds.append((None, kind, 'kit: ' + detail, line))
            continue
        if name not in whole:
            whole[name] = (package / name).read_bytes()
        if (name, start) not in spans:
            head = whole[name][:int(start)].decode(errors='replace')
            tops = [t for t in map(TOP.match, head[-6000:].split('\n')) if t]
            if not tops:
                tops = [t for t in map(TOP.match, head.split('\n')) if t]
            last = head.rfind('\ntest "') > max(head.rfind('\npub fn '), head.rfind('\npub iterator '))
            spans[name, start] = some[int(tops[-1][1][4:])] if tops else None, last
        i, tested = spans[name, start]
        if kind == 'body':
            if not tested:
                r.verdict[i], r.reason[i] = detail, int(reason)
        else:
            r.finds.append((i, kind, ('test: ' if tested else '') + detail, reports.get(key, line)))


def shrunk(func, nodes):
    """`func` without `nodes`; a refused header takes its block along, or leaves its content."""
    f = func.copy()
    wanted = set()

    def pair(a, b):
        for x, y in zip(a, b):
            if id(x) in nodes:
                wanted.add(id(y))
            if x.kids is not None:
                pair(x.kids, y.kids)
            if x.other is not None:
                pair(x.other, y.other)
    pair(func.body, f.body)

    def clean(kids, arms=False):
        out = []
        for n in kids:
            if n.kids is not None:
                n.kids = clean(n.kids, n.text.startswith('match'))
            if n.other is not None:
                n.other = clean(n.other) or None
            if arms or n.pinned and id(n) not in wanted:
                out.append(n)
            elif id(n) in wanted:
                if n.pinned:
                    out.append(n)
                elif n.kids and n.text.startswith(('if', 'for {')) and len(n.kids) < 4:
                    out += [k for k in n.kids if not k.pinned]
            elif n.kids == [] and not n.other:
                pass
            else:
                out.append(n)
        return out
    f.body = clean(f.body)
    return f


def quiet(func, warned, r):
    """`func` with what its warnings name read, or written as the warning says."""
    f = func.copy()
    twins = {}

    def pair(a, b):
        for x, y in zip(a, b):
            twins[id(x)] = y
            pair(x.kids or [], y.kids or [])
            pair(x.other or [], y.other or [])
    pair(func.body, f.body)
    modes = {}
    for code, node, name in warned:
        node = twins.get(id(node))
        if code == 'unchanged-var' and node is not None:
            node.text = node.text.replace('var ', 'let ', 1)
        elif code in ('unchanged-mut', 'unused-own') and node is None:
            modes[name] = 'read'
        elif code == 'unchanged-mut':
            node.text = node.text.replace('mut ', '', 1)
        elif code in ('unused-local', 'unused-parameter', 'unused-item', 'unused-counter') and name:
            if node is not None and node.text.startswith('lock ') and not re.fullmatch(state_gen.NAME, name):
                place = re.search(state_gen.NAME + r'(\.\w+(\[\d+\])?)?', node.text)[0]  # the lock itself is unused
                new = state_gen.Node(f't += rd_q({place})' if place[0] == 'b' or place.endswith('.spare') else f't += {place}.rd()')
            elif name in ('n', 'fuel'):
                new = state_gen.Node(f't += {name}')
            elif name == 't':
                new = state_gen.Node('if t > 90 {', [state_gen.Node('panic("t")')])
            else:
                kind = state_gen.letter(name)
                if kind == 'n':
                    new = state_gen.Node(f't += {name}')
                elif kind == 'nu':
                    new = state_gen.Node(f'if {name} > 1 {{', [state_gen.Node('t += 1')])
                elif kind == 'no':
                    new = state_gen.Node(f'if {name} == null {{', [state_gen.Node('t += 1')])
                elif kind == 'ns':
                    new = state_gen.Node(f't += u64({name}.len())')
                elif kind == 'sp':
                    new = state_gen.Node(f't += {name}.n')
                elif kind not in ('a', 'b', 'p', 'i', 'v', 'x', 'xs', 'er', 'fa', 'hd', 'gd', 'ch'):
                    new = state_gen.Node('t += ' + state_gen.Gen.reader(None, kind, name))
                elif kind == 'i':
                    new = state_gen.Node(f't += u64({name})')
                else:
                    continue
            for kids, _ in state_gen.blocks(f):
                spot = next((i for i, k in enumerate(kids) if k is node), None)
                if node is None and kids is f.body:
                    spot = 1
                elif spot is not None and node.kids is not None:
                    kids, spot = node.kids, -1
                if spot is not None:
                    low, high = max(spot + 1, 2 if kids is f.body else 0), len(kids)
                    if kids and kids[-1].kids is None and state_gen.leaves(kids[-1].text):
                        high -= 1
                    kids.insert(low + r.below(max(1, high - low + 1)), new)
                    break
    f.params = [(p, modes.get(p, m)) for p, m in f.params]
    return f


def key_of(func):
    return hashlib.sha1(text_of(func, 'walk', test=False).encode()).digest()[:10]


BESIDE = re.compile(r'\b(?:join|grow)_[sl](?:_all)?\(')  # the calls of `Gen.view_beside`


def without_beside(func):
    f = func.copy()
    for kids, _ in state_gen.blocks(f):
        kids[:] = [n for n in kids if not BESIDE.search(n.text)]
    return f


def missed(text):
    """Whether a call borrows a part of a read-only name of a whole value, and after it, through a writable name of its owner, another
    part with `mut`: `let x: Two = w  let s: String = x.b  join(s, mut w.a)`. `x` views all of `w`, so it is to be refused, as it is on
    the owner itself and with the arguments the other way round. The older engine misses this one form."""
    name = r'[a-z]{1,2}\d+'
    written = set(re.findall(rf'(?m)let ({name}): mut [^=\n]+ = mut ', text))
    whole = {n: o for n, o in re.findall(rf'(?m)let ({name}): (?!mut )[^=\n]+ = ({name})$', text) if o in written}
    return any(of in whole and re.search(rf'\([^\n]*\b{part}\b[^\n]*, mut {whole[of]}[.\[]', text)
               for part, of in re.findall(rf'(?m)^ *(?:let )?({name})(?:: (?!mut )[^=\n]+)? = ({name})[.\[]', text))


def batch(job):
    kova, number, size, repair, changes, keep, only = job
    r = Random(number * 0x9e3779b1 + 7)
    count = collections.Counter()
    codes, reasons, words, covered = (collections.Counter() for _ in range(4))
    finds, valid, sound, calm, seen = [], [], [], [], set()  # sound: the new engine accepts it too
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    start = time.monotonic()

    loud, quits = [], collections.defaultdict(list)

    def once(funcs, step):
        fresh = []
        for f in funcs:
            if r.below(25):
                f = state_gen.tidy(f)
            if r.below(20):
                f = state_gen.used(f, r)
            if (k := key_of(f)) not in seen:
                seen.add(k)
                fresh.append(f)
        if not fresh:
            return []
        got = compare(kova, scratch / 'p', fresh)
        refused = []
        loud.clear()
        for i, f in enumerate(fresh):
            bad = got.codes.get(i)
            if not bad and got.verdict.get(i) == 'decline' and missed(text_of(f, 'walk', test=False)):
                count['given up, to be refused, missed by the older engine'] += 1
                continue
            count['programs'] += 1
            count['old refused' if bad else 'old accepted'] += 1
            count[f'{"valid" if not bad else "refused"} {got.verdict.get(i)}'] += 1
            if got.verdict.get(i) in ('accept', 'refuse', 'decline'):
                side = 'refused' if bad else 'valid'
                count[f'bodies {side}'] += 1
                count[f'bodies {side} decided'] += got.verdict[i] != 'decline'
                if got.verdict[i] != 'decline':
                    constructs.cover(covered, side, text_of(f, 'walk', test=False))
            if got.verdict.get(i) == 'decline':
                reasons[f'{got.reason[i]} {"refused" if bad else "warned" if got.warned.get(i) else "valid"}'] += 1
            if bad and got.verdict.get(i) == 'accept':
                reasons['accept, said by the parser or the header: ' + ','.join(sorted({c for c, _ in bad}))] += 1
            for c in {c for c, _ in bad or ()}:
                codes[c] += 1
            if bad:
                refused.append((f, bad))
            elif got.verdict.get(i) not in ('crash', 'hang', 'old crash'):
                count['quiet ' + str(got.verdict.get(i))] += not got.warned.get(i)
                valid.append(f)
                if keep and got.verdict.get(i) == 'accept':
                    sound.append(f)
                if got.warned.get(i):
                    loud.append((f, got.warned[i]))
                else:
                    calm.append(f)
                    if got.verdict.get(i) == 'decline':
                        quits[got.reason[i]].append(f)
                for w in set(re.findall(r'\b(?:for let|for mut|for|if|match|lock mut|lock|taskgroup|spawn|hold|std::HandleMap|Set<|std::Channel|receive|fn\(String\) u64|try|own|mut|mem::\w+|yield|break|continue|panic|let|var)(?!\w)|\?\?', text_of(f, 'walk', test=False))):
                    words[w] += 1
        count['slips'] += got.slips
        lost = {i for i, kind, *_ in got.finds if kind == 'output' and i is not None and BESIDE.search(text_of(fresh[i], 'walk', test=False))}
        if lost:
            # The older engine loses such a write, so its output differs. Without the call, only another cause still shows.
            order = sorted(lost)
            again = compare(kova, scratch / 'p', [without_beside(fresh[i]) for i in order])
            for i in order:
                got.finds = [f for f in got.finds if f[:2] != (i, 'output')]
            for j, kind, detail, reports in again.finds:
                if j is not None and kind == 'output':
                    fresh[order[j]] = without_beside(fresh[order[j]])
                    got.finds.append((order[j], kind, detail, reports))
                    lost.discard(order[j])
            count['write beside a view, lost by the older engine'] += len(lost)
        for i, kind, detail, reports in got.finds:
            if kind in ('later', 'wording') or detail == 'ordered warnings: lacks ; adds ':  # the same lines, made in another order
                count[kind if kind != 'unsafe' else 'order'] += 1
                continue
            f = None if i is None else fresh[i]
            finds.append(dict(batch=number, step=step, kind=kind, detail=detail, reports=reports,
                              old=sorted({c for c, _ in got.codes.get(i, ())}), new=got.verdict.get(i),
                              program=f and text_of(f, 'walk0'), tree=f and f.packed(),
                              sign=signature(kind, detail, reports, got.codes.get(i))))
        return refused

    left = once([state_gen.Gen(r, only=only).function() for _ in range(size)], 'new')
    for n in range(repair):
        nexts = []
        for f, bad in left:
            nodes = {id(node) for _, node in bad if node not in (None, 'test')}
            if nodes:
                nexts.append(shrunk(f, nodes))
        warned = [quiet(f, w, r) for f, w in loud]
        left = once(nexts + warned, 'repair')
    for n in range(changes):
        if not valid:
            break
        funcs = []
        for _ in range(size):
            pool = calm if calm and r.below(4) else valid
            f, _how = state_gen.change(r.pick(pool), r.pick(valid), r, only)
            if r.below(4) == 0:
                f, _how = state_gen.change(f, r.pick(valid), r, only)
            funcs.append(f)
        warned = [quiet(f, w, r) for f, w in loud]
        once(funcs + warned, 'change')
    shutil.rmtree(scratch)
    for i in range(len(sound) - 1, 0, -1):  # all of them, in a random order
        j = r.below(i + 1)
        sound[i], sound[j] = sound[j], sound[i]
    kept = [f.packed() for f in sound[:keep]]
    smallest = {stop: [len(some), min(some, key=size_of).packed(), r.pick(some).packed()] for stop, some in quits.items()}
    return dict(batch=number, count=count, codes=codes, reasons=reasons, words=words, finds=finds, valid=kept, quits=smallest, covered=covered, seconds=time.monotonic() - start)


def smaller(func):
    """Programs one step smaller."""
    out = []

    def add(edit):
        f = func.copy()
        lists = [k for k, _ in state_gen.blocks(f)]
        nodes = [n for k in lists for n in k]
        edit(f, lists, nodes)
        out.append(f)
    lists = [k for k, _ in state_gen.blocks(func)]
    for a, kids in enumerate(lists):
        for i, n in enumerate(kids):
            last = kids is func.body and i == len(kids) - 1
            if not last:
                for w in (8, 4, 2, 1):
                    if i + w <= len(kids) - (kids is func.body):
                        add(lambda f, ls, ns, a=a, i=i, w=w: ls[a].__delitem__(slice(i, i + w)))
            if n.kids is not None:
                inner = n.kids if not n.text.startswith('match') else None
                if inner is not None:
                    add(lambda f, ls, ns, a=a, i=i: ls[a].__setitem__(slice(i, i + 1), ls[a][i].kids))
                    if n.other is not None:
                        add(lambda f, ls, ns, a=a, i=i: ls[a].__setitem__(slice(i, i + 1), ls[a][i].other))
                        add(lambda f, ls, ns, a=a, i=i: setattr(ls[a][i], 'other', None))
                else:
                    for j in range(len(n.kids)):
                        add(lambda f, ls, ns, a=a, i=i, j=j: ls[a].__setitem__(slice(i, i + 1), ls[a][i].kids[j].kids))
    nodes = [n for k in lists for n in k]
    for i, n in enumerate(nodes):
        texts = set()
        for m in re.finditer(r'\(', n.text):
            depth, end = 0, None
            for j in range(m.start(), len(n.text)):
                depth += (n.text[j] == '(') - (n.text[j] == ')')
                if depth == 0:
                    end = j + 1
                    break
            if end is None:
                continue
            head = re.search(r'[\w>.:-]*$', n.text[:m.start()])
            whole = n.text[head.start():end]
            texts |= {n.text[:head.start()] + new + n.text[end:] for new in ('n', '1') if whole != new}
            inside = n.text[m.start() + 1:end - 1]
            if not head[0]:
                texts.add(n.text[:m.start()] + inside + n.text[end:])
            for sign in (' + ', ' && ', ' || ', ', '):
                if sign in inside:
                    a, b = inside.split(sign, 1)
                    texts |= {n.text[:m.start()] + '(' + a + ')' + n.text[end:], n.text[:m.start()] + '(' + b + ')' + n.text[end:]}
            if inside not in ('n', '') and head[0].startswith('mk_'):
                texts.add(n.text[:m.start()] + '(n)' + n.text[end:])
            if head[0] in ('passed', 'swapped', 'look'):
                texts.add(n.text[:head.start()] + re.sub('^mut ', '', inside) + n.text[end:])
        for sign in (' + ', ' && ', ' || '):
            if sign in n.text:
                a, b = n.text.split(sign, 1)
                front = re.match(r'(?:if |for |t \+= |return )', a)
                texts |= {a + (' {' if n.kids is not None else ''), (front[0] if front else '') + b}
        for new in texts:
            if new != n.text and new.strip():
                add(lambda f, ls, ns, i=i, new=new: setattr(ns[i], 'text', new))
    for i, (p, m) in enumerate(func.params):
        if p not in ('x0',) and not (func.kind == 'method' and i == 0):
            add(lambda f, ls, ns, i=i: f.params.pop(i))
        if m != 'read':
            add(lambda f, ls, ns, i=i, p=p: f.params.__setitem__(i, (p, 'read')))
    if func.cpu:
        add(lambda f, ls, ns: setattr(f, 'cpu', False))
    if func.kind in ('method', 'iterator', 'generic'):
        def plain(f, ls, ns):
            f.kind = 'fn'
        add(plain)
    if func.result != 'n':
        def number(f, ls, ns):
            f.result = 'n'
            f.body[-1] = state_gen.Node('return n')
        add(number)
    if func.result == 'n' and func.body and func.body[-1].text != 'return n':
        add(lambda f, ls, ns: f.body.__setitem__(-1, state_gen.Node('return n')))
    return out


def size_of(func):
    return len(text_of(func, 'w', test=False))


def reduce_one(job):
    kova, find = job
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    f = state_gen.Func.unpacked(find['tree'])
    for n in [n for k, _ in state_gen.blocks(f) for n in k]:
        n.pinned = False
    want, best = find['sign'], find
    try:
        for _ in range(60):
            now, steps = size_of(f), {}
            for c in smaller(f):
                if size_of(c) < now or c.params != f.params:
                    steps.setdefault(key_of(c), c)
            steps = sorted(steps.values(), key=size_of)
            hit = None
            for i in range(0, len(steps), 60):
                got = compare(kova, scratch / 'p', steps[i:i + 60], want)
                hits = {}
                for j, kind, detail, reports in got.finds:
                    if j is not None and signature(kind, detail, reports, got.codes.get(j)) == want:
                        hits.setdefault(j, (kind, detail, reports))
                if hits:
                    j = min(hits)
                    hit = steps[i + j]
                    best = dict(find, detail=hits[j][1], reports=hits[j][2], old=sorted({c for c, _ in got.codes.get(j, ())}),
                                program=text_of(hit, 'walk0'), tree=hit.packed(), reduced=True)
                    break
            if hit is None:
                break
            f = hit
        if want.startswith('output') and not isinstance(kova, tuple):
            best = dict(best, unbuilt=only_new_builds(kova, scratch / 'p', bounded(f.copy())))
    finally:
        shutil.rmtree(scratch)
    return best


def only_new_builds(kova, package, func):
    """The old engine accepts it, and then its lowering is refused as `not-supported`; the new one's is built."""
    said = []
    for mode in ('old', 'new'):
        write(package, [func])
        try:
            ran = subprocess.run([kova, 'test', '--no-cache', '.'], cwd=package, stdout=-1, stderr=-1, timeout=60, text=True, errors='replace',
                                 env=dict(os.environ, KOVA_CHECKER=mode, KOVA_CACHE='0', LC_ALL='C'))
        except subprocess.TimeoutExpired:
            return False
        said.append(ran.stdout + ran.stderr)
    return 'error[not-supported]' in said[0] and 'error[' not in said[1] and bool(re.search(r'(?m)^1 test: ', said[1]))


def reduce(args):
    groups = collections.defaultdict(list)
    for line in open(Path(args.out) / 'finds.jsonl'):
        f = json.loads(line)
        f['sign'] = signature(f['kind'], f['detail'], f['reports'], [(c, None) for c in f['old']])
        if f['tree'] and (not args.only or re.search(args.only, f['sign'])):
            groups[f['sign']].append(f)
    done = Path(args.out) / 'reduced.jsonl'
    have = collections.Counter(json.loads(l)['sign'] for l in done.open()) if done.exists() else {}
    jobs = []
    for sign, some in groups.items():
        some.sort(key=lambda f: len(f['program']))
        jobs += [(args.kova, f) for f in some[have.get(sign, 0):args.each]]
    with cf.ProcessPoolExecutor(args.jobs) as pool, done.open('a') as out:
        for f in pool.map(reduce_one, jobs):
            f['count'] = len(groups[f['sign']])
            out.write(json.dumps(f) + '\n')
            out.flush()
            print(f'##### {f["sign"]}  ({f["count"]} found)\n{f["program"].split(chr(10) + "test ")[0]}', flush=True)
    return 0


GATE = ('unsafe', 'verdict', 'output', 'crash', 'hang')
WAVES = (2, 3, 4)  # programs of one signature reduced before it counts as known


def known_causes(path):
    """Rows of `signature regex, program regex, lane, cause`, tab-separated, after a header."""
    rows = [l.split('\t') for l in Path(path).read_text().splitlines()[1:] if l.strip()] if path else []
    return [(re.compile(sign), re.compile(program, re.S), f'{lane}: {cause}') for sign, program, lane, cause in rows]


def reduce_decline(job):
    """A valid function the new engine gives up on, as small as it stays so, at the same stop."""
    kova, stop, tree = job
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    f = state_gen.Func.unpacked(tree)
    for n in [n for k, _ in state_gen.blocks(f) for n in k]:
        n.pinned = False
    try:
        for _ in range(60):
            steps = sorted({key_of(c): c for c in smaller(f) if size_of(c) < size_of(f) or c.params != f.params}.values(), key=size_of)
            for i in range(0, len(steps), 60):
                got = compare(kova, scratch / 'p', steps[i:i + 60])
                hit = next((j for j in range(len(steps[i:i + 60])) if got.verdict.get(j) == 'decline' and got.reason.get(j) == stop
                            and not any(c != 'dropped-result' or node is not None for c, node in got.codes.get(j, ()))), None)
                if hit is not None:
                    f = steps[i + hit]
                    break
            else:
                break
    finally:
        shutil.rmtree(scratch)
    return stop, f.packed(), text_of(f, 'walk0', test=False)


def declines(args, out, quits, valid):
    """The valid functions without a warning on which the new engine gives up: their share, and each stop with its programs."""
    count = {stop: sum(n for n, *_ in some) for stop, some in quits.items()}
    order = sorted(count, key=count.get, reverse=True)
    jobs = []
    for stop in order:
        trees = sorted((t for _, *two in quits[stop] for t in two), key=lambda t: len(json.dumps(t)))
        # The smallest, and from anywhere: one stop may have several causes.
        jobs += [(args.kova, stop, t) for t in ([trees[0]] + trees[1::max(1, len(trees) // 3)][:3])]
    found = collections.defaultdict(dict)
    with cf.ProcessPoolExecutor(args.jobs) as pool:
        for stop, tree, text in pool.map(reduce_decline, jobs):
            found[stop].setdefault(text.strip(), tree)
    total = sum(count.values())
    text = [f'the new engine gives up on {total} of {valid} valid functions without a warning, {100 * total / max(valid, 1):.2f} %, at {len(order)} stops']
    text += [f'  {count[stop]:6} at stop {stop}' for stop in order[:10]]
    (out / 'declines.txt').write_text('\n'.join(text + [f'\n##### stop {stop}, {count[stop]} functions\n{body}' for stop in order for body in sorted(found[stop], key=len)]) + '\n')
    with (out / 'declines.jsonl').open('w') as kept:
        for stop in order:
            for body, tree in found[stop].items():
                kept.write(json.dumps(dict(stop=stop, count=count[stop], program=body, tree=tree)) + '\n')
    print('\n'.join(text), flush=True)


def judge(args, out, finds, version):
    """Reduce a few finds of each signature and print those no known cause explains."""
    known = known_causes(args.known)
    groups = collections.defaultdict(list)
    for f in finds:
        if f['kind'] in GATE and f['tree']:
            groups[f['sign']].append(f)
    for some in groups.values():
        some.sort(key=lambda f: len(f['program']))
    new, seen, met = {}, set(), collections.Counter()
    with cf.ProcessPoolExecutor(args.jobs) as pool, (out / 'reduced.jsonl').open('a') as kept:
        for wave in WAVES:
            jobs = []
            for sign, some in groups.items():
                if sign not in new:
                    # The smallest first, then from anywhere: the rest may have another cause.
                    jobs += [(args.kova, some.pop(0 if n % 2 == 0 else len(some) // 2)) for n in range(min(wave, len(some)))]
            for f in pool.map(reduce_one, jobs):
                kept.write(json.dumps(f) + '\n')
                body = f['program'].split('\n\ntest "')[0]
                cause = 'approved: a program whose old lowering is `not-supported`, and whose new one builds' if f.get('unbuilt') else next((c for sign, program, c in known if sign.search(f['sign']) and program.search(body)), None)
                if cause:
                    met[cause] += 1
                elif body not in seen:
                    seen.add(body)
                    new.setdefault(f['sign'], []).append(f)
    text = [f'known causes met: {len(met)}'] + [f'  {c}' for c in sorted(met)] + [f'NEW CAUSES: {len(new)}']
    for sign, some in new.items():
        for f in some:
            text.append(f'\n##### {sign} (batch {f["batch"]}, new engine: {f["new"]}, old codes: {",".join(f["old"]) or "none"})\n{f["program"]}')
            text.append(f['reports'][:3000])
    (out / 'new.txt').write_text('\n'.join(text) + '\n')
    print('\n'.join(text)[:12000], flush=True)
    return len(new)


def run(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    only = tuple(w for w in args.only.split(',') if w)
    if wrong := set(only) - set(state_gen.CONSTRUCTS):
        sys.exit(f'no construct {", ".join(wrong)}; there are: {", ".join(state_gen.CONSTRUCTS)}')
    total = {k: collections.Counter() for k in ('count', 'codes', 'reasons', 'words')}
    kinds, every, quits, covered = collections.Counter(), [], collections.defaultdict(list), collections.Counter()
    start = said = time.monotonic()
    version = subprocess.run([args.kova[0] if isinstance(args.kova, tuple) else args.kova, 'version'], stdout=-1, text=True).stdout.strip()
    number = args.seed
    c = total['count']
    with cf.ProcessPoolExecutor(args.jobs) as pool, (out / 'finds.jsonl').open('a') as finds, (out / 'valid.jsonl').open('a') as valid:
        going = collections.deque()
        while going or c['programs'] < args.count:
            while c['programs'] < args.count and len(going) < args.jobs + 1:
                going.append(pool.submit(batch, (args.kova, number, args.size, args.repair, args.change, args.keep, only)))
                number += 1
            done = going.popleft().result()
            for k in total:
                total[k].update(done[k])
            covered.update(done['covered'])
            for f in done['finds']:
                f.update(stamp=STAMP, version=version)
                finds.write(json.dumps(f) + '\n')
                kinds[f['kind']] += 1
                every.append(f)
            finds.flush()
            for stop, some in done['quits'].items():
                quits[stop].append(some)
            for tree in done['valid']:
                valid.write(json.dumps(tree) + '\n')
            minutes = (time.monotonic() - start) / 60
            summary = dict(stamp=STAMP, version=version, seeds=[args.seed, done['batch']], only=only, minutes=minutes, finds=kinds, **total)
            (out / 'summary.json').write_text(json.dumps(summary, indent=1))
            if time.monotonic() - said > 60 or not going:
                said = time.monotonic()
                print(f'{c["programs"]} programs, {100 * c["old accepted"] // c["programs"]} % valid, {c["programs"] / minutes:.0f} a minute; '
                      f'{dict(kinds)}', flush=True)
    declined = c['valid decline'] + c['refused decline']
    print(f'seeds {args.seed}..{number - 1}, generator {STAMP}; the new engine declined {declined} ({c["quiet decline"]} of them valid without a warning)')
    share = lambda side: f'{c[f"bodies {side} decided"]} of {c[f"bodies {side}"]} ({100 * c[f"bodies {side} decided"] / max(c[f"bodies {side}"], 1):.1f} %)'
    # Only these prove anything: behind the place where it gives up, a wrong accept can't show.
    print(f'fully decided by the new engine: {share("valid")} of the valid bodies, {share("refused")} of those to be refused', flush=True)
    constructs.report(covered, out)
    if args.pick:
        return 0
    new = judge(args, out, every, version)
    declines(args, out, quits, sum(n for k, n in c.items() if k.startswith('quiet ')))
    return 1 if new else 0


def bounded(func):
    """`func` with fuel in each loop that could turn forever."""
    if not any(n.text.startswith(('let fuel', 'var fuel')) for n in func.body):
        func.body.insert(0, state_gen.Node('var fuel: u64 = 0', pinned=True))
    for n in func.body:
        n.text = n.text.replace('let fuel', 'var fuel')
    for kids, _ in state_gen.blocks(func):
        for n in kids:
            n.text = re.sub(r'^(for \w+ in )(?:0|T\(0\))(\.\.<?=?)T\.MAX', r'\1T.MAX - 2\2T.MAX', n.text)
            if n.text.startswith('for ') and not re.search(r' in ', n.text) and not (n.kids and n.kids[0].text.startswith('fuel =')):
                n.kids.insert(0, state_gen.Node('fuel = step(fuel)', pinned=True))
    return func


def each_alone(func, name):
    """Its test, once for each number: a panic ends a test, so in one test no later number would run, nor the leak check."""
    out = func.test(name)
    at = next(i for i, l in enumerate(out) if l.startswith('    for n in 0..<u64('))
    last = int(re.search(r'u64\((\d+)\)', out[at])[1])
    return [l for k in range(last) for l in [out[0].replace(f'"{name}"', f'"{name}n{k}"'), *out[1:at], f'    for n in u64({k})..<{k + 1} {{', *out[at + 1:], '']]


def on_threads(func, name):
    """The same tests with the machine's own threads: a simulated world runs its tasks one after another, so no race can show."""
    return [l.replace('(sim: testing::World)', '(io: std::Io)') for l in each_alone(func, name) if l != '    let io: std::Io = sim.io()']


def overlapping(funcs, kit):
    """`funcs` and the kit so that the tasks of a group run at the same time (`state_kit/meet.c`): each spawned function is a copy that
    waits for the others first, and the parent waits after each `spawn`. A plain call of the same function doesn't."""
    out, names = [f.copy() for f in funcs], set()

    def meets(m):
        names.add(m[2])
        return f'{m[1]}{m[2]}_met('
    for f in out:
        for kids, _ in state_gen.blocks(f):
            for i in range(len(kids) - 1, -1, -1):
                kids[i].text, spawns = re.subn(r'(\bspawn [^(]*?)(\w+)\(', meets, kids[i].text)
                if spawns:
                    kids.insert(i + 1, state_gen.Node(f'meet_spawn({spawns})'))
    whole = re.compile(rf'(?ms)^((?:#c\(\w+\)\n)?(?:pub )?fn (?:\([^)\n]*\)(?:->|\.))?)({"|".join(names) or "-"})((?:<[^>\n]*>)?\([^\n]*\{{\n)(.*?^\}}\n)')
    kit = {name: text + ''.join(f'\n{m[1]}{m[2]}_met{m[3]}    meet_task()\n{m[4]}' for m in whole.finditer(text)) if name.endswith('.kova') and '/' not in name else text
           for name, text in kit.items()}
    read = lambda name: (HERE / 'state_kit' / name).read_text()
    return out, {**kit, 'meet.kova': read('meet.kova'), '../meet.c': read('meet.c'), '../c.h': read('meet.h') + kit.get('../c.h', ''),
                 '../kova.toml': 'name = "state"\nversion = "0.1.0"\n\n[c]\nsources = ["meet.c"]\n'}


def calmed(func):
    """`func` without the panics that aren't the subject: a sum that got large, a loop that has no end. A test judges only what ran."""
    f, made = func.copy(), 0
    for kids, _ in state_gen.blocks(f):
        for n in list(kids):
            if re.fullmatch(r'if (t|n\d+) > 90 \{', n.text) and [k.text for k in n.kids] == ['panic("much")']:
                n.text = n.text.replace('> 90 ', '> 9000000000000000000 ')
            if n.kids and n.kids[0].text == 'fuel = step(fuel)':
                name, made = f'fuel{made}', made + 1  # one for each loop, so that a later loop still turns
                if (m := re.fullmatch(r'for (.+) \{', n.text)) and ' in ' not in n.text and not n.text.startswith('for let '):
                    n.text = f'for {name} < 5 && ({m[1]}) {{'
                elif n.text == 'for {' and any(k.text == 'break' for ks, _ in state_gen.blocks(state_gen.Func(f.params, f.result, n.kids, f.kind, f.cpu)) for k in ks):
                    n.kids.insert(1, state_gen.Node(f'if {name} > 5 {{', [state_gen.Node('break')]))
                else:
                    continue
                n.kids[0] = state_gen.Node(f'{name} = step({name})', pinned=True)
                kids.insert(next(i for i, k in enumerate(kids) if k is n), state_gen.Node(f'var {name}: u64 = 0', pinned=True))
    return f


def calm_where_accepted(kova, package, funcs, mode):
    """Each function calmed, if the checker still accepts it so."""
    calm, bad = [calmed(f) for f in funcs], set()
    todo = [list(range(len(funcs)))]
    while todo:
        some = todo.pop()
        status, out, err, files, log = check(kova, package, [calm[i] for i in some], mode)
        if crashed(status, out, err):
            if len(some) > 1:
                todo += [some[len(some) // 2:], some[:len(some) // 2]]
            else:
                bad |= set(some)
            continue
        r = Result()
        read(r, some, out, files, log, package)
        bad |= {i for i in some if r.codes.get(i) or r.verdict.get(i) == 'decline'}
    return [f if i in bad else c for i, (f, c) in enumerate(zip(funcs, calm))], len(funcs) - len(bad)


def ends(kova, package, funcs, mode):
    """Those of `funcs` whose tests end in a simulated world. It reports a deadlock of the program's own; real threads would wait for ever."""
    out, todo = [], [funcs]
    while todo:
        some = todo.pop()
        write(package, some, each_alone)
        try:
            ran = subprocess.run([kova, 'test', '--no-cache', '.'], cwd=package, env=dict(os.environ, KOVA_CHECKER=mode, KOVA_CACHE='0', LC_ALL='C'),
                                 stdout=-1, stderr=-1, timeout=60, text=True, errors='replace')
            text = ran.stdout + ran.stderr
        except subprocess.TimeoutExpired:
            text = ''
        if re.search(r'(?m)^\d+ tests?: ', text):
            stuck = {int(n) for block in re.split(r'(?m)^(?=FAIL  )', text)[1:] if 'a deadlock' in block for n in re.findall(r'"walk(\d+)n\d"', block.split('\n')[0])}
            out += [f for i, f in enumerate(some) if i not in stuck]
        elif len(some) > 1:
            todo += [some[len(some) // 2:], some[:len(some) // 2]]
        elif 'error' in text:  # not built: the caller says so
            out += some
    return out


def execute(job):
    """Build and run the tests of accepted functions with the address sanitizer, or the thread sanitizer."""
    global KIT
    kova, number, funcs, mode, threads = (*job, False)[:5]
    kit = KIT
    funcs = [bounded(state_gen.Func.unpacked(f)) for f in funcs]
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    funcs, calm = calm_where_accepted(kova, scratch / 'p', funcs, mode)
    waits = 0
    if threads:
        waits, funcs = len(funcs), ends(kova, scratch / 'p', funcs, mode)
        waits -= len(funcs)
        funcs, KIT = overlapping(funcs, KIT)
    out, todo, count = [], [list(range(len(funcs)))] if funcs else [], collections.Counter({'functions': 0, 'to their end': 0, 'calmed': calm, 'left out, a deadlock of their own': waits})
    env = dict(os.environ, KOVA_CHECKER=mode, KOVA_CACHE='0', LC_ALL='C', **({} if sys.platform == 'darwin' else {'ASAN_OPTIONS': 'detect_leaks=1'}))  # macOS has no leak check
    env.pop('KOVA_CHECKER_DIFF', None)
    while todo:
        some = todo.pop()
        write(scratch / 'p', [funcs[i] for i in some], on_threads if threads else each_alone)
        try:
            ran = subprocess.run([kova, 'test', '--sanitize=thread' if threads else '--sanitize', '--no-cache', '.'], cwd=scratch / 'p', env=env, stdout=-1, stderr=-1,
                                 timeout=240, text=True, errors='replace')
            text = ran.stdout + ran.stderr
        except subprocess.TimeoutExpired as late:
            # `kova` names a test that runs longer than a minute.
            stuck = {int(n) for n in re.findall(r'"walk(\d+)n\d" has been running', (late.stderr or b'').decode(errors='replace'))}
            for i in stuck:
                count['stuck'] += 1
                out.append(dict(kind='stuck', text='', tree=funcs[some[i]].packed(), program=text_of(funcs[some[i]], 'walk0')))
            if stuck and len(stuck) < len(some):
                todo.append([f for i, f in enumerate(some) if i not in stuck])
                continue
            text = 'timeout'
        summary = re.search(r'(?m)^(\d+) tests?: (\d+) passed, (\d+) failed', text)
        if not summary:
            if len(some) == 1:
                kind = 'given up in build' if 'cannot-check' in text and mode == 'cut' else 'build'
                count['not built'] += 1
                out.append(dict(kind=kind, text=text[-3000:], tree=funcs[some[0]].packed(), program=text_of(funcs[some[0]], 'walk0')))
            else:
                todo += [some[len(some) // 2:], some[:len(some) // 2]]
            continue
        count['ran'] += int(summary[1])
        count['passed'] += int(summary[2])
        count['functions'] += len(some)
        failed = {int(n) for n in re.findall(r'(?m)^FAIL  .*"walk(\d+)n\d"', text)}
        count['to their end'] += len(some) - len(failed)
        if threads:
            for i in (i for i in range(len(some)) if i not in failed):
                count['of them, a task writes what another one has too'] += shared(funcs[some[i]])[1]
        for block in re.split(r'(?m)^(?=FAIL  )', text)[1:]:
            if not (name := re.search(r'"walk(\d+)n\d"', block.split('\n')[0])):
                continue
            f = funcs[some[int(name[1])]]
            if re.search(r'Sanitizer|runtime error: |heap check:|signal|double free|freed', block):
                out.append(dict(kind='sanitizer', text=block[:4000], tree=f.packed(), program=text_of(f, 'walk0')))
            elif 'panic' in block:
                count['panicked'] += 1
            else:
                count['failed another way'] += 1
                out.append(dict(kind='failed', text=block[:2000], tree=f.packed(), program=text_of(f, 'walk0')))
    KIT = kit
    shutil.rmtree(scratch)
    return number, count, out


def printed(func, name):
    """A test that ends in a panic with what the function gave and what it left in its arguments."""
    out = func.test(name)
    at = next(i for i, l in enumerate(out) if l.startswith('    for n in '))
    call = next(i for i in range(len(out) - 1, 0, -1) if name + '(' in out[i])
    out[call] = f'        got = (got * 31 + {out[call].strip()}) % 1000003'
    left = [f'        got = (got * 31 + {state_gen.Gen.reader(None, state_gen.letter(p), p)}) % 1000003' for p, m in func.params if m == 'mut']
    return out[:at] + ['    var got: u64 = 0'] + out[at:call + 1] + left + ['    }', '    panic("got ${got}")', '}']


PLACE = r'[a-z]{1,2}\d+(?:\.\w+|\[\w+\])*'


def copied(func):
    """`func` with a copy wherever a `let` takes a view of a place, or None if it has none. An accepted program gives the
    same: nothing may change what a view shows while it is in use."""
    f, some = func.copy(), False
    for kids, _ in state_gen.blocks(f):
        for n in kids:
            if (m := re.fullmatch(rf'(let \w+: (\??\w[^=]*) = {PLACE})', n.text)) and not m[2].startswith(('mut ', '?mut ', '[]', 'fn(', 'Tracked', 'guard::', 'std::', 'u64', 'usize', '?u64')):
                n.text, some = m[1] + '.clone()', True
    return f if some else None


GIVEN_UP = 'given up'  # by the checker, only in `build`


def given(kova, package, funcs, mode, flags):
    """What the test of each function prints with one checker; `None` where the program isn't built, `GIVEN_UP` where the checker
    can't check it. A simulated world takes the order of its tasks from the test's name, so that stays the same in every package."""
    number = {id(f): i for i, f in enumerate(funcs)}
    named = lambda f, name: [l.replace(f'test "{name}"', f'test "run{number[id(f)]}"') for l in printed(f, name)]
    out, todo = [None] * len(funcs), [[i for i, f in enumerate(funcs) if f is not None]]
    env = dict(os.environ, KOVA_CACHE='0', LC_ALL='C')
    if mode:
        env.update(KOVA_CHECKER=mode)
    while todo:
        some = todo.pop()
        if not some:
            continue
        write(package, [funcs[i] for i in some], named)
        try:
            if '--release' in flags:  # refuses a file that isn't formatted; a check formats it
                subprocess.run([kova, 'check', '.'], cwd=package, env=env, stdout=-1, stderr=-1, timeout=240)
            ran = subprocess.run([kova, 'test', *flags, '--no-cache', '.'], cwd=package, stdout=-1, stderr=-1, timeout=240, text=True, errors='replace', env=env)
            text = ran.stdout + ran.stderr
        except subprocess.TimeoutExpired:
            text = ''
        if re.search(r'(?m)^\d+ tests?: ', text):
            for b in re.finditer(r'(?m)^FAIL  .*"run(\d+)"\n((?:      .*\n?)*)', text):
                out[int(b[1])] = re.sub(r' at src/.*|(?m:^ *seed: .*\n)', '', b[2])  # neither the line nor the seed of the run
            continue
        limits = {int(n) for n in re.findall(r'error\[not-supported\]: (?:test )?[`"]walk(\d+)', text)}
        for m in re.finditer(r'(?m)^(src/m\d+\.test\.kova):(\d+):\d+: error\[cannot-check\]', text):
            above = re.findall(r'\bwalk(\d+)', '\n'.join((package / m[1]).read_text().split('\n')[:int(m[2])]))
            limits.add(int(above[-1]))
            out[some[int(above[-1])]] = GIVEN_UP
        if limits:
            todo.append([i for n, i in enumerate(some) if n not in limits])
        elif len(some) > 1:
            todo += [some[len(some) // 2:], some[:len(some) // 2]]
    return out


def value_batch(job):
    """What functions of one batch print under both checkers, and with copies for their views."""
    kova, number, size, only, flags, single = job
    r = Random(number * 0x9e3779b1 + 7)
    count, out, seen, covered = collections.Counter(), [], {}, collections.Counter()
    while len(seen) < size:
        f = bounded(state_gen.tidy(state_gen.Gen(r, only=only).function()))
        if f.kind == 'fn' and f.result == 'n' and not any(state_gen.letter(p) in ('gd', 'ch') for p, m in f.params if m == 'mut'):
            seen.setdefault(key_of(f), f)
    funcs = list(seen.values())
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    look = compare_two if single else compare
    where = (kova, kova) if single else (kova,)
    try:
        for _ in range(9):
            got = look(*where, scratch / 'p', funcs)
            keep = []
            for i, f in enumerate(funcs):
                if (bad := got.codes.get(i)) and (nodes := {id(node) for _, node in bad if node not in (None, 'test')}):
                    keep.append(shrunk(f, nodes))
                elif got.warned.get(i):
                    keep.append(quiet(f, got.warned[i], r))
                elif not bad:
                    keep.append(f)
            done, funcs = funcs, keep
        fine = [f for i, f in enumerate(done) if got.verdict.get(i) == 'accept' and not got.codes.get(i) and not got.warned.get(i)]
        funcs = fine
        chosen = {id(f) for f in funcs}
        count['functions'], count['accepted'] = size, len(fine)
        count['lowered differently'] = len({i for i, kind, detail, _ in got.finds if kind == 'output' and i is not None and id(done[i]) in chosen})
        mode = None if single else 'cut'  # `new` builds what it can't check with the older engine
        new = given(kova, scratch / 'p', funcs, mode, flags)
        old = new if single else given(kova, scratch / 'p', funcs, 'old', flags)
        copy = given(kova, scratch / 'p', [copied(f) for f in funcs], mode, flags)
        for f, a, b, c in zip(fine, old, new, copy):
            if b == GIVEN_UP:
                count['given up in `build`'] += 1
                continue
            c = None if c == GIVEN_UP else c
            count['printed a value' if 'got ' in (b or '') else 'left by a panic' if b else 'not built'] += 1
            count['with a copy to compare'] += bool(b and c)
            if b:
                constructs.cover(covered, 'valid', text_of(f, 'walk', test=False))
            count['old not built'] += a is None and b is not None
            if not b or a in (None, b) and c in (None, b):
                if b is None and a:
                    kind = 'NEW NOT BUILT'
                else:
                    continue
            elif c is None:
                kind = 'DIFFERENT, no copy to judge'
            elif b == c:
                kind = 'old wrong'
            else:
                kind = 'DIFFERS FROM THE COPY' if single else 'NEW WRONG' if a == c else 'BOTH DIFFER FROM THE COPY'
            count[kind] += 1
            out.append(dict(kind=kind, old=a, new=b, copy=c, tree=f.packed(), program='\n'.join([l for l, _ in f.lines('walk0')] + [''] + printed(f, 'walk0'))))
    finally:
        shutil.rmtree(scratch)
    return number, count, out, covered


NAMED = re.compile(rf'let (\w+): (mut )?(?!mut |\?mut |\[\]|fn\(|Tracked|guard::|std::|\??u64|usize)(\??\w[^=]*) = (?:mut )?({PLACE})')
# What a copy may say because of its form, not because of what is allowed: its place has another type than the name, a test
# of an item proves nothing for a later one, `nu5 != nu3` becomes `nu3 != nu3`, or the name was all a `hold` had in its block.
FORM = {'type-mismatch', 'not-optional', 'never-null', 'optional-value', 'type-arguments', 'not-a-path', 'nan-test', 'hold-empty'}


def lends_a_field(name, nodes):
    """Whether a field of a struct literal is given `name`, or a field of it. With a read-only name the struct is then a view, but
    the place itself would be given away: the one thing a name changes (`view_structs`)."""
    use = re.compile(rf'(?<![\w.])[A-Z]\w*\{{ (?:[^{{}}]*, )?\w+: {name}(?:\.[a-z]\w*)*(?:, | \}})')
    return any(use.search(n.text) or lends_a_field(name, n.kids or []) or lends_a_field(name, n.other or []) for n in nodes)


def nameless(func):
    """`func` with the place itself wherever it uses a `let` name for one, or None if there is no such name. A read-only name that
    lends a field to a struct stays."""
    f, some = func.copy(), False
    written = {p for p, mode in func.params if mode == 'mut'}  # an assignment through one keeps its `.*`
    written |= {m[1] for kids, _ in state_gen.blocks(func) for n in kids if (m := re.match(r'for (?:\w+, )?(\w+) in mut ', n.text))}

    def put(nodes, name, place):
        for n in nodes:
            n.text = re.sub(rf'\b{name}\b(\.\*)?', lambda m: place + (m[1] or '') * (place in written), n.text)
            put(n.kids or [], name, place)
            put(n.other or [], name, place)
    for kids, _ in state_gen.blocks(f):
        for n in list(kids):
            if m := NAMED.fullmatch(n.text):
                at = next(i for i, k in enumerate(kids) if k is n)
                if not m[2] and lends_a_field(m[1], kids[at + 1:]):
                    continue
                put(kids[at + 1:], m[1], m[4])
                del kids[at]
                some = True
    return f if some else None


def view_structs():
    """(what, whether it is valid, function): what a struct whose field is given a read-only `let` view may do. It is a view too."""
    N = state_gen.Node
    forms = {'a view of an item': ('let s2: String = g1.kids[0].name', 's2', 'g1.kids[0].name'),
             'a field of a view': ('let g2: Nest = g1', 'g2.duo.b', 'g1.duo.b')}
    out = []
    for form, (let, field, place) in forms.items():
        make, struct = N('var g1: Nest = mk_g(n)'), f'Duo{{ a: {field}, b: {field} }}'
        start = [make, N(let), N(f'let d3: Duo = {struct}')]
        inner = [make, N(let), N(f'd3 = {struct}')]
        for what, valid, result, body in (
                ('read', True, 'n', [*start, N('return rd_s(d3.a)')]),
                ('its owner changes while it is in use', False, 'n', [*start, N(f'redo(mut {place})'), N('return rd_s(d3.a)')]),
                ('returned as an owner', False, 'd', [*start, N('return d3')]),
                ('given away', False, 'n', [*start, N('return take(own d3)')]),
                ('pushed to a list', False, 'n', [make, N(let), N('var l4: List<Duo> = List<Duo>.new()'), N(f'l4->push({struct})'), N('return n')]),
                ('outlives its owner', False, 'n', [N('let d3: Duo'), N('if n > 2 {', inner, [N('d3 = Duo{ a: "a", b: "b" }')]), N('return rd_s(d3.a)')])):
            out.append((f'{form}: {what}', valid, state_gen.Func([], result, body).copy()))  # no two share a node
    item = [N('var g1: Nest = mk_g(n)'), N('let g2: Nest = g1'), N('let d3: Duo = Duo{ a: g2.kids[0].name, b: "b" }'), N('return rd_s(d3.a)')]
    return out + [('an item through a view', False, state_gen.Func([], 'n', item))]


def check_view_structs(kova, package):
    """Print each of `view_structs` that has the wrong verdict; whether there is any. A decline is only counted."""
    some = view_structs()
    got = (compare_two(*kova, package, [f for *_, f in some]) if isinstance(kova, tuple) else compare(kova, package, [f for *_, f in some]))
    wrong = [i for i, (_, valid, _) in enumerate(some) if got.verdict.get(i) not in ('accept' if valid else 'refuse', 'decline')]
    for i in wrong:
        print(f'##### a struct of views, {some[i][0]}: {got.verdict.get(i)}\n{text_of(some[i][2], "walk0", test=False)}', flush=True)
    print(f'structs of views: {len(some)} programs, {len(wrong)} wrong, {sum(v == "decline" for v in got.verdict.values())} undecided')
    return bool(wrong)


def named(kova, package, funcs):
    """The functions accepted with `let` names for places and refused with the places themselves: (index, codes, copy)."""
    pairs = [(i, g) for i, f in enumerate(funcs) if (g := nameless(f))]
    if not pairs:
        return [], 0
    look = compare_two if isinstance(kova, tuple) else compare
    args = (*kova, package) if isinstance(kova, tuple) else (kova, package)
    n = len(pairs)
    got = look(*args, [funcs[i] for i, _ in pairs] + [g for _, g in pairs])
    out, both = [], 0
    for k, (i, g) in enumerate(pairs):
        # A name also holds a borrow, so the program with names may be refused where the other is not.
        if got.verdict.get(k) != 'accept':
            continue
        both += 1
        codes = {c for c, _ in got.codes.get(n + k, ())}
        if got.verdict.get(n + k) == 'refuse' and not (codes and codes <= FORM):
            out.append((i, ','.join(sorted(codes)), g))
    return out, both


def name_batch(job):
    """Accepted functions of one batch against their copies without `let` names; each find reduced."""
    kova, number, size, only = job
    r = Random(number * 0x9e3779b1 + 7)
    funcs = {}
    while len(funcs) < size:
        f = state_gen.tidy(state_gen.Gen(r, only=only).function())
        funcs.setdefault(key_of(f), f)
    funcs = list(funcs.values())
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    out, count, covered = [], collections.Counter(functions=size), collections.Counter()
    try:
        for _ in range(5):
            got = (compare_two(*kova, scratch / 'p', funcs) if isinstance(kova, tuple) else compare(kova, scratch / 'p', funcs))
            keep = []
            for i, f in enumerate(funcs):
                bad = got.codes.get(i)
                nodes = {id(node) for _, node in bad or () if node not in (None, 'test')}
                if nodes or not bad:
                    keep.append(shrunk(f, nodes) if nodes else f)
            funcs = keep
        finds, count['compared'] = named(kova, scratch / 'p', funcs)
        for f in funcs:
            constructs.cover(covered, 'valid', text_of(f, 'walk', test=False))
        done = set()
        for i, codes, g in finds:
            count['finds'] += 1
            if codes in done:
                continue
            done.add(codes)
            f = funcs[i]
            for n in [n for k, _ in state_gen.blocks(f) for n in k]:
                n.pinned = False
            for _ in range(60):
                steps = sorted({key_of(c): c for c in smaller(f) if size_of(c) < size_of(f) or c.params != f.params}.values(), key=size_of)
                for j in range(0, len(steps), 40):
                    if hits := [h for h in named(kova, scratch / 'p', steps[j:j + 40])[0] if h[1] == codes]:
                        f, g = steps[j + hits[0][0]], hits[0][2]
                        break
                else:
                    break
            out.append(dict(codes=codes, program=text_of(f, 'walk0'), without=text_of(g, 'walk0', test=False), tree=f.packed()))
    finally:
        shutil.rmtree(scratch)
    return number, count, out, covered


def names(args):
    only = tuple(w for w in args.only.split(',') if w)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    kova = (args.kova, args.kova) if args.single else args.kova
    with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
        wrong = check_view_structs(kova, Path(scratch) / 'p')
    total, seen, covered = collections.Counter(), set(), collections.Counter()
    jobs = [(kova, args.seed + i, args.size, only if i % 2 else ()) for i in range(-(-args.count // args.size))]
    with cf.ProcessPoolExecutor(args.jobs) as pool, (out / 'names.jsonl').open('a') as kept:
        for number, count, finds, some in pool.map(name_batch, jobs):
            total.update(count)
            covered.update(some)
            for f in finds:
                kept.write(json.dumps(dict(f, batch=number)) + '\n')
                if f['codes'] not in seen:
                    seen.add(f['codes'])
                    print(f'##### accepted with the name, refused without: {f["codes"]}, batch {number}\n{f["program"]}\nwithout:\n{f["without"]}', flush=True)
            kept.flush()
        print(f'{dict(total)}, generator {STAMP}')
    constructs.report(covered, out, sides=('valid',))
    return 1 if wrong or total['finds'] or not total['compared'] else 0


def values(args):
    only = tuple(w for w in args.only.split(',') if w)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    total, covered = collections.Counter(), collections.Counter()
    start, i, going = time.monotonic(), 0, collections.deque()
    with cf.ProcessPoolExecutor(args.jobs) as pool, (out / 'values.jsonl').open('a') as kept:
        while True:
            while len(going) < args.jobs + 1 and (time.monotonic() - start < 60 * args.minutes if args.minutes else i * args.size < args.count):
                # Every other batch is the usual mix.
                going.append(pool.submit(value_batch, (args.kova, args.seed + i, args.size, only if (args.seed + i) % 2 else (), args.flags.split(), args.single)))
                i += 1
            if not going:
                break
            number, count, finds, some = going.popleft().result()
            total.update(count)
            covered.update(some)
            for f in finds:
                kept.write(json.dumps(f) + '\n')
                if f['kind'][0].isupper():
                    print(f'##### {f["kind"]}, batch {number}\nold: {f["old"]}\nnew: {f["new"]}\nwith copies: {f["copy"]}\n{f["program"]}', flush=True)
            kept.flush()
            print(f'batch {number}: {dict(total)}', flush=True)
    print(f'seeds {args.seed}..{args.seed + i - 1}, generator {STAMP}')
    constructs.report(covered, out, sides=('valid',))
    return 1 if any(k[0].isupper() for k in total) or not total['printed a value'] else 0


FAULTS = ('sanitizer', 'failed', 'build', 'stuck')


def also_old(kova, find, threads):
    """What the older engine does with a program that goes wrong with the new one: `both`, or `new only` with the older one's answer."""
    _, count, finds = execute((kova, 0, [find['tree']], 'old', threads))
    kinds = {f['kind'] for f in finds}
    if find['kind'] in kinds:
        return 'both'
    refused = next((m[1] for f in finds if f['kind'] == 'build' and (m := re.search(r'error\[([\w-]+)\]', f['text']))), None)
    return f'new only, the older engine {"refuses it: " + refused if refused else "has another fault: " + ", ".join(sorted(kinds)) if kinds else "runs it right"}'


def controls(args):
    """Whether the run sees a fault: a race of two tasks, or a leak and a use after free. They go the whole way of the others."""
    global KIT
    N = state_gen.Node
    write, look, more = 'spawn poke(at)', 't += spawn k1.seen()', 't += spawn rd_u(n)'
    races = {'a write, then a read': [write, look], 'a read, then a write': [look, write], 'two writes': [write, write], 'after three other tasks': [more, more, more, write, look],
             'a write in a lock': ['spawn poke_locked(b1, at)', look], 'each in a lock, of two mutexes': ['spawn poke_locked(b1, at)', 't += spawn k1.seen_locked(b2)']}
    if args.threads:
        some = {f'a race, {what}': ([N('var k1: Held = Held{ n: 1, more: List<u64>.new() }'), N('let at: u64 = address(mut k1.n)'), N('var t: u64 = 0'),
                                     *(N(f'let b{i}: std::Mutex<?String> = std::Mutex<?String>.new(mk_q(n))') for i in (1, 2) if f'b{i}' in ''.join(tasks)),
                                     N('taskgroup (cpu) {', [N(task) for task in tasks]), N('return t')], 'data race') for what, tasks in races.items()}
    else:
        some = {'a use after free': ([N('return freed(n)')], 'heap-use-after-free'), 'a leak': ([N('return leaked(n)')], 'detected memory leaks')}
    if sys.platform == 'darwin' and some.pop('a leak', None):
        print('control: a leak: LEFT OUT, macOS has no leak check')
    kit, blind = KIT, []
    KIT = {**kit, 'faults.kova': (HERE / 'state_kit/faults.kova').read_text(), '../c.h': (HERE / 'state_kit/faults.h').read_text()}
    try:
        for what, (body, report) in some.items():
            f = state_gen.Func([], 'n', body, 'fn', args.threads)
            _, count, finds = execute((args.kova, 0, [f.packed()], args.checker, args.threads))
            seen = sum(x['kind'] == 'sanitizer' and report in x['text'] for x in finds)
            print(f'control: {what}: {"seen" if seen else "NOT SEEN"}, in {seen} of {count["ran"]} tests', flush=True)
            if not seen:
                blind.append(what)
                print('\n'.join(x['text'][-1500:] for x in finds))
    finally:
        KIT = kit
    return blind


def shared(func):
    """Whether two tasks of one group are given the same value or parts of one, and whether one of them writes there."""
    name, own = r'\b[a-z]{1,2}\d+\b', {}
    for kids, _ in state_gen.blocks(func):
        for n in kids:
            if m := re.match(rf'(?:let|var) ({name}):[^=]*= (?:mut )?({name})', n.text):
                own.setdefault(m[1], own.get(m[2], m[2]))
    root = lambda x: own.get(x, x)

    def tasks(nodes, times):
        for n in nodes:
            for left, call in re.findall(r'^(.*?)\bspawn (.*)', n.text):
                values = {root(x) for x in re.findall(name, call) if state_gen.letter(x) not in ('u', 'i', 'n', 'nu')}
                writes = {root(x) for x in re.findall(rf'\bmut ({name})', call) + re.findall(rf'^({name})\S* = $', left)}
                yield from [(values | writes, writes)] * times
            if not n.text.startswith('taskgroup'):
                yield from tasks([*(n.kids or ()), *(n.other or ())], 2 if n.text.startswith('for') else times)
    both = written = False
    for kids, _ in state_gen.blocks(func):
        for n in kids:
            if n.text.startswith('taskgroup'):
                some = list(tasks(n.kids or [], 1))
                for i, (a, wa) in enumerate(some):
                    for b, wb in some[:i]:
                        both |= bool(a & b)
                        written |= bool(a & wb or b & wa)
    return both, written


def sanitize(args):
    if blind := controls(args):
        print(f'##### THIS RUN PROVES NOTHING: it does not see {" or ".join(blind)}')
        return 1
    trees = [json.loads(l) for l in open(Path(args.out) / 'valid.jsonl')]
    if args.threads:
        groups = [t for t in trees if 'taskgroup (cpu)' in json.dumps(t)]
        trees = [t for t in groups if shared(state_gen.Func.unpacked(t))[0]]
        print(f'{len(groups)} functions with a group of tasks; {len(trees)} where two tasks have parts of one value: only these run')
    trees = trees[:args.most or None]
    jobs = [(args.kova, i // args.size, trees[i:i + args.size], args.checker, args.threads) for i in range(0, len(trees), args.size)]
    total, covered = collections.Counter(), collections.Counter()
    for tree in trees:
        constructs.cover(covered, 'valid', text_of(state_gen.Func.unpacked(tree), 'walk', test=False))
    with cf.ProcessPoolExecutor(args.jobs) as pool, (Path(args.out) / 'ran.jsonl').open('a') as out:
        for number, count, finds in pool.map(execute, jobs):
            total.update(count)
            for f in finds:
                if f['kind'] in FAULTS:
                    f['old'] = also_old(args.kova, f, args.threads)
                    print(f'##### {f["kind"]}, {f["old"]}\n{f["text"][:1500]}\n{f["program"]}', flush=True)
                total[f['kind']] += 1
                total[f'{f["kind"]}, {f.get("old", "").split(",")[0]}'] += f['kind'] in FAULTS
                out.write(json.dumps(f) + '\n')
            out.flush()
            print(f'pack {number}: {dict(+total)}', flush=True)
    constructs.report(covered, Path(args.out), sides=('valid',))
    return 1 if any(total[f'{k}, new only'] for k in FAULTS) or not total['ran'] else 0


def main():
    no_core_dumps()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='what', required=True)
    q = sub.add_parser('run')
    q.add_argument('--kova', required=True)
    q.add_argument('--against', metavar='KOVA', help='compare with the reports of this compiler, not with the old engine in --kova')
    q.add_argument('--out', required=True)
    q.add_argument('--seed', type=int, default=0)
    q.add_argument('--count', type=int, default=20000, help='programs')
    q.add_argument('--only', default='', help='constructs to write more of: ' + ', '.join(state_gen.CONSTRUCTS))
    q.add_argument('--known', help='known causes, not to report again')
    q.add_argument('--size', type=int, default=300)
    q.add_argument('--repair', type=int, default=4)
    q.add_argument('--change', type=int, default=6)
    q.add_argument('--keep', type=int, default=0, help='valid functions of each batch to save in valid.jsonl')
    q.add_argument('--pick', action='store_true', help='only save them, for `sanitize`: reduce no find')
    q.add_argument('-j', '--jobs', type=int, default=3)
    q.set_defaults(act=run)
    q = sub.add_parser('reduce')
    q.add_argument('--kova', required=True)
    q.add_argument('--against', metavar='KOVA', help='compare with the reports of this compiler, not with the old engine in --kova')
    q.add_argument('--out', required=True)
    q.add_argument('--only', default='', help='signatures to reduce')
    q.add_argument('--each', type=int, default=2, help='programs to reduce for each kind of find')
    q.add_argument('-j', '--jobs', type=int, default=3)
    q.set_defaults(act=reduce)
    q = sub.add_parser('sanitize')
    q.add_argument('--kova', required=True)
    q.add_argument('--out', required=True)
    q.add_argument('--size', type=int, default=100)
    q.add_argument('--most', type=int, default=0)
    q.add_argument('--checker', default='cut')
    q.add_argument('--threads', action='store_true', help='only functions where two tasks have parts of one value, on real threads, with --sanitize=thread')
    q.add_argument('-j', '--jobs', type=int, default=3)
    q.set_defaults(act=sanitize)
    q = sub.add_parser('names')
    q.add_argument('--kova', required=True)
    q.add_argument('--out', required=True)
    q.add_argument('--seed', type=int, default=0)
    q.add_argument('--count', type=int, default=20000, help='functions')
    q.add_argument('--only', default='view,mut-view,view-write,call,container', help='constructs to write more of in every other batch')
    q.add_argument('--single', action='store_true', help='--kova has one engine')
    q.add_argument('--size', type=int, default=100)
    q.add_argument('-j', '--jobs', type=int, default=3)
    q.set_defaults(act=names)
    q = sub.add_parser('values')
    q.add_argument('--kova', required=True)
    q.add_argument('--out', required=True)
    q.add_argument('--seed', type=int, default=0)
    q.add_argument('--count', type=int, default=2000, help='functions')
    q.add_argument('--minutes', type=float, default=0, help='start no batch after so many minutes, instead of --count')
    q.add_argument('--only', default='view-write,view-beside', help='constructs to write more of in every other batch')
    q.add_argument('--single', action='store_true', help='--kova has one engine: compare each program only with its copy that has `.clone()` for the views')
    q.add_argument('--size', type=int, default=100)
    q.add_argument('--flags', default='--release', help='for `kova test`')
    q.add_argument('-j', '--jobs', type=int, default=3)
    q.set_defaults(act=values)
    args = p.parse_args()
    args.kova = str(Path(args.kova).resolve(strict=True))
    check_kit(args.kova, None if getattr(args, 'single', False) or getattr(args, 'against', None) else 'old')
    if getattr(args, 'against', None):
        args.kova = args.kova, str(Path(args.against).resolve(strict=True))
    sys.exit(args.act(args))


if __name__ == '__main__':
    main()

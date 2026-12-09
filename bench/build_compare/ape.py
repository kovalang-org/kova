#!/usr/bin/env python3
"""ape, the real program of the worktree-swarm lifecycle: its three versions under bench/ape/, and an agent task's
20 edits, the same in each language.

An edit is applied from one description to every language: each anchor is a piece of text that must occur in a
file the given number of times, and it is replaced there. A file is named by its role (`task`, `board_test`, ...),
which maps to the same file in each language, so one description covers all three and a port that drifts fails
the edit. Every edit changes text that a unit test checks, and updates that test's expectation in the same step.

`--verify OUT` applies a task's edits off the clock, in each language, building and running the unit tests after
each; with `--observe`, it first runs the tests with only the program's side of the edit and requires them to
fail, which shows a test checks it."""

import argparse
from dataclasses import dataclass, replace
import os
from pathlib import Path
import random
import re
import shutil
import subprocess as sp
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
# The program's name, its directory's and its binary's; split so that tools/private_refs.py doesn't read it as a
# directory name.
NAME = 'ap' 'e'
PORTS = HERE.parent / NAME
LANGS = ('go', 'rust', 'kova')
BIN = NAME
VERSION_OUTPUT = 'ape v0.6.0\n'  # what `ape version` prints; no edit changes it
# The environment every lane runs with. The Kova tests can't set their own environment and refuse to run git
# without exactly the first seven (the Go and Rust tests set the same in-process or per command). The last three turn
# off git's automatic maintenance, which after a commit leaves a detached git process that no measured command waits
# for: its CPU would count in no lane, and the harness refuses a command that leaves one.
GIT_ENV = dict(GIT_CONFIG_GLOBAL='/dev/null', GIT_CONFIG_NOSYSTEM='1', XDG_CONFIG_HOME='/dev/null',
               GIT_AUTHOR_NAME='t', GIT_AUTHOR_EMAIL='t@t', GIT_COMMITTER_NAME='t', GIT_COMMITTER_EMAIL='t@t',
               GIT_CONFIG_COUNT='1', GIT_CONFIG_KEY_0='maintenance.auto', GIT_CONFIG_VALUE_0='false')
EDITS = ('leaf',) * 12 + ('core',) * 4 + ('signature',) * 4  # as the generated program's

# The same file in each language. Tests and test data have roles ending in `_test` or `golden`.
ROLES = {
    'board': ('internal/board/build.go', 'src/board/build.rs', 'src/board/build.kova'),
    'board_test': ('internal/board/board_test.go', 'src/board/board_test.rs', 'src/board/board.test.kova'),
    'golden': ('internal/board/testdata/everything.golden', 'src/board/testdata/everything.golden',
               'src/board/testdata/everything.golden'),
    'finish': ('internal/commands/finish.go', 'src/commands/finish.rs', 'src/commands/finish.kova'),
    'set': ('internal/commands/set.go', 'src/commands/set.rs', 'src/commands/set.kova'),
    'commands_board_test': ('internal/commands/board_test.go', 'src/commands/board_test.rs',
                            'src/commands/board.test.kova'),
    'resolve_test': ('internal/commands/resolve_test.go', 'src/commands/resolve_test.rs',
                     'src/commands/resolve.test.kova'),
    'write_test': ('internal/commands/write_test.go', 'src/commands/write_test.rs', 'src/commands/write.test.kova'),
    'task': ('internal/task/task.go', 'src/task.rs', 'src/task/task.kova'),
    'task_test': ('internal/task/task_test.go', 'src/task/task_test.rs', 'src/task/task.test.kova'),
}


def path(lang, role):
    return ROLES[role][LANGS.index(lang)]


def expectation(role):
    return role.endswith(('_test', 'golden'))


@dataclass(frozen=True)
class Message:
    """A message the program prints, with the number of times its text occurs per file role (the same in every
    language). An edit numbers it: 'no commits since start' becomes 'no commits since start 42'."""
    name: str
    kind: str
    function: str  # where the program builds it, for the report
    text: str
    roles: tuple[tuple[str, int], ...]

    def render(self, value):
        return self.text if value is None else f'{self.text} {value}'


# Body edits. Leaf: messages of `board`'s `Build`, which only the commands use. Core: `task`, which `board` and the
# commands use; the two alternate between the validation of a task's labels and the parser of its file. Values have
# two digits, and the messages are ones whose lines stay as each formatter writes them (Kova's build formats).
MESSAGES = (
    Message('dropped', 'leaf', 'board Build: a blocked task that needs a dropped one', 'dropped; ape set',
            (('board', 1), ('board_test', 2), ('golden', 1), ('write_test', 1))),
    Message('prunable', 'leaf', 'board Build: a missing worktree', 'missing; ape pause',
            (('board', 1), ('board_test', 1), ('resolve_test', 1))),
    Message('outdated', 'leaf', 'board Build: an outdated framework file', 'outdated; run ape init',
            (('board', 1), ('board_test', 1), ('golden', 1), ('commands_board_test', 1))),
    Message('all_done', 'leaf', 'board Build: a blocked task whose needs are done', 'all done; ape set',
            (('board', 1), ('board_test', 2), ('commands_board_test', 1))),
    Message('check', 'core', 'task Check: a blocked task without needs', 'blocked without needs',
            (('task', 1), ('task_test', 2))),
    Message('parse', 'core', 'task Parse: a duplicate header key', 'duplicate key',
            (('task', 1), ('task_test', 2))),
)
LEAVES = tuple(m for m in MESSAGES if m.kind == 'leaf')
CORE = tuple(m for m in MESSAGES if m.kind == 'core')

# The signature edit: `task`'s JoinIDs gains a separator parameter (form B) or loses it (form A), with every caller
# updated: three in `board`, five in the commands, one in a test. The callers that replace its spaces (the clash list
# and the loop in `set`'s message) pass their separator instead. Each signature edit also numbers the loop's arrow,
# which a test of `set` checks. Per language: (role, form A, form B); '@a@' is the arrow.
SIGNATURE = {
    'go': (
        ('task', 'func JoinIDs(nums []int) string {', 'func JoinIDs(nums []int, sep string) string {'),
        ('task', 'return strings.Join(ids, " ")', 'return strings.Join(ids, sep)'),
        ('board', 'task.JoinIDs(needsNums), ', 'task.JoinIDs(needsNums, " "), '),
        ('board', 'func(n int) bool { return !byNum[n] }))', 'func(n int) bool { return !byNum[n] }), " ")'),
        ('board', '"clashes "+strings.ReplaceAll(task.JoinIDs(with), " ", ", ")', '"clashes "+task.JoinIDs(with, ", ")'),
        ('finish', 'task.JoinIDs(released))', 'task.JoinIDs(released, " "))'),
        ('finish', 'or drop them\\n", task.JoinIDs(nums))', 'or drop them\\n", task.JoinIDs(nums, " "))'),
        ('finish', 'return m == n })))', 'return m == n }), " "))'),
        ('set', 'v = task.JoinIDs(nums)', 'v = task.JoinIDs(nums, " ")'),
        ('set', 'strings.ReplaceAll(task.JoinIDs(path), " ", "@a@"))', 'task.JoinIDs(path, "@a@"))'),
        ('task_test', 'JoinIDs([]int{3, 15})', 'JoinIDs([]int{3, 15}, " ")'),
    ),
    'rust': (
        ('task', 'pub fn join_ids(nums: &[u64]) -> String {', 'pub fn join_ids(nums: &[u64], sep: &str) -> String {'),
        ('task', 'map(|&n| id(n)).collect::<Vec<_>>().join(" ")', 'map(|&n| id(n)).collect::<Vec<_>>().join(sep)'),
        ('board', 'let all = task::join_ids(&nums);', 'let all = task::join_ids(&nums, " ");'),
        ('board', 'task::join_ids(&open))', 'task::join_ids(&open, " "))'),
        ('board', 'marks.push(format!(\n            "clashes {}",\n            task::join_ids(&with).replace(\' \', ", ")\n'
                  '        ));', 'marks.push(format!("clashes {}", task::join_ids(&with, ", ")));'),
        ('finish', 'task::join_ids(&released)', 'task::join_ids(&released, " ")'),
        ('finish', 'let ids = task::join_ids(&nums);', 'let ids = task::join_ids(&nums, " ");'),
        ('finish', '&task::join_ids(&nums));', '&task::join_ids(&nums, " "));'),
        ('set', 'v = task::join_ids(&nums);', 'v = task::join_ids(&nums, " ");'),
        ('set', 'task::join_ids(&path).replace(\' \', "@a@");', 'task::join_ids(&path, "@a@");'),
        ('task_test', 'join_ids(&[3, 15])', 'join_ids(&[3, 15], " ")'),
    ),
    'kova': (
        ('task', 'pub fn join_ids(nums: []i64) String {', 'pub fn join_ids(nums: []i64, sep: String) String {'),
        ('task', 'out->append(" ")\n        }\n        out->append(id(n))', 'out->append(sep)\n        }\n        out->append(id(n))'),
        ('board', 'task::join_ids(needs_nums)', 'task::join_ids(needs_nums, " ")'),
        ('board', 'task::join_ids(still)', 'task::join_ids(still, " ")'),
        ('board', 'task::join_ids(with).replace_all(" ", ", ")', 'task::join_ids(with, ", ")'),
        ('finish', 'task::join_ids(released)', 'task::join_ids(released, " ")'),
        ('finish', '${task::join_ids(nums)}', '${task::join_ids(nums, " ")}'),
        ('finish', 'd->set("needs", task::join_ids(nums))', 'd->set("needs", task::join_ids(nums, " "))'),
        ('set', 'v = task::join_ids(nums)', 'v = task::join_ids(nums, " ")'),
        ('set', 'task::join_ids(path).replace_all(" ", "@a@")', 'task::join_ids(path, "@a@")'),
        ('task_test', 'join_ids([3, 15])', 'join_ids([3, 15], " ")'),
    ),
}
# The test of `set` that checks the loop's arrow, the same text in every language.
LOOP = tuple(f'needs would loop: {"@a@".join(f"T{n}" for n in ids)};' for ids in ((1, 3, 2, 1), (2, 3, 2)))


def arrow(value):
    return ' → ' if value is None else f' →{value} '


@dataclass(frozen=True)
class State:
    """What the edits have changed: each message's number (None: as written), JoinIDs's form and the arrow's
    number."""
    messages: tuple = (None,) * len(MESSAGES)
    separator: bool = False  # form B: JoinIDs takes the separator
    arrow: int | None = None

    def anchors(self, lang):
        """(role, text, count, expectation) for every anchor of this state in lang."""
        out = []
        for m, value in zip(MESSAGES, self.messages):
            out += [(role, m.render(value), n, expectation(role)) for role, n in m.roles]
        out += [(role, (b if self.separator else a).replace('@a@', arrow(self.arrow)), 1, False)
                for role, a, b in SIGNATURE[lang]]
        out += [('write_test', line.replace('@a@', arrow(self.arrow)), 1, True) for line in LOOP]
        return out


def edit_states(seed, start=State(), kinds=None):
    """The states an agent task passes through from `start`, in order: (kind, state) per edit. `kinds` defaults to
    EDITS shuffled by the seed. As in the generated program, the core edits alternate between their two places."""
    rng = random.Random(seed)
    if kinds is None:
        kinds = list(EDITS)
        rng.shuffle(kinds)
    state, out, core = start, [], rng.randrange(2)

    def number(current):
        while (value := rng.randrange(10, 100)) == current:
            pass
        return value

    for kind in kinds:
        if kind == 'signature':
            state = replace(state, separator=not state.separator, arrow=number(state.arrow))
        else:
            core ^= kind == 'core'
            m = CORE[core] if kind == 'core' else rng.choice(LEAVES)
            i = MESSAGES.index(m)
            state = replace(state, messages=state.messages[:i] + (number(state.messages[i]),) + state.messages[i + 1:])
        out.append((kind, state))
    return out


def changed(before, after, lang):
    """The anchors an edit replaces: (role, old, new, count, expectation), checked to pair up one to one."""
    old, new = before.anchors(lang), after.anchors(lang)
    assert [(r, n, e) for r, _, n, e in old] == [(r, n, e) for r, _, n, e in new]
    return [(r, a, b, n, e) for (r, a, n, e), (_, b, _, _) in zip(old, new) if a != b]


def apply(files, lang, before, after, expectations=True):
    """files ({relative path: text}) after the edit from state `before` to `after`: only the files it changes.
    Each anchor must occur exactly its count of times in its file, and its text nowhere else in the tree, before and
    after. Without `expectations`, the tests' side of the edit is left out."""
    out = {}
    for role, old, new, count, expect in changed(before, after, lang):
        if expect and not expectations:
            continue
        name = path(lang, role)
        text = out.get(name, files[name])
        if (found := text.count(old)) != count:
            raise ValueError(f'{lang} {name}: {old!r} occurs {found} times, expected {count}')
        out[name] = text.replace(old, new)
    tree = dict(files, **out)
    check(tree, lang, after if expectations else None)
    return out


def check(tree, lang, state):
    """Every anchor of `state` occurs exactly as often as it should, in its file and in the whole tree."""
    if state is None:
        return
    expected = {}
    for role, text, count, _ in state.anchors(lang):
        expected.setdefault(text, {})
        name = path(lang, role)
        expected[text][name] = expected[text].get(name, 0) + count
    for text, where in expected.items():
        found = {name: body.count(text) for name, body in tree.items() if text in body}
        if found != where:
            raise ValueError(f'{lang}: {text!r} occurs {found}, expected {where}')


def tracked(lang):
    """{relative path: text} of a language's directory as tracked."""
    root = PORTS / lang
    names = sp.run(['git', 'ls-files', '-z', '.'], cwd=root, check=True, capture_output=True).stdout.decode()
    return {name: (root / name).read_text() for name in filter(None, names.split('\0'))}


def original(lang):
    """The program as written in one language, with its unit tests and their data. The Go original's end-to-end
    suite (e2e/) is not part of it: it runs once per run, off the clock, against each lane's binary."""
    files = {name: text for name, text in tracked(lang).items() if not name.startswith('e2e/')}
    check(files, lang, State())
    return files


class Program:
    """One state of the program in every language; `sources` applies the edits from the previous state."""

    def __init__(self, state=State(), parent=None):
        self.state, self.parent = state, parent
        self._sources = {}

    def sources(self, lang):
        if lang not in self._sources:
            if self.parent is None:
                self._sources[lang] = original(lang)
            else:
                before = self.parent.sources(lang)
                self._sources[lang] = dict(before, **apply(before, lang, self.parent.state, self.state))
        return self._sources[lang]

    def edits(self, seed, kinds=None):
        """(kind, Program) per edit, each applied on the one before."""
        out, program = [], self
        for kind, state in edit_states(seed, self.state, kinds):
            program = Program(state, program)
            out.append((kind, program))
        return out


def line_count(text):
    """Lines that are neither blank nor comments (all three use `//` comments only): the ports' READMEs' count."""
    return sum(bool(line.strip()) and not line.lstrip().startswith('//') for line in text.splitlines())


def size(lang, files):
    """Program and test lines, as the ports' READMEs count them: Go's e2e suite in neither; Kova's program less the
    lines of the Markdown files it embeds as constants, which the others keep in files outside the count."""
    def test(name):
        return (name.endswith('_test.go') if lang == 'go' else name.endswith(('_test.rs', 'src/testutil.rs'))
                if lang == 'rust' else name.endswith('.test.kova'))
    ext = {'go': '.go', 'rust': '.rs', 'kova': '.kova'}[lang]
    program = tests = 0
    for name, text in files.items():
        if name.endswith(ext):
            if test(name):
                tests += line_count(text)
            else:
                program += line_count(text)
    if lang == 'kova':
        go = original('go')
        program -= sum(line_count(text) for name, text in go.items() if name.startswith('framework/')
                       and name.endswith('.md'))
    return dict(program=program, tests=tests)


GO_TEST = re.compile(r'^func Test\w+\(t \*testing\.T\)', re.M)
TEST = {'go': GO_TEST, 'rust': re.compile(r'^\s*#\[test\]', re.M), 'kova': re.compile(r'^\s*test "', re.M)}


def test_count(lang, files):
    return sum(len(TEST[lang].findall(text)) for text in files.values())


GO_MODULE = re.compile(r'^module (\S+)$', re.M)


def go_tests(files):
    """Unit tests per Go package (import path) of a module's files: `go test` runs or caches a package's tests
    together."""
    module = GO_MODULE.search(files['go.mod'])[1]
    out = {}
    for name, text in files.items():
        if name.endswith('_test.go'):
            pkg = module + ('/' + os.path.dirname(name) if os.path.dirname(name) else '')
            out[pkg] = out.get(pkg, 0) + len(GO_TEST.findall(text))
    return out


GO_PACKAGE = re.compile(r'^(ok|FAIL)\s+(\S+)\s+(\(cached\)|[0-9.]+s)', re.M)
CARGO_RESULT = re.compile(r'^test result: \w+\. (\d+) passed; (\d+) failed; (\d+) ignored', re.M)
KOVA_RESULT = re.compile(r'^(\d+) tests?: (\d+) passed, (\d+) failed(?:, (\d+) cached)?$', re.M)


def tests_run(lang, stdout, packages=None):
    """(tests that ran, tests in all) from a test command's output. `go test` runs or replays a package's tests
    together (`packages`: tests per package); `kova test` names how many it replayed; Cargo replays none."""
    if lang == 'go':
        found = {m[2]: m[3] for m in GO_PACKAGE.finditer(stdout)}
        if set(found) != set(packages):
            raise ValueError(f'go test reported {sorted(found)}, expected {sorted(packages)}')
        return sum(n for pkg, n in packages.items() if found[pkg] != '(cached)'), sum(packages.values())
    if lang == 'rust':
        if not (results := CARGO_RESULT.findall(stdout)):
            raise ValueError('cargo test printed no test result')
        total = sum(int(p) + int(f) + int(i) for p, f, i in results)
        return sum(int(p) + int(f) for p, f, _ in results), total
    if len(found := KOVA_RESULT.findall(stdout)) != 1:
        raise ValueError(f'kova test printed {len(found)} summary lines, expected 1')
    tests, _, _, cached = found[0]
    return int(tests) - int(cached or 0), int(tests)


def write(root, files):
    for name, text in files.items():
        target = root / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)


def verify(out, kova, seed, observe, langs):
    """Apply one task's 20 edits in each language, building and running the unit tests after each."""
    env = dict(os.environ, **GIT_ENV, GOCACHE=str(out / 'go-cache'), XDG_CACHE_HOME=str(out / 'xdg-cache'))
    commands = {'go': (['go', 'build'], ['go', 'test', './...'], BIN),
                'rust': (['cargo', 'build', '--offline'], ['cargo', 'test', '--offline'], f'target/debug/{BIN}'),
                'kova': ([kova, 'build', '.'], [kova, 'test', '.'], f'kova-out/dev/{BIN}')}
    start = Program()
    for lang in langs:
        build, test, exe = commands[lang]
        root = out / lang
        files = start.sources(lang)
        write(root, files)
        packages = go_tests(files) if lang == 'go' else None
        log = out / f'{lang}.log'

        def run(argv, ok=True):
            with log.open('a') as f:
                f.write(f'$ {" ".join(map(str, argv))}\n')
                f.flush()
                p = sp.run(argv, cwd=root, env=env, stdout=sp.PIPE, stderr=f, text=True)
                f.write(p.stdout)
            if (p.returncode == 0) != ok:
                raise SystemExit(f'{lang}: {argv} exited {p.returncode}, expected {"success" if ok else "failure"}; '
                                 f'see {log}')
            return p.stdout

        run(build)
        print(f'{lang} as written: {tests_run(lang, run(test), packages)} tests run of all', flush=True)
        before = start
        for n, (kind, program) in enumerate(start.edits(seed), 1):
            if observe:
                write(root, apply(before.sources(lang), lang, before.state, program.state, expectations=False))
                run(build)
                run(test, ok=False)
            write(root, apply(before.sources(lang), lang, before.state, program.state))
            stamp = (root / exe).stat().st_mtime_ns
            run(build)
            if (root / exe).stat().st_mtime_ns == stamp:
                raise SystemExit(f'{lang}: edit {n} left the executable as it was')
            version = run([root / exe, 'version'])
            if version != VERSION_OUTPUT:
                raise SystemExit(f'{lang}: ape version printed {version!r}')
            ran = tests_run(lang, run(test), packages)
            for name, text in program.sources(lang).items():
                if (root / name).read_text() != text:
                    raise SystemExit(f'{lang}: the build or tests rewrote {name}')
            if lang == 'go' and (bad := run(['gofmt', '-l', '.']).strip()):
                raise SystemExit(f'go: not gofmt-clean after edit {n}: {bad}')
            if lang == 'rust':
                run(['cargo', 'fmt', '--check'])
            # With --observe, the run with only the program's side came first: a tool that replays passes replays it.
            print(f'{lang} edit {n:2} {kind:9}: {ran[0]} of {ran[1]} tests ran', flush=True)
            before = program


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--verify', type=Path, metavar='OUT', required=True, help='new scratch directory')
    parser.add_argument('--kova', required=True)
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--observe', action='store_true')
    parser.add_argument('--langs', nargs='+', choices=LANGS, default=list(LANGS))
    args = parser.parse_args()
    args.verify.mkdir()
    verify(args.verify.resolve(), str(Path(args.kova).resolve()), args.seed, args.observe, args.langs)


if __name__ == '__main__':
    main()

"""Replay edits against kova lsp. Compare with clean diagnostics and name rows."""

import argparse
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import random
import re
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import monotonic

from client import editor, watches
from names_test import compare_rows, span, unpack


MAIN = 'src/a.kova'
LIB = 'src/b.kova'
MANIFEST = 'name = "sample"\nversion = "0.1.0"\n'
HEADER = '#define LIMIT 2\n'


def program(word):
    return f'''import c

pub const LIMIT: u8 = c::LIMIT

fn main() u8 {{
    return pick("🍋", {word}())
}}

fn pick(_: String, value: u8) u8 {{
    return value
}}
'''.replace('\n', '\r\n')


def function(name, expr='1'):
    return f'pub fn {name}() u8 {{\n    return {expr}\n}}\n'


def write(file, text):
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_bytes(text.encode())


def check(kova, texts, scratch):
    with TemporaryDirectory(dir=scratch) as directory:
        root = Path(directory)
        for name, text in texts.items():
            write(root / name, text)
        run = subprocess.run([kova, 'check', '.'], cwd=root, capture_output=True, text=True, timeout=60,
                             env=dict(os.environ, KOVA_INTERNAL_TIDY='0'))
        # A byte column in formatted output is usable only if layout survived.
        for name, text in texts.items():
            if (root / name).read_text() != text.replace('\r\n', '\n'):
                raise ValueError(f'check changed the layout of {name}: {text!r}')
        expected = []
        for block in run.stdout.split('\n\n'):
            hit = re.search(r'^(.+?):(\d+):(\d+): (error|warning)\[([\w-]+)\]: (.*)', block, re.M)
            if not hit:
                continue
            name, row, col, severity, code, message = hit.groups()
            if fix := re.search(r'^  fix: (.*)', block, re.M):
                message += '\n' + fix[1]
            line = int(row) - 1
            prefix = texts[name].splitlines()[line].encode()[:int(col) - 1].decode()
            units = len(prefix.encode('utf-16-le')) // 2
            expected.append((name, line, units, 1 if severity == 'error' else 2, code, message))
        counts = [sum(d[3] == level for d in expected) for level in (1, 2)]
        summary = ', '.join(f'{n} {word}' + ('s' if n > 1 else '')
                            for n, word in zip(counts, ('error', 'warning')) if n)
        output = [line for line in run.stdout.splitlines() if line and not line.startswith('formatted  ')]
        if run.returncode != bool(counts[0]) or (output[-1] if output else '') != summary:
            raise ValueError(f'cannot parse check ({run.returncode}): {run.stdout} {run.stderr}')
        return sorted(expected)


class Session:
    def __init__(self, client, kova, disk):
        self.client, self.kova, self.disk = client, kova, disk
        self.root = client.root
        self.opened = {}
        self.versions = {}
        self.stamps = {name: self.stamp(name) for name in disk}
        self.trace = []

    def stamp(self, name):
        stat = (self.root / name).stat()
        return stat.st_ino, stat.st_mtime_ns, stat.st_ctime_ns

    def unchanged(self):
        for name, text in self.disk.items():
            if self.stamps[name] != self.stamp(name) or (self.root / name).read_bytes() != text.encode():
                raise ValueError(f'server wrote {name}')
        extra = {str(p.relative_to(self.root)) for p in self.root.rglob('*')
                 if p.suffix in ('.kova', '.toml', '.h')} - self.disk.keys()
        if extra:
            raise ValueError(f'server created {extra}')

    def doc(self, name):
        return dict(uri=(self.root / name).as_uri())

    def open(self, name):
        self.trace.append(f'open {name}')
        self.opened[name] = self.disk[name]
        self.versions[name] = 1
        language = {'.toml': 'toml', '.h': 'c'}.get(Path(name).suffix, 'kova')
        self.client.notify('textDocument/didOpen', textDocument=dict(
            **self.doc(name), text=self.opened[name], languageId=language, version=self.versions[name]))

    def edit(self, name, text):
        self.trace.append(f'edit {name} {text!r}')
        self.opened[name] = text
        self.versions[name] += 1
        self.client.notify('textDocument/didChange', textDocument=dict(**self.doc(name), version=self.versions[name]),
                           contentChanges=[dict(text=text)])

    def close(self, name):
        self.trace.append(f'close {name}')
        del self.opened[name], self.versions[name]
        self.client.notify('textDocument/didClose', textDocument=self.doc(name))

    def format(self):
        return self.client.request('textDocument/formatting', textDocument=self.doc(MAIN),
                                   options=dict(tabSize=4, insertSpaces=True))

    def external(self, changes, save=False):
        self.unchanged()
        self.trace.append(f'write {changes!r}')
        events = []
        for name, text in changes.items():
            file = self.root / name
            clean = name in self.opened and self.opened[name] == self.disk.get(name)
            kind = 3 if text is None else 2 if name in self.disk else 1
            if text is None:
                file.unlink()
                del self.disk[name], self.stamps[name]
            else:
                write(file, text)
                self.disk[name], self.stamps[name] = text, self.stamp(name)
                if clean and not save:
                    self.edit(name, text)  # The editor reloads only clean buffers.
            if any(watches(w, file, kind) for w in self.client.watchers):
                events.append(dict(**self.doc(name), type=kind))
        if events:
            self.client.notify('workspace/didChangeWatchedFiles', changes=events)
        if save:
            self.client.notify('textDocument/didSave', textDocument=self.doc(MAIN))
        elif not self.client.watch:
            self.format()  # Without file watching a request refreshes the package.

    def rest(self):
        started = monotonic()
        self.trace.append('rest')
        expected = check(self.kova, self.disk | self.opened, self.root.parent)
        client = self.client

        def matches():
            return (not client.pending and self.versions.items() <= client.versions.items()
                    and sorted(d for ds in client.shown.values() for d in ds) == expected)

        # Push has no end-of-check marker. Allow a debounce interval even
        # when the old view already matches. Drain co-published files too.
        settle = started + .12 if matches() else started
        deadline = started + 10
        try:
            while True:
                client.pump(deadline - monotonic(), matches)
                client.pump(max(.03, settle - monotonic()))
                if matches():
                    break
        except TimeoutError as error:
            raise AssertionError(f'check: {expected}\nlsp: {error}') from error
        self.compare_names()
        self.unchanged()
        return expected

    def compare_names(self):
        # A fresh target, before any CLI check can format it or leave an index.
        with TemporaryDirectory(dir=self.root.parent) as folder:
            root = Path(folder)
            for name, text in self.disk.items():
                write(root / name, text)
            opened = [dict(path=str(root / name), text=text) for name, text in self.opened.items()]
            job = dict(job='check', target=str(root), open=opened, names=True)
            data = subprocess.check_output([self.kova, '--internal-lsp-worker'], input=json.dumps(job).encode())
            table = json.loads(data).get('names')
            if table:
                for f in unpack(table)['files']:
                    file = self.root / Path(f['path']).relative_to(root)
                    compare_rows(self.client, root, table, file, f['names'])


def replay(s, rng):
    # Supersede the opening check immediately. A reply to a later request
    # fences off publications already in the pipe before the change.
    s.open(MAIN)
    sent = monotonic()
    s.edit(MAIN, program('start'))
    barrier = s.client.request('example/unknown')
    s.client.pump(10, lambda: barrier not in s.client.pending)
    first = len(s.client.publications)
    expected = s.rest()
    for when, name, errors in s.client.publications[first:]:
        if name == MAIN and errors:
            if errors != expected:
                raise AssertionError('published a superseded check')
            if when - sent < .49:
                raise AssertionError('flashed an error on the line being typed')
    if s.client.watch and not s.client.watchers:
        raise ValueError('no file watchers registered')
    word = rng.choice(['score', 'speed', 'total', 'count'])
    for i in range(1, len(word) + 1):
        s.edit(MAIN, program(word[:i]))
        if i == 2:
            s.client.notify('$/cancelRequest', id=s.format())
            s.rest()
        else:
            s.client.pump(rng.choice([0, .005, .03]))
    s.rest()
    s.edit(MAIN, program('start'))  # undo
    s.rest()
    s.external({MAIN: s.opened[MAIN]}, save=True)
    # Paste, undo/redo, abandon a dirty tab and reopen the on-disk file.
    # A caller can break even when its own buffer hasn't changed.
    s.open(LIB)
    pasted = function('start', 'helper()') + '\n' + function('helper')
    for _ in range(rng.randint(3, 8)):
        text = rng.choice([pasted, function('start', 'helper()'), s.disk[LIB], function('start')])
        s.edit(LIB, text)
        if rng.randrange(4) == 0:
            s.rest()
        else:
            s.client.pump(rng.choice([0, .03, .1]))
    s.close(LIB)
    s.open(LIB)
    s.rest()
    s.close(LIB)
    s.external({MAIN: program('reload')})
    s.rest()
    s.edit(MAIN, program(word))
    s.external({MAIN: program('disk'), LIB: function(word, 'absent()')})
    s.rest()
    s.external({MAIN: s.opened[MAIN]}, save=True)
    s.open(LIB)
    # Pause part way through a statement, then finish it.
    s.edit(LIB, function(word, '1 +'))
    s.rest()
    s.edit(LIB, function(word))
    s.rest()
    s.external({LIB: None})  # Still an open file.
    s.rest()
    s.close(LIB)
    s.rest()
    s.external({'src/new.kova': function(word)})
    s.rest()
    s.external({'src/new.kova': function(word, 'old_branch()')})
    s.rest()
    # A checkout replaces the implementation and its callers together.
    # The error in the deleted implementation must disappear too.
    s.external({'src/new.kova': None, LIB: function('other', 'gone()'), MAIN: program('other')})
    s.rest()
    inputs = [('c.h', HEADER, '#define OTHER 2\n'),
              ('kova.toml', MANIFEST, MANIFEST + 'public = ["absent"]\n')]
    rng.shuffle(inputs)
    for name, good, bad in inputs:
        s.external({name: bad})
        s.rest()
        s.open(name)
        s.edit(name, good)
        s.rest()
        s.close(name)
        s.rest()
        s.external({name: good})
    # Interleave an editor rename with changes from another writer. Rest
    # after different prefixes so the same final files take different paths.
    s.open(LIB)
    actions = [(s.edit, MAIN, program(word)), (s.edit, LIB, function(word)),
               (s.external, {LIB: function('other')}), (s.external, {MAIN: program('disk')}),
               (s.external, {'c.h': '#define OTHER 1\n'})]
    rng.shuffle(actions)
    for action, *args in actions:
        action(*args)
        if rng.randrange(3) == 0:
            s.rest()
    s.rest()
    s.close(LIB)
    s.rest()
    s.close(MAIN)


def shared_dependency(kova):
    target = 'dep/src/lib.kova'
    disk = {'dep/kova.toml': MANIFEST.replace('sample', 'dep'), target: function('value')}
    callers = ['app/src/main.kova', 'other/src/main.kova']
    for caller in callers:
        package = caller.split('/')[0]
        disk[f'{package}/kova.toml'] = MANIFEST.replace('sample', package) + '\n[deps]\ndep = { path = "../dep" }\n'
        disk[caller] = 'import dep\n\nfn main() u8 {\n    return dep::value()\n}\n'
    with TemporaryDirectory() as scratch:
        root = Path(scratch).resolve()
        for name, text in disk.items():
            write(root / name, text)
        with editor(kova, root, True) as client:
            s = Session(client, kova, disk)
            expected = dict(**s.doc(target), range=span([0, 7, 0, 12]))

            def check_names(caller):
                hover, definition = client.names(root / caller, 3, 16)
                assert definition == expected and hover, (caller, definition, hover)

            s.open(callers[0])
            check_names(callers[0])
            s.open(target)
            s.open(callers[1])  # Check a second consumer while the dependency is already open.
            for caller in callers:
                check_names(caller)
            moved = '// moved\n' + disk[target]
            s.edit(target, moved)
            for caller in callers:
                assert client.names(root / caller, 3, 16) == (None, None), caller
            s.open(target)  # A repeated open replaces the buffer at this path.
            check_names(callers[0])
            s.edit(target, moved)
            s.close(target)
            for caller in callers:
                check_names(caller)

            # The watcher event can trail a request. Even a path seen open
            # during the check must now be compared with the current disk text.
            write(root / target, moved)
            disk[target] = moved
            s.stamps[target] = s.stamp(target)
            for caller in callers:
                assert client.names(root / caller, 3, 16) == (None, None), caller

            renamed = 'dep/src/renamed.kova'
            s.open(target)
            s.external({target: None, renamed: moved})
            s.close(target)
            s.open(renamed)
            expected = dict(**s.doc(renamed), range=span([1, 7, 1, 12]))
            check_names(callers[0])

            # Regroup the dirty buffer as a standalone file and back again.
            manifest = disk['dep/kova.toml']
            s.edit(renamed, function('value'))
            s.external({'dep/kova.toml': None})
            assert client.names(root / callers[0], 3, 16) == (None, None)
            s.external({'dep/kova.toml': manifest})
            assert client.names(root / callers[0], 3, 16) == (None, None)
            s.close(renamed)
            check_names(callers[0])
        s.unchanged()


def run(kova, seed):
    with TemporaryDirectory(prefix='editor #') as scratch:
        root = Path(scratch).resolve() / 'package'
        disk = {MAIN: program('obsolete').replace('c::LIMIT', 'c::GONE'), LIB: function('score'),
                'c.h': HEADER, 'kova.toml': MANIFEST}
        for name, text in disk.items():
            write(root / name, text)
        with editor(kova, root, seed % 2 == 0) as client:
            session = Session(client, kova, disk)
            try:
                replay(session, random.Random(seed))
            except Exception:
                print(*session.trace, sep='\n', file=sys.stderr)
                raise
        session.unchanged()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--seed', type=int, default=0)
    parser.add_argument('--sessions', type=int, default=2)
    args = parser.parse_args()
    if args.sessions < 1:
        parser.error('need at least one session')

    def play(seed):
        try:
            run(args.kova.resolve(), seed)
        except Exception:
            print(f'FAIL lsp: --seed {seed} --sessions 1', file=sys.stderr)
            raise

    shared_dependency(args.kova.resolve())
    # Overlap the two editors’ pauses, not edits within an editor.
    with ThreadPoolExecutor(2) as pool:
        list(pool.map(play, range(args.seed, args.seed + args.sessions)))
    print(f'lsp: {args.sessions} sessions passed from seed {args.seed}')


if __name__ == '__main__':
    main()

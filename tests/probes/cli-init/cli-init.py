"""Package initialization preserves loose sources and never edits unrelated files."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import test_counts  # noqa: E402

kova, work = map(Path, sys.argv[1:])


def invoke(*args, cwd=work, code=0, prefix=()):
    p = subprocess.run([*prefix, kova, *args], cwd=cwd, capture_output=True, text=True, timeout=30)
    assert p.returncode == code, (args, cwd, p)
    return p.stdout, p.stderr


def reject(*args, hint, code=1):
    out, err = invoke('init', *args, code=code)
    assert not out and hint in err and len(err.splitlines()) == 1, (out, err)


def initialized(folder, name, *sources):
    assert (folder / 'kova.toml').read_text() == f'name = "{name}"\nversion = "0.1.0"\n'
    assert sorted(p.name for p in (folder / 'src').iterdir()) == sorted(sources)
    assert not any((folder / source).exists() for source in sources)
    assert invoke('check', '--release', cwd=folder) == ('', '')


def tests_pass(folder):
    out, err = invoke('test', cwd=folder)
    assert test_counts(out, 1) and not err, (out, err)


assert 'init  [--name=NAME] [dir]' in invoke('init', '--help')[0]
reject('--name', 'app', hint='--name=app', code=2)
reject('--name=one', '--name=two', hint='only once', code=2)
reject('--name=app', '', hint='omit it to use the working directory')
assert not (work / 'kova.toml').exists() and not (work / 'src').exists()

empty = work / 'empty'
empty.mkdir()
assert invoke('init', cwd=empty) == ('initialized package empty\n', '')
initialized(empty, 'empty', 'main.kova', 'main.test.kova')
assert not (empty / '.gitignore').exists()

# The getting-started commands use a new directory.
assert invoke('init', 'hello') == ('initialized package hello\n', '')
assert invoke('run', cwd=work / 'hello') == ('Hello, Kova!\n', '')
# A program `cmd/<name>/` already has the name a starter `main` would build.
(work / 'tool/cmd/tool').mkdir(parents=True)
(work / 'tool/cmd/tool/main.kova').write_text('fn main() {}\n')
assert invoke('init', 'tool') == ('initialized package tool\n', '')
initialized(work / 'tool', 'tool', 'main.test.kova')
tests_pass(work / 'tool')
assert invoke('build', cwd=work / 'tool')[0] == 'kova-out/dev/tool\n'
tests_pass(work / 'hello')

assert invoke('init', 'projects/http-proxy/') == ('initialized package http_proxy\n', '')
initialized(work / 'projects/http-proxy', 'http_proxy', 'main.kova', 'main.test.kova')
for name in ['std', 'c', 'io', 'cpu', 'ptr', 'Testdata', '1first', 'return']:
    reject(name, hint='--name=NAME')
    assert not (work / name).exists()
for name in ['std', 'testdata', 'not-snake-case', '', 'if']:
    reject('override', f'--name={name}', hint='--name=NAME')
    assert not (work / 'override').exists()
assert invoke('init', '1first', '--name=first') == ('initialized package first\n', '')
initialized(work / '1first', 'first', 'main.kova', 'main.test.kova')
reject('testdata', hint='choose a directory outside `testdata/`')
reject('testdata/app', '--name=app', hint='choose a directory outside `testdata/`')
assert not (work / 'testdata').exists()
(work / 'testdata').mkdir()
(work / 'alias').symlink_to('testdata', target_is_directory=True)
reject('alias/missing/app', hint='choose a directory outside `testdata/`')
assert not list((work / 'testdata').iterdir())
reject('missing/../app', hint='name the directory without that `..`')
assert not (work / 'missing').exists() and not (work / 'app').exists()

lib = work / 'adopt_lib'
lib.mkdir()
source = 'pub fn answer() u8 {\n    return 42\n}\n'
test = '''import std::testing

test "answer" {
    testing::expect(answer() == 42)
}
'''
(lib / 'answer.kova').write_text(source)
(lib / 'answer.test.kova').write_text(test)
(lib / 'c.h').write_text('/* C declarations stay here. */\n')
(lib / '.gitignore').write_text('notes/\n')
(lib / 'notes').mkdir()
(lib / 'notes' / 'bad.kova').write_text('not a source\n')
assert invoke('init', lib) == (
    'initialized package adopt_lib\n'
    'moved  answer.kova -> src/answer.kova\n'
    'moved  answer.test.kova -> src/answer.test.kova\n', '')
initialized(lib, 'adopt_lib', 'answer.kova', 'answer.test.kova')
assert (lib / 'src' / 'answer.kova').read_text() == source
assert (lib / 'src' / 'answer.test.kova').read_text() == test
assert (lib / 'c.h').read_text() == '/* C declarations stay here. */\n'
assert (lib / '.gitignore').read_text() == 'notes/\n'
assert (lib / 'notes' / 'bad.kova').read_text() == 'not a source\n'
tests_pass(lib)

app = work / 'adopt_program'
app.mkdir()
(app / 'app.kova').write_text('fn main() u8 {\n    return answer()\n}\n')
(app / 'answer.kova').write_text(source)
assert invoke('init', cwd=app) == (
    'initialized package adopt_program\n'
    'moved  answer.kova -> src/answer.kova\n'
    'moved  app.kova -> src/app.kova\n', '')
initialized(app, 'adopt_program', 'answer.kova', 'app.kova')
assert invoke('run', cwd=app, code=42) == ('', '')

blocked = work / 'blocked'
blocked.mkdir()
(blocked / 'answer.kova').write_text(source)
for name, hint in [('z-bad.kova', 'rename it `z_bad.kova`'),
                   ('z.extra.kova', 'rename it `z_extra.kova`'),
                   ('.hidden.kova', 'rename it'),
                   ('2answer.test.kova', '`word_count.test.kova`'),
                   ('kova.toml', 'already contains `kova.toml`')]:
    entry = blocked / name
    entry.write_text('untouched\n')
    reject('blocked', hint=hint)
    assert sorted(p.name for p in blocked.iterdir()) == sorted(['answer.kova', name])
    assert entry.read_text() == 'untouched\n' and (blocked / 'answer.kova').read_text() == source
    entry.unlink()
(blocked / 'src').mkdir()
(blocked / 'src' / 'answer.kova').write_text('existing source\n')
reject('blocked', hint='already contains `src`')
assert not (blocked / 'kova.toml').exists()
assert (blocked / 'answer.kova').read_text() == source
assert (blocked / 'src' / 'answer.kova').read_text() == 'existing source\n'
(blocked / 'src' / 'answer.kova').unlink()
(blocked / 'src').rmdir()
(blocked / 'kova.toml').symlink_to('missing')
reject('blocked', hint='already contains `kova.toml`')
assert not (blocked / 'src').exists() and (blocked / 'kova.toml').is_symlink()
(blocked / 'kova.toml').unlink()
(blocked / 'linked.kova').symlink_to('answer.kova')
reject('blocked', hint='`linked.kova` is not a regular source file')
assert not (blocked / 'src').exists() and not (blocked / 'kova.toml').exists()
assert (blocked / 'linked.kova').read_text() == source
(blocked / 'linked.kova').unlink()
(blocked / 'src').symlink_to('missing', target_is_directory=True)
reject('blocked', hint='already contains `src`')
assert (blocked / 'src').is_symlink() and not (blocked / 'kova.toml').exists()
assert (blocked / 'answer.kova').read_text() == source
(blocked / 'src').unlink()

if os.geteuid() != 0:
    blocked.chmod(0o555)
    try:
        reject('blocked', hint='choose a directory you can create, read and write')
        assert list(blocked.iterdir()) == [blocked / 'answer.kova']
    finally:
        blocked.chmod(0o755)

# Inject failure at the second rename, and optionally at the first rollback rename.
# strace is optional; the ordinary CLI probe needs no tracer.
if strace := shutil.which('strace'):
    for when, restored in [('2', True), ('2+', False)]:
        folder = work / ('rollback' if restored else 'recover')
        folder.mkdir()
        (folder / 'a.kova').write_text(source)
        (folder / 'z.kova').write_text(test)
        trace = folder.with_suffix('.trace')
        out, err = invoke('init', folder.name, code=1, prefix=(
            strace, '-fqo', trace, '-e', 'trace=renameat2', '-e', f'inject=renameat2:error=EACCES:when={when}',
        ))
        assert 'RENAME_NOREPLACE) = 0' in trace.read_text(), trace.read_text()
        assert not out and not (folder / 'kova.toml').exists()
        assert (folder / 'z.kova').read_text() == test
        if restored:
            assert (folder / 'a.kova').read_text() == source and not (folder / 'src').exists()
        else:
            assert (folder / 'src/a.kova').read_text() == source and not (folder / 'a.kova').exists()
            assert f'`{folder}/src/a.kova` back to `{folder}/a.kova`' in err, err
        assert f"can't move `{folder}/z.kova`" in err, err

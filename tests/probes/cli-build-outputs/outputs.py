"""Build products, stdout, and publication across concurrent writers."""
from pathlib import Path
import select
import subprocess as sp
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import published_paths  # noqa: E402
import time

kova, work = map(Path, sys.argv[1:])
# Sanitized code, builds for another platform (a Mac carries no Linux runtime bundle) and a package's C
# library (`export c fn`) are Linux's alone so far.
linux = sys.platform == 'linux'


def build(*args, cwd=work, code=0):
    run = sp.run([kova, 'build', *args], cwd=cwd, capture_output=True, text=True, timeout=45)
    assert run.returncode == code, run
    return run.stdout, run.stderr


def package(folder, name, source):
    src = work / folder / 'src'
    src.mkdir(parents=True)
    (src / 'main.kova').write_text(source)
    (src.parent / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
    return src.parent


app = package('app', 'app', 'fn main() u8{\nlet n = answer()\nreturn n\n}\n\nfn answer() u8 {\n    return 17\n}\n')
stdout, stderr = build('app')
assert stdout == 'app/kova-out/dev/app\n', stdout
assert f'package app at {app}\n' in stderr and 'formatted  src/main.kova' in stderr, stderr
assert 'typed  src/main.kova' in stderr, stderr
assert (app / 'kova-out/.gitignore').read_text() == '*\n'
assert not (app / '.gitignore').exists()
assert sorted(p.name for p in work.iterdir()) == ['app']
(app / 'kova-out/.gitignore').write_text('# keep this\n*\n')
# A command substitution sees exactly one executable path, including with the default target.
sp.run(['bash', '-e', '-c', 'bin=$("$1" build --release); test "$bin" = kova-out/release/app; '
        'status=0; "$bin" || status=$?; test "$status" = 17', 'bash', kova], cwd=app, check=True)
assert (app / 'kova-out/dev/app').is_file()
assert (app / 'kova-out/.gitignore').read_text() == '# keep this\n*\n'

loose = work / 'scripts'
loose.mkdir()
(loose / 'hello.kova').write_text('fn main() {}\n')
assert build('scripts/hello.kova') == ('scripts/kova-out/dev/hello\n', '')
assert (loose / 'kova-out/.gitignore').read_text() == '*\n'
assert build('scripts/hello.kova', '--out-dir=some path/nested') == ('some path/nested/hello\n', '')
assert sorted(p.name for p in (work / 'some path/nested').iterdir()) == ['hello']
# An output path must occupy one stdout line, even with unusual filesystem names.
stdout, stderr = build('scripts/hello.kova', '--out-dir=two\nlines', code=1)
assert not stdout and 'newline' in stderr, (stdout, stderr)
assert not (work / 'two\nlines/hello').exists()
stdout, stderr = build('--out-dir=', code=2)
assert not stdout and '--out-dir=DIR' in stderr
(loose / 'broken.kova').write_text('fn main() { bad() }\n')
stdout, stderr = build('scripts/broken.kova', '--out-dir=failed', code=1)
assert not stdout and 'bad' in stderr and not (work / 'failed').exists(), (stdout, stderr)
assert not (work / 'hello').exists()
# An interrupted or manual mkdir must not leave later default builds unignored.
(loose / 'kova-out/.gitignore').unlink()
build('scripts/hello.kova')
assert (loose / 'kova-out/.gitignore').read_text() == '*\n'
for mode, flags in [
    ('dev-sanitize', ['--sanitize']),
    ('release-sanitize', ['--release', '--sanitize']),
    ('dev-sanitize-thread', ['--sanitize=thread']),
    ('release-sanitize-thread', ['--release', '--sanitize=thread']),
] if linux else []:
    assert build('scripts/hello.kova', *flags) == (f'scripts/kova-out/{mode}/hello\n', '')
# A build for another platform gets a folder of its own, so it never replaces this machine's.
assert build('scripts/hello.kova', '--release') == ('scripts/kova-out/release/hello\n', '')
if linux:
    assert build('scripts/hello.kova', '--release', '--target=macos-arm64') == ('scripts/kova-out/macos-arm64/release/hello\n', '')
    assert build('scripts/hello.kova', '--target=macos-arm64', '--out-dir=mac') == ('mac/hello\n', '')
assert (loose / 'kova-out/release/hello').read_bytes()[:4] == (b'\x7fELF' if linux else b'\xcf\xfa\xed\xfe')

(loose / '.gitignore.kova').write_text('fn main() {}\n')
(work / '.gitignore').write_text('# keep\n')
stdout, stderr = build('scripts/.gitignore.kova', '--out-dir=.', code=1)
assert not stdout and 'rename' in stderr and '.gitignore' in stderr
assert (work / '.gitignore').read_text() == '# keep\n'

lib = package('lib', 'helper', 'pub fn yes() bool {\n    return true\n}\n')
stdout, stderr = build('--out-dir=unused', cwd=lib)
assert not stdout and '[deps]' in stderr and 'nothing to build' in stderr
assert not (lib / 'kova-out').exists() and not (lib / 'unused').exists()


if not linux:
    sys.exit()


def exports(folder, symbol, name='api'):
    return package(folder, name, f'export c fn {symbol}() i32 {{\n    return 42\n}}\n')


first = exports('first', 'first_answer')
second = exports('second', 'second_answer')
files = ['libapi.a', 'libapi.so', 'api.h']
assert build('--release', cwd=first) == (''.join(f'kova-out/release/{f}\n' for f in files), '')
assert sorted(p.name for p in (first / 'kova-out/release').iterdir()) == sorted(files)

shared = work / 'shared'
shared.mkdir()
alias = work / 'alias'
alias.symlink_to(shared, target_is_directory=True)
# A blocked member must not replace even the archive that precedes it.
(shared / files[0]).write_text('old archive')
(shared / files[2]).mkdir()
stdout, stderr = build('second', '--out-dir=shared', code=1)
assert not stdout and 'shared/api.h' in stderr and 'it is a directory' in stderr, (stdout, stderr)
assert (shared / files[0]).read_text() == 'old archive' and not (shared / files[1]).exists()
(shared / files[2]).rmdir()

# All writers, including a different package name and a directory alias, must wait
# for the same lock. Kill its holder without letting it unlock.
other = exports('other', 'other_answer', name='other')
other_files = ['libother.a', 'libother.so', 'other.h']
writers = [(first, shared, files), (second, alias, files), (other, shared, other_files)]
holder = sp.Popen([sys.executable, '-c',
                   'import fcntl, os, signal, sys; fd = os.open(sys.argv[1], os.O_RDONLY); '
                   'fcntl.flock(fd, fcntl.LOCK_EX); print("locked", flush=True); signal.pause()', shared],
                  stdout=sp.PIPE, text=True)
children = []
try:
    assert select.select([holder.stdout], [], [], 10)[0] and holder.stdout.readline() == 'locked\n'
    for src, dest, _ in writers:
        children.append(sp.Popen([kova, 'build', '--release', f'--out-dir={dest}'],
                                 cwd=src, stdout=sp.PIPE, stderr=sp.PIPE, text=True))
    deadline = time.monotonic() + 40
    while sum(all((stage / f).is_file() for f in names)
              for stage in shared.glob('.build-*') for names in (files, other_files)) != len(writers):
        assert all(child.poll() is None for child in children) and time.monotonic() < deadline
        time.sleep(0.02)
    assert (shared / files[0]).read_text() == 'old archive' and not (shared / files[2]).exists()
    assert not select.select([child.stdout for child in children], [], [], 0)[0]
    holder.kill()
    for child, (src, _, names) in zip(children, writers):
        stdout, stderr = child.communicate(timeout=20)
        assert child.returncode == 0 and not stderr, (child.returncode, stderr)
        paths = published_paths(stdout, Path())
        assert [path.name for path in paths] == names
        assert all((src / path).resolve().parent == shared for path in paths)
finally:
    if holder.poll() is None:
        holder.kill()
    holder.communicate()
    for child in children:
        if child.poll() is None:
            child.kill()
        child.communicate()

assert sorted(p.name for p in shared.iterdir()) == sorted(files + other_files)
assert 'other_answer' in (shared / 'other.h').read_text()
header = (shared / 'api.h').read_text()
winner, = {symbol for symbol in ['first_answer', 'second_answer'] if symbol in header}
for flags, file in [(['-g'], 'libapi.a'), (['-D'], 'libapi.so')]:
    symbols = sp.check_output(['nm', '--defined-only', *flags, shared / file], text=True)
    assert {sym for sym in ['first_answer', 'second_answer'] if sym in symbols} == {winner}, symbols

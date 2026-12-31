"""The command line selects sources without changing the program's working directory."""
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import replay_commands  # noqa: E402

kova, work = map(Path, sys.argv[1:])


def invoke(*args, cwd=work, code=0, timeout=30):
    p = subprocess.run([kova, *args], cwd=cwd, capture_output=True, text=True, timeout=timeout)
    assert p.returncode == code, (args, cwd, p)
    return p.stdout, p.stderr


def bad(*args, hint, code=2):
    out, err = invoke(*args, code=code)
    shown = err or out
    assert not (out and err) and hint in shown and len(shown.splitlines()) == 1, (args, out, err)


def put(name, contents):
    file = work / name
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(contents)
    return file


def manifest(folder, name):
    return put(f'{folder}/kova.toml', f'name = "{name}"\nversion = "0.1.0"\n').parent


assert invoke('version') == invoke('--version') and invoke('version')[0].startswith('kova ')
for habit in ['-run', '-k', '--filter']:
    bad('test', habit, 'parse', hint='--name=NAME')
bad('build', '-o', 'bin', hint='--out-dir=DIR')
bad('check', 'app/...', hint='write `app` without `/...`')
bad('test', '--seed', '7', hint='--seed=7')
bad('test', '--sanitize', 'thread', hint='--sanitize=thread')
bad('test', 'app', '--sanitize', 'thread', hint='--sanitize=thread')
bad('check', '--relase', hint='did you mean `--release`?')
bad('test', '--sead=7', hint='did you mean `--seed=7`?')
bad('run', '.', '--filter', hint='program arguments after `--`')
bad('run', '.', '--relase', hint='Put program arguments after `--`')
bad('run', '.', 'word', hint='after `--`')
bad('test', '--', hint='`kova run` only')
bad('doc', '-C', 'app', hint='change directory')
bad('doc', '--list', '.', hint='takes no folder')
bad('doc', '--json', 'app', hint='takes no folder')
bad('run', hint='kova run hello.kova', code=1)
bad('check', 'missing.kova', hint='no such file or directory', code=1)
put('readme.txt', '')
bad('check', 'readme.txt', hint='not a `.kova`', code=1)
(work / 'empty').mkdir()
bad('check', 'empty', hint='kova init', code=1)

put('hello.kova', '''fn main(args: []String) u8 {
    if args.len() == 3 && args[0] == "hello" && args[1] == "a" && args[2] == "b" {
        return 42
    }
    if args.len() == 2 && args[1] == "--help" {
        return 19
    }
    if args.len() == 2 && args[1] == "--release" {
        return 20
    }
    return 1
}

fn answer() u8 {
    return 42
}
''')
put('hello.test.kova', '''test "a standalone test sees its source" {
    if answer() != 42 {
        panic("wrong answer")
    }
}
''')
put('unrelated.kova', 'this is not Kova\n')
assert invoke('run', 'hello.kova', '--', 'a', 'b', code=42) == ('', '')
assert invoke('run', 'hello.kova', '--release', '--', 'a', 'b', code=42) == ('', '')
assert invoke('run', 'hello.test.kova', '--', '--help', code=19) == ('', '')
assert invoke('run', 'hello.kova', '--', '--release', code=20) == ('', '')
put('dev_only.kova', 'fn main() {\n    debug_print("dev only")\n}\n')
assert 'error[debug-print-release]' in invoke('run', 'dev_only.kova', '--release', code=1)[1]
assert '1 test: 1 passed, 0 failed' in invoke('test', 'hello.kova', '--seed=7')[0]
assert '1 test: 1 passed, 0 failed' in invoke('test', '--release', 'hello.test.kova')[0]
assert invoke('build', 'hello.kova', '--release') == ('kova-out/release/hello\n', '')
assert (work / 'kova-out/release/hello').is_file()
put('only.test.kova', 'test "no matching source file is fine" {}\n')
assert '1 test: 1 passed, 0 failed' in invoke('test', 'only.test.kova')[0]
bad('run', 'only.test.kova', hint='kova test only.test.kova', code=1)
put('labels.test.kova', 'test "" {}\n\ntest "other" {}\n')
assert invoke('test', 'labels.test.kova', '--internal-test=') == (
    'pass  labels.test.kova ""\n1 of 2 tests (labels.test.kova): 1 passed\n', '')
put('failure.test.kova', '''import std::testing

test "a simulated failure" (sim: testing::World) {
    testing::expect(sim.stdout() == "never printed")
}
''')
failed, err = invoke('test', 'failure.test.kova', '--release', '--seed=7', code=1)
assert not err and "test --release --name='a simulated failure' --seed=7 failure.test.kova" in failed
put('uses_c.kova', 'import c\n\nfn main() {}\n')
assert 'kova init' in invoke('check', 'uses_c.kova', code=1)[0]
put('loose/main.kova', 'fn main() {}\n')
for verb in ('check', 'test', 'run', 'build'):
    assert invoke(verb, 'loose', code=1) == ('',
        f'error: no `kova.toml` at or above `loose`; name a file (for example `kova {verb} hello.kova`) or run `kova init`\n')
assert 'no `kova.toml`' in invoke('check', cwd=work / 'loose', code=1)[1]
assert invoke('check', 'loose/main.kova') == ('', '')
assert invoke('build', 'loose/main.kova') == ('loose/kova-out/dev/main\n', '')

app = manifest('app', 'walkup')
put('app/src/main.kova', '''import std
import std::fs

fn main(args: []String, io: std::Io) u8!std::IoError {
    if args[0] == "walkup" && args[1] == try fs::cwd(io) {
        return 42
    }
    return 1
}

pub fn answer() u8 {
    return 42
}
''')
put('app/src/main.test.kova', '''test "the root module" {
    if answer() != 42 {
        panic("wrong answer")
    }
}
''')
put('app/src/cache/cache.kova', 'pub fn cached() u8 {\n    return 1\n}\n')
(app / 'docs').mkdir()
cache = app / 'src/cache'
banner = f'package walkup at {app}\n'
assert invoke('check', '--release', cwd=app) == ('', '')
for folder in [app / 'docs', cache]:
    assert invoke('check', '--release', cwd=folder) == ('', banner)
assert invoke('check', 'app/src/cache/cache.kova', '--release') == ('', banner)
assert 'no tests selected' in invoke('test', 'app/src/cache/cache.kova', code=1)[1]
assert invoke('test', cwd=app / 'docs') == (
    'pass  src/main.test.kova "the root module"\n1 test: 1 passed, 0 failed\n', banner)
assert invoke('run', '--', str(cache), cwd=cache, code=42) == ('', banner)
assert invoke('run', '.', '--release', '--', str(cache), cwd=cache, code=42) == ('', banner)
assert invoke('build', cwd=cache) == ('../../kova-out/dev/walkup\n', banner)
assert (app / 'kova-out/dev/walkup').is_file()
assert (invoke('doc', 'walkup::answer', cwd=cache)[1] == banner
        and 'pub fn answer' in invoke('doc', '--list', cwd=app / 'docs')[0])
exported, err = invoke('doc', '--json', cwd=cache)
assert err == banner
assert any(m['module'] == 'walkup' and any(e['name'] == 'answer' for e in m['entries'])
           for m in json.loads(exported)['modules'])
assert 'module std::fs' in invoke('doc', 'fs', cwd=work)[0]
assert 'Kova Overview' in invoke('doc', cwd=work)[0]

put('app/scripts/script.kova', 'fn main() u8 {\n    return 9\n}\n')
assert invoke('run', 'app/scripts/script.kova', code=9) == ('', '')
put('app/cmd/migrate/main.kova', """import walkup

fn main(args: []String) u8 {
    if args[0] == "migrate" {
        return walkup::answer()
    }
    return 1
}
""")
put('app/cmd/migrate/main.test.kova', 'test "the migration program" {}\n')
put('app/cmd/migrate/testdata/fixture.kova', 'intentionally invalid Kova\n')
put('app/cmd/inspect/main.kova', 'fn main() u8 {\n    return 7\n}\n')
for name in ['cmd', 'cmd/migrate', 'cmd/migrate/main.kova']:
    assert invoke('check', '--release', name, cwd=app) == ('', '')
assert invoke('run', '--release', cwd=app / 'cmd/migrate', code=42) == ('', banner)
assert invoke('run', '--release', '--', str(cache), cwd=cache, code=42) == ('', banner)
assert '2 tests: 2 passed' in invoke('test', cwd=app)[0]
assert '1 of 1 tests (cmd/migrate/main.kova): 1 passed' in invoke('test', 'cmd/migrate/main.kova', cwd=app)[0]
assert '1 of 1 tests (cmd): 1 passed' in invoke('test', 'cmd', cwd=app)[0]
assert invoke('test', '--list', cwd=app / 'cmd/migrate') == (
    'cmd/migrate/main.test.kova: the migration program\n', banner)
assert 'no tests selected' in invoke('test', 'cmd/inspect', cwd=app, code=1)[1]
nested = put('app/cmd/migrate/nested/README.txt', '')
listed, err = invoke('test', 'cmd/migrate', '--list', cwd=app, code=1)
assert listed == '' and 'error[program-layout]' in err
nested.unlink()
nested.parent.rmdir()
assert invoke('build', '--release', 'cmd/migrate', cwd=app) == ('kova-out/release/migrate\n', '')
assert invoke('build', '--release', cwd=app) == (
    'kova-out/release/walkup\nkova-out/release/inspect\nkova-out/release/migrate\n', '')
assert invoke('build', '--release', 'cmd', '--out-dir=other', cwd=app) == (
    'other/inspect\nother/migrate\n', '')
assert subprocess.run(['migrate'], executable=app / 'other/migrate', check=False).returncode == 42
assert subprocess.run([app / 'other/inspect'], check=False).returncode == 7
listing = invoke('run', 'cmd', cwd=app, code=1)[1]
assert 'cmd/inspect/' in listing and 'cmd/migrate/' in listing
assert 'inside `testdata/`' in invoke('check', 'cmd/migrate/testdata/fixture.kova', cwd=app, code=1)[1]

# A sibling with a parse error must not stop a focused run/build or publish part of
# a failed package build. The package check still reaches the sibling.
previous = (app / 'kova-out/release/walkup').read_bytes()
put('app/src/main.kova', 'pub fn answer() u8 {\n    return 42\n}\n\nfn main() {}\n')
put('app/cmd/inspect/main.kova', 'definitely not Kova\n')
assert invoke('run', '--release', 'cmd/migrate', cwd=app, code=42) == ('', '')
assert invoke('build', '--release', 'cmd/migrate', cwd=app) == ('kova-out/release/migrate\n', '')
assert 'cmd/inspect/main.kova' in invoke('check', cwd=app, code=1)[0]
assert invoke('build', '--release', cwd=app, code=1)[0] == ''
assert (app / 'kova-out/release/walkup').read_bytes() == previous
put('app/src/main.kova', 'pub fn answer() u8 {\n    return 42\n}\n')
assert 'cmd/migrate/' in invoke('run', cwd=app, code=1)[1]
put('app/cmd/inspect/main.kova', 'fn main() u8 {\n    return 7\n}\n')
put('app/src/foreign/foreign.kova', 'this is not a reachable module\n')
assert invoke('run', '--release', 'cmd/migrate', cwd=app, code=42) == ('', '')
assert invoke('build', '--release', 'cmd/migrate', cwd=app) == ('kova-out/release/migrate\n', '')
assert 'src/foreign/foreign.kova' in invoke('check', cwd=app, code=1)[0]
(app / 'src/foreign/foreign.kova').unlink()
put('app/src/exports.kova', 'export c fn walkup_price() i32 {\n    return 42\n}\n')
# The shared library is a `.dylib` on macOS. The first library build on Linux compiles the
# runtime's C for it, about 10 CPU seconds, which a loaded machine can stretch past the 30 s the
# quick commands get.
shared = 'dylib' if sys.platform == 'darwin' else 'so'
assert invoke('build', '--release', cwd=app, timeout=120) == (
    f'kova-out/release/libwalkup.a\nkova-out/release/libwalkup.{shared}\nkova-out/release/walkup.h\n'
    'kova-out/release/inspect\nkova-out/release/migrate\n', '')
# Emitting a dev build after an unreached-body warning must preserve the
# selected entry point, not fall back to the imported package's root main.
put('app/src/main.kova', '''pub fn answer() u8 {
    return 42
}

pub fn dormant() {
    not_defined()
}

fn main() u8 {
    return 17
}
''')
assert 'warning[unknown-function]' in invoke('run', 'cmd/migrate', cwd=app, code=42)[1]
assert invoke('build', 'cmd/migrate', cwd=app)[0] == 'kova-out/dev/migrate\n'
assert subprocess.run(['migrate'], executable=app / 'kova-out/dev/migrate', check=False).returncode == 42
put('app/src/main.kova', 'pub fn answer() u8 {\n    return 42\n}\n')
put('app/src/cache/testdata/input.kova', 'not a source file')
for name in ['app/src/cache/testdata', 'app/src/cache/testdata/input.kova']:
    bad('test', name, hint='inside `testdata/`', code=1)
inner = manifest('app/inner', 'inner')
put('app/inner/src/main.kova', 'fn main() {}\n')
assert invoke('check', 'app/inner/src') == ('', f'package inner at {inner}\n')

# Listing and focused builds don't check or rewrite an unrelated module.
not_a_test = 'this is not Kova\n'
other = put('app/src/unrelated/other.kova', not_a_test)
put('app/src/cache/cache.test.kova', 'test "a cache test" {}\n')
assert invoke('test', 'src/cache', '--list', cwd=app) == (
    'src/cache/cache.test.kova: a cache test\n', '')
assert invoke('test', '--list', cwd=cache) == ('src/cache/cache.test.kova: a cache test\n', banner)
assert invoke('test', '--list', 'app/src/cache') == ('src/cache/cache.test.kova: a cache test\n', banner)
put('listing/special.test.kova', 'test "single: name\\\\with\ttab" {}\n\ntest """\nfirst: line\nsecond line\n""" {}\n')
assert invoke('test', '--list', 'listing/special.test.kova') == (
    'special.test.kova: single: name\\\\with\ttab\nspecial.test.kova: first: line\\nsecond line\n', '')
put('listing/bad: name.test.kova', 'test "would have an ambiguous listing" {}\n')
bad('test', '--list', 'listing/bad: name.test.kova', hint='rename', code=1)
assert invoke('test', 'src/cache', '--release', cwd=app) == (
    'pass  src/cache/cache.test.kova "a cache test"\n1 of 1 tests (src/cache): 1 passed\n', '')
assert other.read_text() == not_a_test
assert 'error[syntax]' in invoke('test', '--release', cwd=app, code=1)[0]
empty = manifest('empty_package', 'empty_package')
assert invoke('test', cwd=empty) == ('0 tests: 0 passed, 0 failed\n', '')
assert invoke('test', '--list', cwd=empty) == ('', '')

# A test-only sibling must not bring an unrelated module's broken code into a file selection.
put('app/src/cache/other.test.kova', "import walkup::unrelated\n\ntest \"uses unrelated\" {\n    unrelated::call()\n}\n")
assert invoke('test', 'src/cache/cache.test.kova', '--release', cwd=app) == (
    'pass  src/cache/cache.test.kova "a cache test"\n1 of 1 tests (src/cache/cache.test.kova): 1 passed\n', '')
put('app/src/cache/cache.test.kova', 'test "a cache test" {}\n\ntest "broken body" {\n    missing()\n}\n')
assert invoke('test', 'src/cache/cache.test.kova', '--name=a cache test', '--release', cwd=app) == (
    'pass  src/cache/cache.test.kova "a cache test"\n1 of 2 tests (src/cache/cache.test.kova): 1 passed\n', '')
listing, err = invoke('test', 'src/cache/cache.test.kova', '--list', cwd=app)
assert (listing, err) == ('src/cache/cache.test.kova: a cache test\nsrc/cache/cache.test.kova: broken body\n', '')
bad('test', '--list', 'missing.kova', hint='no such file or directory', code=1)

# A focused build with no dependency imports doesn't fetch a declared dependency.
local = manifest('local', 'local')
with (local / 'kova.toml').open('a') as file:
    file.write(f'\n[deps]\nmissing = {{ git = "{(work / "missing").as_uri()}", version = "1.0.0", hash = "b3:{"0" * 64}" }}\n')
put('local/src/pass.test.kova', '''import missing

test "no dependency" {}

test "uses the dependency" {
    missing::call()
}
''')
assert invoke('test', '--name=no dependency', '--release', cwd=local) == (
    'pass  src/pass.test.kova "no dependency"\n1 of 2 tests (.): 1 passed\n', '')

# An import used only by a discarded test must not pull in a broken module,
# even if a selected test or a helper shares the file with it.
put('app/src/cache/cache.test.kova', '''import walkup::unrelated
import c

test "a cache test" {
    helper()
}

test "an unselected import" {
    unrelated::call()
}

#c(thread_bound)
test "an unselected C import" {
    c::call()
}

test "unselected invalid syntax" {
    let =
}
''')
put('app/src/cache/other.test.kova', '''import walkup::unrelated

fn helper() {}

test "also unselected" {
    unrelated::call()
}
''')
assert invoke('test', '--name=a cache test', '--release', 'src/cache', cwd=app) == (
    'pass  src/cache/cache.test.kova "a cache test"\n1 of 5 tests (src/cache): 1 passed\n', '')
assert 'error[syntax]' in invoke('test', '--release', 'src/cache', cwd=app, code=1)[0]
assert invoke('test', '--list', 'src/cache/cache.test.kova', cwd=app) == (
    'src/cache/cache.test.kova: a cache test\n'
    'src/cache/cache.test.kova: an unselected import\n'
    'src/cache/cache.test.kova: an unselected C import\n'
    'src/cache/cache.test.kova: unselected invalid syntax\n', '')

# A library and its command share one name; a C library's files don't take it.
twin = manifest('twin', 'twin')
put('twin/src/twin.kova', 'pub fn answer() u8 {\n    return 42\n}\n')
put('twin/src/twin.test.kova', 'test "the library test" {}\n')
put('twin/cmd/twin/main.kova', 'import twin\n\nfn main() u8 {\n    return twin::answer()\n}\n')
put('twin/cmd/twin/main.test.kova', 'test "the command test" {}\n')
assert 'cmd/twin/' in invoke('run', cwd=twin, code=1)[1]
assert invoke('run', 'cmd/twin', cwd=twin, code=42) == ('', '')
assert invoke('build', 'cmd/twin', cwd=twin) == ('kova-out/dev/twin\n', '')
for _ in range(2):  # the second build may reuse the first
    assert invoke('build', cwd=twin) == ('kova-out/dev/twin\n', '')
assert invoke('build', '--release', '--out-dir=out', cwd=twin) == ('out/twin\n', '')
assert subprocess.run([twin / 'out/twin'], timeout=10).returncode == 42
assert '2 tests: 2 passed' in invoke('test', cwd=twin)[0]
assert '1 of 1 tests (cmd/twin): 1 passed' in invoke('test', 'cmd/twin', cwd=twin)[0]
user = put('twin_user/kova.toml', 'name = "twin_user"\nversion = "0.1.0"\n\n[deps]\ntwin = { path = "../twin" }\n').parent
put('twin_user/src/main.kova', 'import twin\n\nfn main() u8 {\n    return twin::answer()\n}\n')
assert invoke('run', cwd=user, code=42) == ('', '')
shared = 'dylib' if sys.platform == 'darwin' else 'so'
put('twin/src/twin.kova', 'export c fn twin_answer() u8 {\n    return 42\n}\n\npub fn answer() u8 {\n    return twin_answer()\n}\n')
for mode, flags in [('dev', ()), ('release', ('--release',))]:
    assert invoke('build', *flags, cwd=twin) == (
        ''.join(f'kova-out/{mode}/{name}\n' for name in ('libtwin.a', f'libtwin.{shared}', 'twin.h', 'twin')), '')
    assert subprocess.run([twin / f'kova-out/{mode}/twin'], timeout=10).returncode == 42
assert invoke('run', cwd=user, code=42) == ('', '')
# A root `main` would build the same file. It is an error wherever the root module is read, as by
# the command that imports it; a target that doesn't read it is not refused.
assert invoke('build', 'cmd/twin', cwd=twin)[0] == 'kova-out/dev/twin\n'
put('twin/src/main.kova', 'fn main() {}\n')
put('twin/src/part/part.kova', 'pub fn part() {}\n')
put('twin/cmd/other/main.kova', 'fn main() {}\n')
for args in [('check',), ('build',), ('run',), ('test',), ('check', 'src'), ('build', 'src/part'), ('run', 'src/part'),
             ('check', 'cmd/twin'), ('build', 'cmd/twin'), ('run', 'cmd/twin'), ('test', 'cmd/twin'), ('build', 'cmd')]:
    shown = ''.join(invoke(*args, cwd=twin, code=1))
    assert 'src/main.kova:1:4: error[program-name]' in shown and '`cmd/twin/`' in shown, (args, shown)
assert invoke('run', 'cmd/other', cwd=twin) == ('', '')
assert invoke('check', '--release', 'cmd/other', cwd=twin) == ('', '')
assert invoke('check', '--release', 'src/part', cwd=twin) == ('', '')
# The root gains and loses its `main` between builds of the same outputs.
(twin / 'src/main.kova').unlink()
assert invoke('run', 'cmd/twin', cwd=twin, code=42) == ('', '')
assert invoke('build', 'cmd/twin', cwd=twin)[0] == 'kova-out/dev/twin\n'
(twin / 'cmd').rename(twin / 'aside')
put('twin/src/main.kova', 'fn main() u8 {\n    return 7\n}\n')
for _ in range(2):
    assert invoke('build', cwd=twin)[0] == 'kova-out/dev/twin\n'
    assert subprocess.run([twin / 'kova-out/dev/twin'], timeout=10).returncode == 7
(twin / 'aside').rename(twin / 'cmd')
for args in [('build',), ('build', 'src'), ('run',), ('check',), ('build', '--release'), ('build', '--sanitize')]:
    assert 'error[program-name]' in ''.join(invoke(*args, cwd=twin, code=1)), args

# Defer layout errors until the target and its imports are known. The valid sibling
# shares a path prefix with another module, but it does not reach that module.
layout = manifest('layout', 'layout')
put('layout/src/main.kova', 'fn main() {}\n')
net_test = 'layout/src/net/net.test.kova'
put(net_test, 'test "the net test" {}\n')
put('layout/src/Broken/deeper/other.test.kova', 'test "not a module" {}\n')
put('layout/src/network/Mixed.kova', 'pub fn use_it() {}\n')
put('layout/cmd/tool/main.kova', 'fn main() {}\n')
put('layout/cmd/tool/main.test.kova', 'test "the tool test" {}\n')

assert invoke('test', '--list', 'src/net', cwd=layout) == ('src/net/net.test.kova: the net test\n', '')
assert '1 of 1 tests (src/net): 1 passed' in invoke('test', '--release', 'src/net', cwd=layout)[0]
assert invoke('check', '--release', 'src/net', cwd=layout) == ('', '')
assert invoke('run', '--release', 'src/net', cwd=layout) == ('', '')
assert invoke('build', '--release', 'src/net', cwd=layout) == (
    'kova-out/release/layout\nkova-out/release/tool\n', '')
for args in [('test',), ('test', '--list'), ('check',), ('run',), ('build',)]:
    shown = ''.join(invoke(*args, cwd=layout, code=1))
    assert 'src/Broken/:1:1: error[module-name]' in shown, shown
    assert 'src/network/Mixed.kova:1:1: error[file-name]' in shown, shown
for args in [('test', 'src/Broken'), ('test', 'src/Broken/deeper/other.test.kova', '--list'),
             ('test', 'src/Broken/deeper/other.test.kova'), ('check', 'src/Broken/deeper')]:
    shown = ''.join(invoke(*args, cwd=layout, code=1))
    assert 'rename the directory `src/broken/`' in shown and 'file-name' not in shown, shown

assert invoke('test', '--list', 'cmd', cwd=layout) == ('cmd/tool/main.test.kova: the tool test\n', '')
put('layout/cmd/Bad/main.kova', 'fn main() {}\n')
assert invoke('test', '--list', 'cmd/tool', cwd=layout) == ('cmd/tool/main.test.kova: the tool test\n', '')
assert '1 of 1 tests (cmd/tool): 1 passed' in invoke('test', '--release', 'cmd/tool', cwd=layout)[0]
assert invoke('run', '--release', 'cmd/tool', cwd=layout) == ('', '')
assert invoke('build', '--release', 'cmd/tool', cwd=layout) == ('kova-out/release/tool\n', '')
assert invoke('check', 'cmd/tool', cwd=layout) == ('', '')
assert 'cmd/Bad:1:1: error[program-name]' in invoke('test', '--list', 'cmd', cwd=layout, code=1)[1]

# A folder scope includes even a rejected child with no tests. A file scope does not.
empty_child = layout / 'src/net/Broken'
empty_child.mkdir()
shown = ''.join(invoke('test', 'src/net', cwd=layout, code=1))
assert 'src/net/Broken/:1:1: error[module-name]' in shown, shown
assert '1 of 1 tests (src/net/net.test.kova): 1 passed' in invoke('test', '--release', 'src/net/net.test.kova', cwd=layout)[0]
empty_child.rmdir()

# A directory outside the selected subtree can still be reached through local or
# dependency imports. Listing looks only at the requested path, not its imports.
put(net_test, 'import layout::network\n\ntest "the net test" {\n    network::use_it()\n}\n')
shown = ''.join(invoke('test', '--release', 'src/net/net.test.kova', cwd=layout, code=1))
assert 'src/network/Mixed.kova:1:1: error[file-name]' in shown and 'module-name' not in shown, shown
assert invoke('test', '--list', 'src/net', cwd=layout) == ('src/net/net.test.kova: the net test\n', '')
put(net_test, 'import layout::Broken::deeper\n\ntest "the net test" {\n    deeper::use_it()\n}\n')
shown = ''.join(invoke('test', '--release', 'src/net', cwd=layout, code=1))
assert 'src/Broken/:1:1: error[module-name]' in shown, shown

manifest('helpers', 'helpers')
put('helpers/src/root.kova', 'pub fn ready() {}\n')
put('helpers/src/Bad.kova', 'pub fn unused() {}\n')
put('helpers/src/unused/Also_bad.kova', 'pub fn unused() {}\n')
with (layout / 'kova.toml').open('a') as file:
    file.write('\n[deps]\nhelpers = { path = "../helpers" }\n')
put(net_test, 'import helpers\n\ntest "the net test" {\n    helpers::ready()\n}\n')
shown = ''.join(invoke('test', '--release', 'src/net', cwd=layout, code=1))
assert '../helpers/src/Bad.kova:1:1: error[file-name]' in shown and 'Also_bad.kova' not in shown, shown
(work / 'helpers/src/Bad.kova').unlink()
assert '1 of 1 tests (src/net): 1 passed' in invoke('test', '--release', 'src/net', cwd=layout)[0]
put('layout/kova.toml', 'name = "layout"\nversion = "0.1.0"\npublic = ["missing"]\n')
for args in [('test',), ('test', '--list'), ('check',)]:
    shown = ''.join(invoke(*args, 'src/net', cwd=layout, code=1))
    assert '`public` lists `missing`' in shown, shown

# Both kinds of program must validate layout at the far end of an import chain.
# A rejected directory can spell the same module path as legitimate nested directories.
reach = manifest('reach', 'reach')
put('reach/kova.toml', 'name = "reach"\nversion = "0.1.0"\npublic = ["relay"]\n')
put('reach/src/relay/relay.kova', 'import reach::net::wire\n\npub fn send() {\n    wire::send()\n}\n')
put('reach/src/net/wire/wire.kova', 'pub fn send() {}\n')
for path in ('src/main.kova', 'cmd/tool/main.kova'):
    put(f'reach/{path}', 'import reach::relay\n\nfn main() {\n    relay::send()\n}\n')
    put(f'reach/{Path(path).parent}/testdata/Not_source/Bad.kova', 'not code\n')
    assert invoke('run', '--release', path, cwd=reach) == ('', '')
put('reach/src/net::wire/ignored.kova', 'pub fn send() {}\n')
for verb in ('check', 'run', 'build'):
    for path in ('src/main.kova', 'cmd/tool/main.kova'):
        shown = ''.join(invoke(verb, '--release', path, cwd=reach, code=1))
        assert 'src/net::wire/:1:1: error[module-name]' in shown, shown
shown = ''.join(invoke('check', 'src/testdata/Not_source/Bad.kova', cwd=reach, code=1))
assert 'is inside `testdata/`' in shown, shown

# Source targets narrow layout, not the validation of the package's [deps].
manifest_check = manifest('manifest_check', 'manifest_check')
put('manifest_check/src/main.kova', 'fn main() {}\n')
with (manifest_check / 'kova.toml').open('a') as file:
    file.write('\n[deps]\nmissing = { path = "../not_here" }\n')
for verb in ('check', 'run', 'build'):
    shown = ''.join(invoke(verb, '--release', 'src/main.kova', cwd=manifest_check, code=1))
    assert 'kova.toml:5:1: error[deps-path]' in shown, shown

# Focused programs omit tests, and selected tests omit imports used only
# by other tests. Reaching the same import must still load the dependency.
put('manifest_check/cmd/demo/main.kova', 'fn main() {}\n')
put('manifest_check/cmd/demo/demo.test.kova', '''import missing

test "alone" {}

test "uses missing" {
    missing::call()
}
''')
assert invoke('build', '--release', 'cmd/demo', cwd=manifest_check) == ('kova-out/release/demo\n', '')
assert invoke('run', '--release', 'cmd/demo', cwd=manifest_check) == ('', '')
assert invoke('test', '--release', '--no-cache', '--name=alone', 'cmd/demo', cwd=manifest_check) == (
    'pass  cmd/demo/demo.test.kova "alone"\n1 of 2 tests (cmd/demo): 1 passed\n', '')
shown = ''.join(invoke('test', '--release', '--name=uses missing', 'cmd/demo', cwd=manifest_check, code=1))
assert 'kova.toml:5:1: error[deps-path]' in shown, shown
put('manifest_check/cmd/demo/main.kova', 'import missing\n\nfn main() {\n    missing::call()\n}\n')
for verb in ('run', 'build'):
    shown = ''.join(invoke(verb, '--release', 'cmd/demo', cwd=manifest_check, code=1))
    assert 'kova.toml:5:1: error[deps-path]' in shown, shown

# A package still needs its sibling source files on replay.
manifest('siblings', 'siblings')
put('siblings/src/failure.test.kova', '''test "a loose failure" {
    fail()
}

test "do not replay this test" {}
''')
put('siblings/src/sibling.kova', 'fn fail() {\n    panic("from a sibling")\n}\n')
first, err = invoke('test', '.', cwd=work / 'siblings', code=1)
assert not err and 'panic: from a sibling' in first
replay, = replay_commands(first)
ran = subprocess.run(['sh', '-c', replay], cwd=work / 'siblings', capture_output=True, text=True, timeout=30)
assert ran.returncode == 1 and not ran.stderr and 'panic: from a sibling' in ran.stdout, ran
assert 'do not replay this test' not in ran.stdout, ran

# A test path can select a module without making the test a build input.
root = manifest('quiet', 'quiet')
put('quiet/src/main.kova', 'fn helper() {}\n\nfn main() {}\n')
put('quiet/cmd/away/main.browser.kova', 'fn main() {}\n')
put('quiet/cmd/away/b.windos.test.kova', 'broken\n')
test = put('quiet/src/notes.gen.test.kova', 'test "helper" {\n    helper()\n}\n')
for command in ('build', 'run'):
    for target in ('.', '.', test):
        assert not invoke(command, target, cwd=root)[1]
assert not invoke('build', '--release', cwd=root)[1]
for command in ('check', 'test'):
    shown = ''.join(invoke(command, cwd=root, code=1))
    assert f'{test.name}:1:1: error[file-name]' in shown, shown

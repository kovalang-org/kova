"""Exercise executable receipts beside kept code, including plain builds without a reuse report."""
from concurrent.futures import ThreadPoolExecutor
import mmap
import os
import platform
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from executable import copy_executable  # noqa: E402

kova, work = str(Path(sys.argv[1]).absolute()), Path(sys.argv[2])
base = {name: value for name, value in os.environ.items() if not name.startswith('KOVA_') and name not in ('XDG_CACHE_HOME', 'CC')}
# The system's own drivers: with a compiler cache before them on the PATH, no unchanged build of a program with C is reused.
base |= {'PATH': '/usr/bin:/bin', 'LANG': 'C'}
CACHE = work / 'cache'
ON = {'XDG_CACHE_HOME': str(CACHE)}
FILES = 40
FOREIGN = 'linux-x86_64' if platform.machine() in ('aarch64', 'arm64') else 'linux-arm64'


def module(i, start=0):
    lines = [f'//! Part {i}.', '']
    for k in range(8):
        lines += [f'// Step {k} of part {i}, which nothing but the sum below has a use for.', f'fn step{k}(n: u32) u32 {{',
                  '    var all: u32 = n', f'    for j in 0..<{k + 3} {{', f'        all += u32(j) * {i + 1} + {start}', '    }',
                  '    return all', '}', '']
    lines += ['pub fn sum() u32 {', '    return ' + ' + '.join(f'step{k}({k})' for k in range(8)), '}', '']
    return '\n'.join(lines)


def package(at, files=FILES, c=False):
    main = ''.join(f'import big::part{i}\n' for i in range(files))
    write(at / 'kova.toml', 'name = "big"\nversion = "0.1.0"\n')
    for i in range(files):
        write(at / f'src/part{i}/part{i}.kova', module(i))
    total = ''.join(f'    sum += part{i}::sum()\n' for i in range(files))
    if c:
        write(at / 'c.h', '#define LIMIT 7\ntypedef struct pair { int a; int b; } pair;\n')
        write(at / 'src/limit/limit.kova', 'import c\n\npub fn limit() u32 {\n    var p = c::pair.zero()\n    p.b = c::LIMIT\n    return u32(p.b)\n}\n')
        main += 'import big::limit\n'
        total += '    sum += limit::limit()\n'
    write(at / 'src/big.kova', f'import std\nimport std::stdout\n{main}\nfn main(io: std::Io) !std::IoError {{\n    var sum: u32 = 0\n{total}'
          '    try stdout::print("${sum}\\n", io)\n}\n')
    write(at / 'src/big.test.kova', 'import std::testing\nimport big::part0\n\ntest "a sum" {\n    testing::expect(part0::sum() != 0)\n}\n')
    return at


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def run(at, *args, env=ON, code=0):
    ran = subprocess.run([kova, *args], cwd=at, env=base | env, capture_output=True, text=True, timeout=120)
    assert ran.returncode == code, (args, env, ran)
    return ran.stdout, ran.stderr


def kept(cache=CACHE):
    there = cache / 'kova/programs'
    return sorted(path.name for path in there.iterdir()) if there.is_dir() else []


def fresh():
    shutil.rmtree(CACHE, ignore_errors=True)


def linked(at, env=ON, flags=()):
    """How many definitions a build takes from what is kept."""
    err = run(at, 'build', *flags, '--out-dir=other', env=env | {'KOVA_INTERNAL_REUSE_REPORT': '1'})[1]
    said = [int(line.split()[2]) for line in err.splitlines() if line.startswith('reuse: linked ')]
    return said[-1]  # the clean build's, if one has to follow


def places():
    at = package(work / 'big')
    said = {args: run(at, *args, '--no-cache') for args in (('check',), ('build',), ('run',), ('test',))}
    assert kept() == [], kept()
    for args, count in zip(said, (1, 2, 2, 3)):  # `run` has the file of `build`
        assert run(at, *args) == said[args], (args, said[args])
        assert len(kept()) == count, (args, kept())
    names = kept()
    for args in said:
        out = run(at, *args)
        assert out == said[args] or args == ('test',) and out[0].startswith('cached  '), (args, out)
    assert kept() == names, 'an unchanged program wrote again'
    fresh()

    # The home alone names the place.
    home = work / 'home'
    home.mkdir()
    run(at, 'check', env={'HOME': str(home)})
    assert len(kept(home / '.cache')) == 1

    # What keeps nothing.
    small = package(work / 'small', files=4)
    alone = work / 'alone.kova'
    alone.write_text('fn main() {}\n\n' + ''.join(f'pub fn add_{i}(n: u32) u32 {{\n    return n + {i}\n}}\n\n' for i in range(3000)))
    for where, args, env in ((at, ('build',), {'KOVA_CACHE': '0'}), (at, ('check',), {'KOVA_CACHE_MIB': '0'}), (at, ('build', '--no-cache'), {}),
                             (at, ('check', '--no-cache'), {}), (at, ('test', '--no-cache'), {}), (at, ('build', '--release'), {}),
                             (small, ('check',), {}), (small, ('build',), {}), (small, ('test',), {}), (work, ('check', 'alone.kova'), {}),
                             (work, ('build', '--out-dir=out', 'alone.kova'), {})):
        run(where, *args, env=ON | env)
        assert kept() == [], (args, env, kept())

    # Where nothing can be kept the output is the same, and says nothing of it.
    file = work / 'file'
    file.write_text('')
    closed = work / 'closed'
    closed.mkdir()
    closed.chmod(0o500)
    others = work / 'others'
    (others / 'kova/programs').mkdir(parents=True)
    (others / 'kova/programs').chmod(0o500)
    for env in ({}, {'XDG_CACHE_HOME': str(file)}, {'XDG_CACHE_HOME': str(closed)}, {'XDG_CACHE_HOME': str(others)}):
        for args in (('check',), ('run',)):
            assert run(at, *args, env=env) == said[args], (env, args)
    others.joinpath('kova/programs').chmod(0o700)
    closed.chmod(0o700)
    fresh()


def projects():
    git = ['git', '-c', 'user.name=probe', '-c', 'user.email=probe@git.example']
    at = package(work / 'tree')
    write(at / '.gitignore', 'kova-out/\nother/\n')
    for args in (['init', '--quiet'], ['add', '--all'], ['commit', '--quiet', '-m', 'one'], ['worktree', 'add', '--quiet', '../second']):
        subprocess.run([*git, *args], cwd=at, check=True, env=base | {'GIT_CONFIG_GLOBAL': '/dev/null'})
    subprocess.run([*git, 'clone', '--quiet', at, work / 'clone'], check=True, env=base | {'GIT_CONFIG_GLOBAL': '/dev/null'})
    assert linked(at) == 0
    assert linked(work / 'second') > 0, 'worktrees of a repository share'
    assert linked(work / 'clone') == 0, 'a clone is another project'
    shutil.copytree(work / 'second/src', work / 'copy/src')
    shutil.copy(work / 'second/kova.toml', work / 'copy')
    assert linked(work / 'copy') == 0, 'a copy is another project'
    fresh()


def budget():
    first = package(work / 'one')
    run(first, 'build')
    name, = kept()
    size = (CACHE / 'kova/programs' / name).stat().st_size
    # Programs have a quarter of it. The fewest MiB with room for one such program have none for two.
    env = ON | {'KOVA_CACHE_MIB': str(4 * size // (1 << 20) + 1)}
    assert size < int(env['KOVA_CACHE_MIB']) * (1 << 20) // 4 < 2 * size, size
    run(package(work / 'two'), 'build', env=env)
    assert len(kept()) == 1 and kept() != [name], 'the one used last stays'
    fresh()


def large_file():
    at = package(work / 'large', files=2)
    part = at / 'src/part0/part0.kova'
    body = ''.join(f'pub fn add_{i}(n: u32) u32 {{\n    return n + {i}\n}}\n\n' for i in range(1, 1601))
    write(part, body + 'pub fn sum() u32 {\n    return add_1(1) + add_2(2)\n}\n')
    for command in ('check', 'build'):
        run(at, command)
    for count, route in [(1, 'slice:'), (-1, 'full: other: size before slicing')]:
        write(part, part.read_text().replace('n + ', 'n ^ ', count))
        for command in ('check', 'build'):
            out, err = run(at, command, env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'})
            assert 'reuse: ' + route in err, (command, err)
            said = out, re.sub('^reuse: .*\n', '', err, flags=re.M)
            product = at / 'kova-out/dev/big'
            if command == 'build':
                made = product.read_bytes()
            assert run(at, command, '--no-cache') == said, (command, said)
            if command == 'build':
                assert made == product.read_bytes(), route
    fresh()


def slice_work():
    # One caller and all its callee signatures exceed a fifth of the text, but the bodies stay put.
    at = work / 'slice'
    write(at / 'kova.toml', 'name = "big"\nversion = "0.1.0"\n')
    start, main = at / 'src/start.kova', at / 'src/main.kova'
    write(start, 'fn start(n: u32) u32 {\n    return n\n}\n')
    steps = range(450)
    body = '    var x: u32 = n\n' + '    x += 1\n' * 10 + '    return x\n'
    code = ''.join(f'fn step{i}(n: u32) u32 {{\n{body}}}\n\n' for i in steps)
    calls = ''.join(f'    x = step{i}(x)\n' for i in steps)
    code += f'fn total() u32 {{\n    var x: u32 = start(1)\n{calls}    return x\n}}\n\nfn main() u8 {{\n    return u8(total() % 10)\n}}\n'
    write(main, code)
    write(at / 'src/main.test.kova', 'import std::testing\n\ntest "sum" {\n    testing::expect(total() == 4501)\n}\n')

    def compare(route, code_route=None):
        for command in ('check', 'build', 'test'):
            out, err = run(at, command, env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'})
            expected = route if command == 'check' or not code_route else code_route
            assert 'reuse: ' + expected in err, (command, err)
            product = at / 'kova-out/dev/big'
            made = product.read_bytes() if command == 'build' else None
            assert told(run(at, command, '--no-cache')) == told((out, re.sub('^reuse: .*\n', '', err, flags=re.M)))
            if made is not None:
                assert made == product.read_bytes()

    # A small edit reaches most bodies through one constant. A build can keep the rest,
    # even though checking those bodies alone would exceed the first allowance.
    amount = at / 'src/amount.kova'
    write(amount, 'const AMOUNT: u32 = 1\n')
    code = code.replace('x += 1', 'x += AMOUNT', 2900)
    write(main, code)
    compare('full: none')
    write(amount, 'const AMOUNT: u32 = 2 - 1\n')
    compare('full: other: size', 'slice:')
    write(main, code + '// End.\n')
    compare('slice:')
    write(start, 'fn start(n: u64) u32 {\n    return u32(n)\n}\n')
    compare('slice:')
    # Code that only moved is kept too.
    moved = '// Moved.\n' + code
    write(main, moved)
    compare('slice:')
    moved = moved.replace('fn step225(', '// Middle.\nfn step225(')
    write(main, moved)
    compare('slice:')
    # A new binding makes the whole file a root, even for a check.
    write(main, 'import std::math\n\n' + moved.replace('start(1)', 'start(math::max(0, 1))'))
    compare('full: other: size before slicing')
    main.rename(main.with_name('all.kova'))
    compare('full: other: size before slicing')
    fresh()


def edit_beside_a_command():
    # The receipt of the first build is asked first, and has read the sources by then: they are still the user's.
    at = package(work / 'command', files=2)
    write(at / 'src/big.kova', 'import big::part0\n\npub fn sum() u32 {\n    return part0::sum()\n}\n')
    write(at / 'cmd/tool/main.kova', 'import std\nimport std::stdout\nimport big\n\nfn main(io: std::Io) !std::IoError {\n'
          '    try stdout::print("${big::sum()}\\n", io)\n}\n')
    write(at / 'src/pad.kova', '// ' + 'a' * 70000 + '\n')
    run(at, 'build', 'cmd/tool')
    part = at / 'src/part0/part0.kova'
    write(part, part.read_text().replace('    return all\n', '    return   all\n', 1))
    said = run(at, 'build', 'cmd/tool')
    assert 'formatted  src/part0/part0.kova' in said[1] and 'return   all' not in part.read_text(), said

    def compare(exports, route, error=False):
        write(at / 'kova.toml', f'name = "big"\nversion = "0.1.0"\npublic = [{exports}]\n')
        out, err = run(at, 'build', 'cmd/tool', env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'}, code=int(error))
        assert 'reuse: ' + route in err, err
        product = at / 'kova-out/dev/tool'
        made = product.read_bytes() if not error else None
        messages = out, re.sub('^reuse: .*\n', '', err, flags=re.M)
        assert run(at, 'build', '--no-cache', 'cmd/tool', code=int(error)) == messages, messages
        if error:
            assert 'private-module' in err and 'big::part1' in err, err
        else:
            assert made == product.read_bytes()

    # A new private import must suggest even the new export outside the slice.
    command = at / 'cmd/tool/main.kova'
    original = command.read_text()
    write(command, original.replace('import big\n', 'import big\nimport big::part0\n').replace('big::sum()', 'big::sum() + part0::sum()'))
    compare('"part1"', 'slice:', error=True)
    write(command, original)
    # The command doesn't import part0 directly, but big does. Only part1 is outside the build.
    compare('"part1"', 'slice:')
    compare('"part0", "part1"', 'full: context')
    # Adding a first ordinary source removes a test-only module from the command's table.
    write(at / 'src/extra/extra.test.kova', 'test "unused" {}\n')
    compare('"part0", "part1", "extra"', 'full: context')
    write(at / 'src/extra/extra.kova', 'pub const ONE: u32 = 1\n')
    compare('"part0", "part1", "extra"', 'slice:')
    write(at / 'cmd/tool/main.kova', 'import big::part0\n\nfn main() u8 {\n    return u8(part0::sum() % 10)\n}\n')
    write(at / 'src/part0/pad.kova', '// ' + 'a' * 70000 + '\n')
    compare('"part1"', 'full: context', error=True)
    fresh()


def unlinked_calls():
    # A field name brings a callback into the slice, though nothing took its address.
    # Its calls are in the index but not in the code of the first executable.
    at = package(work / 'unlinked', c=True)
    part = at / 'src/limit/state.kova'
    # Another callback isn't in the slice. Following it would exceed the size limit.
    write(at / 'src/limit/idle.kova', 'pub c fn idle(x: u32) u32 {\n    return unused(x)\n}\n\n'
          'fn unused(x: u32) u32 {\n' + '    // padding\n' * 16000 + '    return x\n}\n')
    write(at / 'src/limit/callback.kova', 'pub c fn tick(x: u32) u32 {\n    return first(x)\n}\n\n'
          'fn first(x: u32) u32 {\n    return last(x)\n}\n\nfn last(x: u32) u32 {\n    return x + 1\n}\n')
    write(at / 'src/limit/limit.kova', 'import c\n\npub fn limit() u32 {\n    return state() + c::LIMIT\n}\n')
    write(part, 'struct State {\n    tick: u32,\n}\n\nfn state() u32 {\n    return State{ tick: 7 }.tick\n}\n')
    run(at, 'build')
    write(part, part.read_text().replace('7', '8'))
    _, err = run(at, 'build', env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'})
    assert 'reuse: round' not in err and re.search(r'reuse: linked [1-9]', err), err
    run(at, 'build', '--no-cache', '--out-dir=clean')
    assert (at / 'clean/big').read_bytes() == (at / 'kova-out/dev/big').read_bytes()
    fresh()


def cached_diagnostic():
    # The body cache knows where the functions end, not which names a fix can unqualify.
    at = work / 'diagnostic'
    write(at / 'kova.toml', 'name = "app"\nversion = "0.1.0"\n')
    write(at / 'src/model.kova', 'fn count() u8 {\n    return 0\n}\n')
    main, more = at / 'src/main.kova', at / 'src/more.kova'
    functions = [f'pub fn step_{i}(x: u32) u32 {{\n    return x + {i}\n}}\n' for i in range(1520)]
    first = 'fn main() u8 {\n    return count()\n}\n\n' + '\n'.join(functions[:120])
    rest = '\n'.join(functions[120:])
    for command in ('check', 'build'):
        write(main, first)
        write(more, rest)
        run(at, command)
        write(main, 'import app::model\n\n' + first.replace('count()', 'model::count()'))
        write(more, rest.replace('x + ', 'x ^ ', 1))
        run(at, command, code=1)
        write(more, rest.replace('x + ', 'x ^ '))
        out, err = run(at, command, code=1, env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'})
        assert 'reuse: full: other: size before slicing' in err, (command, err)
        clean = run(at, command, '--no-cache', code=1)
        assert 'sibling-import' in ''.join(clean), clean
        assert (out, re.sub('^reuse: .*\n', '', err, flags=re.M)) == clean, (command, out, err, clean)
        fresh()


def side_by_side(c, target=''):
    """Each state is built as a user would, and again, and clean. The first two must be the third, whatever was built before."""
    at = package(work / f'edits-{c}{target}', c=c)
    to = [f'--target={target}'] if target else []

    part, other, big = (at / f'src/{name}.kova' for name in ('part3/part3', 'part5/part5', 'big'))
    texts = {path: path.read_text() for path in (part, other, big)}
    folder = at / 'kova-out' / target / 'dev'
    product = folder / 'big'  # Only native builds here reuse an executable.
    reused = 0

    def outputs(directory):
        return {path.name: path.read_bytes() for path in directory.iterdir()}

    def state(what):
        nonlocal reused
        clean = run(at, 'build', *to, '--no-cache', '--out-dir=clean')
        want = outputs(at / 'clean')
        for again in (False, True):
            time.sleep(.15)  # a file as young as that isn't trusted to be unchanged
            before = product.stat().st_mtime_ns if product.exists() else None
            said = run(at, 'build', *to)
            assert said[1] == clean[1], (what, said, clean)
            assert outputs(folder) == want, (what, again, 'other bytes than a clean build')
            reused += again and before is not None and before == product.stat().st_mtime_ns
        shutil.rmtree(at / 'clean')

    state('first')
    part.write_text(module(3, 5))
    state('a body')
    other.write_text(module(5, 6))
    state('another body, on kept code')
    other.write_text(texts[other])
    state('that one back')
    if c:
        (at / 'c.h').write_text('#define LIMIT 9\ntypedef struct pair { int a; int b; } pair;\n')
        state('a constant of the header, which only an unedited file uses')
        part.write_text(module(3, 8))
        state('a body after it')
        (at / 'c.h').write_text('#define LIMIT 9\ntypedef struct pair { long a; int c; int b; } pair;\n')
        state('a layout of the header')
    write(at / 'src/part3/more.kova', 'pub fn more() u32 {\n    return 1\n}\n')
    state('a file more')
    (at / 'src/part3/more.kova').unlink()
    state('and gone')
    part.write_text(module(3, 5).replace('var all: u32 = n', 'let unused: u32 = n\n    var all: u32 = n', 1))
    state('a warning')
    other.write_text(module(5, 6))
    state('a body beside the warning')
    # The build after a header changed is a clean one, but the one after that has what it keeps.
    if sys.platform == 'linux' and not target:
        assert reused, 'no unchanged build was reused'
    assert linked(at, flags=to) > 0
    if target:
        part.write_text(module(3, 5))
        # Neither machine's code is ever the other's, nor is a release's or a checked heap's.
        for flags in ([], ['--release'], ['--internal-checked-heap'], to, [*to, '--release'], [*to, '--internal-checked-heap'], []):
            run(at, 'build', *flags, '--no-cache', '--out-dir=clean')
            run(at, 'build', *flags, '--out-dir=kept')
            assert outputs(at / 'kept') == outputs(at / 'clean'), flags
            for out in 'kept', 'clean':
                shutil.rmtree(at / out)
    fresh()


def cross_c():
    """Whether this machine has what compiles and links C for another Linux."""
    return all(shutil.which(tool, path=base['PATH']) for tool in ('clang', 'ld.lld'))


def rests_on(at):
    """A program that shows all that a build can rest on, each part with a test of what it is at first."""
    app, dep = package(at / 'app'), at / 'dep'
    write(dep / 'kova.toml', 'name = "dep"\nversion = "0.1.0"\n\n[c]\nsources = ["vendor/heavy.c"]\n')
    write(dep / 'c.h', '#define WEIGHT 5\nunsigned heavy(void);\n')
    write(dep / 'vendor/heavy.c', '#include "../more/heavy.h"\nunsigned heavy(void) { return HEAVY + 1; }\n')
    write(dep / 'more/heavy.h', '#define HEAVY 50\n')
    write(dep / 'src/dep.kova', 'import c\n\npub fn weight() u32 {\n    return c::WEIGHT\n}\n\npub fn plain() u32 {\n    return 6\n}\n'
          '\n#c(never_blocks)\npub fn heavy() u32 {\n    return c::heavy()\n}\n')
    for name in 'ab':
        write(at / name / 'outside.h', f'#define OUTSIDE {ord(name)}\n')
    write(app / 'kova.toml', 'name = "big"\nversion = "0.1.0"\n\n[deps]\ndep = { path = "../dep" }\n\n[c]\nsources = ["vendor/part.c"]\n')
    write(app / 'c.h', '#include "vendor/part.h"\n#include <outside.h>\n#define LIMIT 7\n')
    write(app / 'vendor/part.h', '#define SHARED 3\nunsigned part(void);\nunsigned flagged(void);\n')
    write(app / 'vendor/part.c', '#include "part.h"\n#ifndef FLAG\n#define FLAG 1\n#endif\nunsigned part(void) { return 10 + SHARED; }\nunsigned flagged(void) { return FLAG; }\n')
    values = {'limit': ('c::LIMIT', 7), 'shared': ('c::SHARED', 3), 'outside': ('c::OUTSIDE', ord('a')), 'part': ('c::part()', 13),
              'flagged': ('c::flagged()', 1), 'weight': ('dep::weight()', 5), 'plain': ('dep::plain()', 6),
              'heavy': ('dep::heavy()', 51)}
    write(app / 'src/shown/shown.kova', 'import c\nimport dep\n' + ''.join(f'\n{"#c(never_blocks)" + chr(10) if value.endswith("()") and value.startswith("c") else ""}pub fn {name}() u32 {{\n    return {value}\n}}\n' for name, (value, _) in values.items()))
    write(app / 'src/shown/shown.test.kova', 'import std::testing\n' + ''.join(
        f'\ntest "{name}" {{\n    testing::expect({name}() == {value})\n}}\n' for name, (_, value) in values.items()))
    main = app / 'src/big.kova'
    text = main.read_text().replace('import big::part0\n', 'import big::kova_toml\nimport big::part0\n').replace('import big::part39\n', 'import big::part39\nimport big::shown\n')
    write(main, text.replace('${sum}', '${sum} ${kova_toml::VERSION} ' + ' '.join(f'${{shown::{name}()}}' for name in values)))
    return app


def told(said):
    """A test that was kept says `cached`, and the last line counts those. The clean build is made elsewhere."""
    said = [re.sub('^(clean|kova-out/(dev|release))/', '', text, flags=re.M) for text in said]
    return tuple(re.sub(r', \d+ cached$', '', re.sub('^cached  ', 'pass  ', text, flags=re.M), flags=re.M) for text in said)


class Same:
    """Asks each command twice for the state that `app` is in; each time it is to say and make what a clean one does."""

    def __init__(self, app, commands=('check', 'build', 'run', 'test')):
        self.app, self.commands, self.turn, self.seen, self.reused = app, commands, 0, set(), 0

    def state(self, what, env, flags=(), fails=False):
        """Whether the program says what it never said before."""
        app, at = self.app, self.turn % len(self.commands)
        self.turn += 1
        commands = self.commands[at:] + self.commands[:at]
        product = app / ('kova-out/release/big' if '--release' in flags else 'kova-out/dev/big')
        tried(app, 'check', '--no-cache', env=env)  # formats what this wrote
        clean = {command: tried(app, command, '--no-cache', *(['--out-dir=clean'] if command == 'build' else []), *flags, env=env)
                 for command in commands}
        assert (clean['build'][0] != 0) == fails, (what, clean)
        want = None if fails else (app / 'clean/big').read_bytes()
        shutil.rmtree(app / 'clean', ignore_errors=True)
        time.sleep(.15)  # a file as young as that isn't trusted to be unchanged
        for again in (False, True):
            for command in commands:
                before = product.stat().st_mtime_ns if product.exists() else None
                code, *said = tried(app, command, *flags, env=env)
                assert (code, told(said)) == (clean[command][0], told(clean[command][1:])), (what, command, again, code, said, clean[command])
                if command == 'build' and not fails:
                    assert product.read_bytes() == want, (what, again, 'other bytes than a clean build')
                    self.reused += not flags and product.stat().st_mtime_ns == before
            time.sleep(.15)
        if 'run' not in clean:  # the bytes of the program are compared
            return False
        new = clean['run'][1] not in self.seen
        self.seen.add(clean['run'][1])
        return new


class Commands(Same):
    """Each command says and makes what a clean one does, whatever a program that shows all it rests on is changed to."""

    def __init__(self):
        self.at = work / 'rests'
        self.plain = ON | {'CPATH': str(self.at / 'a')}
        super().__init__(rests_on(self.at))
        self.sees('first')

    def sees(self, what, env=None, flags=(), new=False):
        assert self.state(what, env or self.plain, flags) or not new, (what, 'nothing shows it')

    def end(self):
        assert kept()
        if sys.platform == 'linux':
            assert self.reused >= self.turn // 2, (self.reused, self.turn, 'unchanged builds are to be reused')
        fresh()


def embeds():
    """Only the embedded byte changes; it supplies a constant and can make the header invalid."""
    cc = shutil.which('clang', path=base['PATH']) or 'cc'
    macros = subprocess.run([cc, '-E', '-'], input='#ifndef __has_embed\nno_embed\n#endif\n', env=base, capture_output=True, text=True, check=True)
    supported = 'no_embed' not in macros.stdout
    app = package(work / 'embed', c=True)
    if not supported:
        run(app, 'build')  # keep a successful build before introducing #embed
        assert kept()
    data = app / 'bytes'
    write(data, 'ABC')
    write(app / 'c.h', '''typedef struct pair { int a; int b; } pair;
enum { FIRST =
#embed "bytes" limit(1)
};
#define LIMIT (FIRST)
_Static_assert(FIRST != 67, "bad byte");
''')
    write(app / 'src/limit/limit.test.kova', 'import std::testing\n\ntest "first byte" {\n    testing::expect(limit() == 65)\n}\n')
    run(app, 'check')
    report = run(app, 'check', env=ON | {'KOVA_INTERNAL_REUSE_REPORT': '1'})[1]
    assert 'reuse: slice:' in report and 'reuse: full:' not in report, report
    if not supported:
        for flags in (('--no-cache',), (), ()):
            err = run(app, 'build', *flags, code=1)[1]
            assert 'c.h:3:' in err and 'invalid preprocessing directive' in err and '#embed' in err, err
            assert 'Clang 19' in err and 'GCC 15' in err, err
            assert 'c-disagree' not in err and 'bug in kova' not in err, err
    else:
        time.sleep(.15)
        run(app, 'build')
        product = app / 'kova-out/dev/big'
        before = product.stat().st_mtime_ns
        time.sleep(.15)
        run(app, 'build')
        if sys.platform == 'linux':
            assert product.stat().st_mtime_ns == before, 'rebuilt unchanged embed'
        first = run(app, 'run')[0]
        run(app, 'test')
        write(data, 'BBC')
        run(app, 'build')
        assert product.stat().st_mtime_ns != before
        assert int(run(app, 'run')[0]) == int(first) + 1
        run(app, 'test', code=1)
    write(data, 'CBC')
    for command in ('check', 'build', 'run', 'test'):
        said = run(app, command, code=1)
        assert 'bad byte' in ''.join(said), (command, said)


def changed_files():
    """After each change to what the program rests on, the one before it undone."""
    same = Commands()
    at, app, state = same.at, same.app, same.sees
    changes = {
        'a C source': (app / 'vendor/part.c', '10 +', '20 +'),
        'a header of the C source and of c.h': (app / 'vendor/part.h', 'SHARED 3', 'SHARED 4'),
        'c.h': (app / 'c.h', 'LIMIT 7', 'LIMIT 8'),
        'a header outside the package': (at / 'a/outside.h', 'OUTSIDE 97', 'OUTSIDE 99'),
        "a dependency's file": (at / 'dep/src/dep.kova', 'return 6', 'return 9'),
        "a dependency's c.h": (at / 'dep/c.h', 'WEIGHT 5', 'WEIGHT 9'),
        "a dependency's C source": (at / 'dep/vendor/heavy.c', '+ 1', '+ 2'),
        'a header of that': (at / 'dep/more/heavy.h', '50', '60'),
        'the version in kova.toml': (app / 'kova.toml', '0.1.0', '0.2.0'),
        'a body': (app / 'src/part3/part3.kova', '* 4 + 0', '* 4 + 1'),
    }
    for what, (path, old, new) in changes.items():
        text = path.read_text()
        assert old in text, what
        path.write_text(text.replace(old, new))
        state(what, new=True)
        path.write_text(text)  # the next state shows whether that is seen, too
    state('as at first')
    same.end()


def linked_inputs():
    """The compiler still opens the same files, but a package fetch drops the link."""
    if sys.platform != 'linux':
        return
    for cc in ('gcc', 'clang'):
        if not shutil.which(cc, path=base['PATH']):
            continue
        env = ON | {'CC': cc}
        for name, message in [('v', 'is below the link `v`'), ('v/p.h', 'includes `v/p.h`, a link')]:
            app = work / cc / Path(name).name
            write(app / 'kova.toml', 'name = "big"\nversion = "0.1.0"\n\n[c]\nsources = ["v/a.c"]\n')
            write(app / 'src/big.kova', 'import c\n\n#c(never_blocks)\nfn main() u8 {\n    return u8(c::part())\n}\n')
            write(app / 'c.h', 'unsigned part(void);\n')
            write(app / 'v/a.c', '#include "p.h"\nunsigned part(void) { return VALUE; }\n')
            write(app / 'v/p.h', '#define VALUE 0\n')
            (app / 'r').mkdir()  # Moving the header must not change the package root.
            product = app / 'kova-out/dev/big'
            run(app, 'build', env=env)
            for _ in range(4):  # A discarded trace can leave no receipt.
                before = product.stat().st_ino
                run(app, 'build', env=env)
                if product.stat().st_ino == before:
                    break
            else:
                raise AssertionError((cc, name, 'no receipt hit'))
            # A change beside an input does not change the input's name.
            for parent in (app, app / 'v'):
                swap = parent / '.swap'
                swap.touch()
                swap.unlink()
            run(app, 'build', env=env)
            assert product.stat().st_ino == before, (cc, name, 'unrelated change')
            path = app / name
            path.symlink_to(path.rename(app / 'r' / path.name))
            cached = tried(app, 'build', env=env)
            clean = tried(app, 'build', '--no-cache', env=env)
            assert clean[0] == 1 and 'error[c-left-out]' in clean[2] and message in clean[2], clean
            assert cached == clean, (cc, name, cached, clean)


def changed_program():
    """What the program is made of, the environment, and what lies at the output's place."""
    same = Commands()
    at, app, plain, state = same.at, same.app, same.plain, same.sees
    product = app / 'kova-out/dev/big'
    toml = (app / 'kova.toml').read_text()
    write(app / 'vendor/more.c', 'unsigned more(void) { return 1; }\n')
    write(app / 'kova.toml', toml.replace('"vendor/part.c"', '"vendor/part.c", "vendor/more.c"'))
    state('a C source more')
    write(app / 'kova.toml', toml)
    state('and gone')
    write(app / 'src/more/more.kova', 'pub fn more() u32 {\n    return 1\n}\n')
    state('a module more')
    shutil.rmtree(app / 'src/more')
    state('and gone')
    write(app / 'src/part2/more.test.kova', 'import std::testing\n\ntest "more" {\n    testing::expect(sum() == 0)\n}\n')
    state('a test that fails')
    (app / 'src/part2/more.test.kova').unlink()
    state('and gone')
    for what, env in {'a flag of the C compiler': plain | {'CC': 'cc -DFLAG=2'}, 'where headers are': plain | {'CPATH': str(at / 'b')}}.items():
        state(what, env, new=True)
    state('another C compiler', plain | {'CC': 'cc'})
    state('as at first')
    state('release', flags=('--release',))
    state('and dev again')

    # What lies at the output's place is not what was built.
    want = product.read_bytes()
    for what, change in {'deleted': product.unlink, 'replaced': lambda: replace(product, b'#!/bin/sh\necho other\n'),
                         'changed in place, as long and as old': lambda: patched(product)}.items():
        for command in ('build', 'run'):
            change()
            time.sleep(.15)
            tried(app, command, env=plain)
            assert command == 'run' or product.read_bytes() == want, (what, command)
            assert tried(app, 'run', env=plain)[1] in same.seen, (what, command)
            run(app, 'build', env=plain)
    run(app, 'build', '--out-dir=elsewhere', env=plain)
    assert (app / 'elsewhere/big').read_bytes() == want
    write(app / 'src/part3/part3.kova', module(3, 2))
    run(app, 'build', '--out-dir=elsewhere', env=plain)
    assert (app / 'elsewhere/big').read_bytes() != want and product.read_bytes() == want
    state('a body, first built to another place')
    same.end()


def tried(at, *args, env):
    ran = subprocess.run([kova, *args], cwd=at, env=base | env, capture_output=True, text=True, timeout=120)
    return ran.returncode, ran.stdout, ran.stderr


def replace(path, data):
    path.unlink()
    copy_executable(data, path)


def patched(path):
    was = path.stat()
    with path.open('r+b') as file:
        file.seek(was.st_size // 2)
        byte = file.read(1)
        file.seek(was.st_size // 2)
        file.write(bytes([byte[0] ^ 1]))
    os.utime(path, ns=(was.st_atime_ns, was.st_mtime_ns))


def linker():
    """A new search result matters even when neither the command nor any old input changed."""
    lld = shutil.which('ld.lld', path=base['PATH'])
    if sys.platform != 'linux' or not lld:
        return
    app = package(work / 'link', files=1, c=True)
    write(app / 'kova.toml', (app / 'kova.toml').read_text() + '\n[c]\nlibs = ["weight"]\n')
    write(app / 'c.h', 'unsigned weight(void);\n')
    write(app / 'src/limit/limit.kova', 'import c\n\n#c(never_blocks)\npub fn limit() u32 {\n    return c::weight()\n}\n')
    run(app, 'check')
    early, late = work / 'early', work / 'late'

    def library(directory, value):
        directory.mkdir(exist_ok=True)
        obj = directory / 'weight.o'
        subprocess.run(['cc', '-x', 'c', '-c', '-', '-o', obj], env=base, check=True,
                       text=True, input=f'unsigned weight(void) {{ return {value}; }}')
        subprocess.run(['ar', 'rcs', directory / 'libweight.a', obj], env=base, check=True)

    def receipts():
        # Only the executable receipt records the linker's library lookups.
        # A changed library replaces the receipt at the same key by rename.
        return {(p, p.stat().st_ino) for p in (CACHE / 'kova/store-v1').glob('??/*')
                if b'libweight.' in p.read_bytes()}

    def state(cc, release=False, reuse=True, path=base['PATH'], more={}):
        env = ON | {'CC': cc, 'PATH': path} | more
        args = ('build', '--release') if release else ('build',)
        product = app / ('kova-out/release/big' if release else 'kova-out/dev/big')
        clean = tried(app, *args, '--no-cache', '--out-dir=clean', env=env)
        assert clean[0] == 0, (cc, clean)
        want = (app / 'clean/big').read_bytes()

        def build(hit):
            before = product.stat().st_ino if product.exists() else None
            said = run(app, *args, env=env)
            assert (product.stat().st_ino == before) == hit, (cc, path, release, hit, said)
            assert product.read_bytes() == want, (cc, 'different from clean')

        old = receipts()
        build(False)
        # A successful link can leave no receipt if a worker exits during
        # observation. Require a hit immediately after a recorded link, not
        # after a sleep: waiting cannot complete a discarded trace. Hosted
        # arm64 has lost two in a row.
        for _ in range(4):
            if not reuse or receipts() - old:
                break
            build(False)
        assert not reuse or receipts() - old, (cc, 'no link receipt')
        build(reuse)
        return want

    library(late, 1)
    words = f'-fuse-ld=lld -L{late}'
    state(f'cc {words}')
    state(f'cc {words}', release=True)
    if shutil.which('clang', path=base['PATH']):
        # Clang can prefer a target-prefixed name even to ld.lld beside itself.
        search = f"{work}:{base['PATH']}"
        state(f'clang {words}', path=search)
        triple = subprocess.check_output(['clang', '-dumpmachine'], env=base, text=True).strip()
        earlier = work / f'{triple}-ld.lld'
        copy_executable(lld, earlier)
        chosen = subprocess.check_output(['clang', '-print-prog-name=ld.lld'], env=base | {'PATH': search}, text=True)
        if chosen.strip() == str(earlier):
            state(f'clang {words}', path=search, reuse=False)
        # The default linker can be target-prefixed too. A binary wrapper
        # can use shell bookkeeping that the system linker doesn't read.
        default = work / f'{triple}-ld'
        subprocess.run(['cc', '-x', 'c', '-', '-o', default], env=base, check=True, text=True, input='''
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (getenv("OLDPWD") && !strcmp(getenv("OLDPWD"), "/reject")) return 17;
    execv("/usr/bin/ld", argv);
    return 1;
}
''')
        chosen = subprocess.check_output(['clang', '-print-prog-name=ld'], env=base | {'PATH': search}, text=True)
        if chosen.strip() == str(default):
            env = ON | {'CC': f'clang -L{late}', 'PATH': search, 'OLDPWD': '/allow'}
            run(app, 'build', env=env)
            env['OLDPWD'] = '/reject'
            clean = tried(app, 'build', '--no-cache', env=env)
            assert clean[0] != 0 and tried(app, 'build', env=env) == clean, clean
    # A program whose library is outside the system's directories runs with this set, and is built so too. The last,
    # empty entry is the working directory. The linker's own loader looks there: a library that appears is seen.
    aside = work / 'aside'
    aside.mkdir()
    private = {'LD_LIBRARY_PATH': f'{aside}:'}
    for cc in (f'gcc -L{late}', f'gcc {words}'):
        state(cc, more=private)
    needed = subprocess.check_output(['ldd', shutil.which('ld', path=base['PATH'])], env=base, text=True)
    name, found = re.search(r'(libz\S*|libbfd\S*) => (\S+)', needed).groups()
    local = aside / name
    shutil.copy(found, local)
    state(f'gcc -L{late}', more=private)
    # Change the file without changing what the loader maps.
    with local.open('ab') as file:
        file.write(b'padding')
    state(f'gcc -L{late}', more=private)
    local.unlink()
    state(f'gcc -L{late}', more=private)
    state(f'gcc -L{late}', more={'LD_PRELOAD': found}, reuse=False)
    both = f'gcc -fuse-ld=lld -L{early} -L{late}'
    one = state(both)
    early.mkdir()
    assert state(both) == one
    archive = late / 'libweight.a'
    old = archive.stat()
    library(late, 2)
    os.utime(archive, ns=(old.st_atime_ns, old.st_mtime_ns))
    two = state(both)
    assert two != one
    library(early, 3)
    three = state(both)
    assert three != two
    # A new .so takes precedence over an existing .a. The .so can itself be
    # a linker script, and the input it names can change without a script edit.
    script = early / 'libweight.so'
    member = late / 'member.o'
    member.symlink_to(late / 'weight.o')
    write(script, f'INPUT("{member}")\n')
    assert state(both) == two
    member.unlink()
    member.symlink_to(early / 'weight.o')
    assert state(both) == three
    for want in zip(mapped(script, b'member.o', b'weight.o'), (two, three)):
        assert state(both) == want[1]
    script.unlink()
    assert state(f'gcc {words} -L{early}') == two
    assert state(f'gcc {words}') == two
    # A library can be larger than any header the C reader digests.
    large = work / 'large'
    library(large, 2)
    with (large / 'padding').open('wb') as file:
        file.truncate(65 << 20)
    subprocess.run(['ar', 'q', large / 'libweight.a', large / 'padding'], env=base, check=True, capture_output=True)
    state(f'gcc -L{large}')
    shutil.rmtree(large)
    state(f'gcc {words} -DOTHER', reuse=False)
    state(f'gcc -L{late}')
    state(f'gcc -L{late} -L{early}')
    wrapper = work / 'cc'
    write(wrapper, '#!/bin/sh\nexec gcc "$@"\n')
    wrapper.chmod(0o755)
    state(f'{wrapper} {words}', reuse=False)
    # A bare cc can be the same wrapper. Changing PATH isn't necessary to shadow it.
    drivers = work / 'drivers'
    drivers.mkdir()
    search = f'{drivers}:{base["PATH"]}'
    state(f'cc -L{late}', path=search)
    (drivers / 'cc').symlink_to(wrapper)
    state(f'cc -L{late}', path=search, reuse=False)
    _, report = run(app, 'build', env=ON | {'CC': f'cc -L{late}', 'PATH': search, 'KOVA_INTERNAL_REUSE_REPORT': '1'})
    assert f'cannot verify system tools for {drivers}/cc' in report, report

    # Restrict GCC's PATH without replacing the driver. The first linker is a
    # link to the installed binary; copies at other paths aren't trusted tools.
    first, last = work / 'first', work / 'last'
    first.mkdir()
    last.mkdir()
    for tool in ('as', 'ld', 'ld.lld'):
        (last / tool).symlink_to(shutil.which(tool, path=base['PATH']))
    path = f'{first}:{last}'
    cc = f'/usr/bin/gcc {words}'
    state(cc, path=path)
    shadow = first / 'ld.lld'
    copy_executable(lld, shadow)
    state(cc, path=path, reuse=False)
    # A wrapper can depend on running unobserved. Checking its name after
    # the link would prevent reuse but would still break this build.
    replace(shadow, b'#!/bin/sh\nif /usr/bin/grep -q "^TracerPid:[[:space:]]*[1-9]" /proc/$$/status; then exit 23; fi\n'
                    + f'exec "{lld}" "$@"\n'.encode())
    state(cc, path=path, reuse=False)
    # Only the unobserved attempt may run the wrapper or report diagnostics.
    log = work / 'calls'
    replace(shadow, f'#!/bin/sh\necho "$TMPDIR" >> "{log}"\necho refused >&2\nexit 19\n'.encode())
    env = ON | {'CC': cc, 'PATH': path, 'TMPDIR': str(work)}
    clean = tried(app, 'build', '--no-cache', env=env)
    assert clean[0] and clean[2].count('refused') == 1, clean
    assert tried(app, 'build', env=env) == clean
    assert log.read_text().splitlines() == [str(work)] * 2
    shadow.unlink()
    selected = last / 'ld.lld'
    replace(selected, lld)
    state(cc, path=path, reuse=False)
    selected.unlink()
    clean = tried(app, 'build', '--no-cache', '--out-dir=clean', env=env)
    actual = tried(app, 'build', env=env)
    assert clean[0] == actual[0], (clean, actual)
    if clean[0]:
        assert clean[2] == actual[2], (clean, actual)
    else:
        assert (app / 'clean/big').read_bytes() == (app / 'kova-out/dev/big').read_bytes()

    # An explicit clang builds std's C from source, including the checksum helper.
    if shutil.which('clang', path=base['PATH']):
        write(app / 'src/limit/limit.kova', 'import c\nimport std::checksum\n\n#c(never_blocks)\npub fn limit() u32 {\n'
              '    return c::weight() ^ checksum::crc32c("sample")\n}\n')
        run(app, 'check')
        state(f'clang {words}')
        # Unlike the checksum helper, crypto includes preprocessed assembly. Clang writes an
        # intermediate even with -pipe. The result must still match an unobserved compile.
        write(app / 'src/limit/limit.kova', 'import c\nimport std::crypto\n\n#c(never_blocks)\npub fn limit() u32 {\n'
              '    return c::weight() ^ u32(crypto::sha256("sample")[0])\n}\n')
        run(app, 'check')
        state('clang', more={'LIBRARY_PATH': str(late)})
        state(f'clang {words}', release=True)


def mapped(path, old, new):
    """Changes bytes through a shared mapping. The second write to a dirty page can leave both timestamps as they were."""
    with path.open('r+b') as file, mmap.mmap(file.fileno(), 0) as data:
        at = data.find(old)
        assert at >= 0 and len(old) == len(new), (path, old)
        data[at:at + len(old)] = new
        yield
        data[at:at + len(old)] = old
        yield


def mapped_inputs():
    """A file whose bytes change under an unchanged stamp, wherever the C compiler or the header reader found it."""
    if sys.platform != 'linux':
        return
    app, outside = package(work / 'mapped', c=True), work / 'mapped-outside'
    write(app / 'kova.toml', (app / 'kova.toml').read_text() + '\n[c]\nsources = ["part.c"]\n')
    write(app / 'c.h', '#include <constant.h>\n#define LIMIT 7\nunsigned part(void);\n')
    write(app / 'part.c', '#include <compiled.h>\nunsigned part(void) { return COMPILED; }\n')
    write(outside / 'constant.h', '#define CONSTANT 11\n')
    write(outside / 'compiled.h', '#define COMPILED 11\n')
    write(app / 'src/limit/limit.kova', 'import c\n\n#c(never_blocks)\npub fn limit() u32 {\n    return c::LIMIT * 10_000 + c::CONSTANT * 100 + c::part()\n}\n')
    write(app / 'src/limit/limit.test.kova', 'import std::testing\n\ntest "as at first" {\n    testing::expect(limit() == 71111)\n}\n')
    run(app, 'check', env=ON | {'CPATH': str(outside)})
    product = app / 'kova-out/dev/big'
    for cc in filter(lambda cc: shutil.which(cc, path=base['PATH']), ('gcc', 'clang')):
        env = ON | {'CC': cc, 'CPATH': str(outside)}

        def state():
            time.sleep(.15)  # a file as young as that isn't trusted to be unchanged
            clean, kept_test = (tried(app, 'test', *flags, env=env) for flags in (('--no-cache',), ()))
            assert (kept_test[0], told(kept_test[1:])) == (clean[0], told(clean[1:])), (cc, path, kept_test, clean)
            run(app, 'build', '--no-cache', '--out-dir=clean', env=env)
            run(app, 'build', env=env)
            assert product.read_bytes() == (app / 'clean/big').read_bytes(), (cc, path, 'an old program')

        for path, old, new in ((outside / 'compiled.h', b'11', b'22'), (outside / 'constant.h', b'11', b'22'), (app / 'c.h', b'7', b'8')):
            state()
            for _ in mapped(path, old, new):
                state()
        time.sleep(.15)
        before = product.stat().st_ino
        run(app, 'build', env=env)
        assert product.stat().st_ino == before, (cc, 'an unchanged build is to be reused')


def release_program():
    """A native release can skip the build, never the diagnostics or the output check."""
    if sys.platform != 'linux':
        return
    app = package(work / 'release', files=1, c=True)
    body = app / 'src/limit/limit.kova'
    header = app / 'c.h'
    write(header, header.read_text() + 'static inline int extra(void) { return 1; }\n')
    write(body, body.read_text().replace('pub fn limit', '#c(thread_bound)\npub fn limit').replace('u32(p.b)', 'u32(p.b + c::extra())'))
    run(app, 'check')  # format the generated inputs
    native = 'linux-arm64' if FOREIGN == 'linux-x86_64' else 'linux-x86_64'
    args = ('build', '--release')
    product = app / 'kova-out/release/big'

    def build(hit, env=ON):
        before = product.stat().st_mtime_ns if product.exists() else None
        time.sleep(.15)
        said = run(app, *args, env=env)
        assert (product.stat().st_mtime_ns == before) == hit, (args, hit, said)
        return said

    first = build(False)
    assert 'note[threaded-io]' in first[1], first
    assert build(True) == first
    want = product.read_bytes()
    mode = product.stat().st_mode
    for change in (product.unlink, lambda: patched(product), lambda: product.write_bytes(b''),
                   lambda: product.chmod(0o644), lambda: product.chmod(mode ^ 0o040)):
        change()
        assert build(False) == first and product.read_bytes() == want and product.stat().st_mode == mode
    saved = product.rename(app / 'saved')
    product.symlink_to(saved)
    assert build(False) == first and not product.is_symlink() and saved.read_bytes() == want
    if os.geteuid() != 0:
        directory = product.parent
        permissions = directory.stat().st_mode
        directory.chmod(0o555)
        try:
            failed = tried(app, *args, '--no-cache', env=ON)
            assert failed[0] != 0 and tried(app, *args, env=ON) == failed, failed
        finally:
            directory.chmod(permissions)
    mask = os.umask(0o077)
    try:
        os.umask(mask ^ 0o044)
        assert build(False) == first
    finally:
        os.umask(mask)
    assert build(product.stat().st_mode == mode) == first
    assert build(False, ON | {'OTHER': '1'}) == first
    # With CC unset release uses cc even where development prefers clang.
    search = ON | {'PATH': f"{work}:{base['PATH']}"}
    assert build(False, search) == first and build(True, search) == first
    (work / 'cc').symlink_to('/usr/bin/cc')
    assert build(False, search) == first
    args += (f'--target={native}',)
    assert build(False) == first and build(True) == first
    args += ('--out-dir=other',)
    product = app / 'other/big'
    other = build(False)
    assert build(True) == other and product.read_bytes() == want
    for _ in range(2):
        run(app, 'build', '--out-dir=other')
        assert product.read_bytes() != want
        assert build(False) == other and product.read_bytes() == want
    write(header, header.read_text().replace('LIMIT 7', 'LIMIT 9'))
    build(False)
    assert product.read_bytes() != want
    write(body, body.read_text().replace('p.b = c::LIMIT', 'p.b = c::LIMIT + 1'))
    build(False)
    assert build(True) == other
    # Replace the driver at the same path, keeping its installation and embedded ID.
    twin = work / 'bin/kova'
    runtime = twin.with_name('kova-runtime')
    original = Path(kova).resolve().with_name('kova-runtime')
    twin.parent.mkdir()
    runtime.mkdir()
    for child in original.iterdir():
        if child.name == 'std-pie':  # its inventory walk refuses links
            shutil.copytree(child, runtime / child.name)
        else:
            (runtime / child.name).symlink_to(child)
    copy_executable(kova, twin)

    def twin_build(at, hit):
        output = at / 'other/big'
        before = output.stat().st_mtime_ns if output.exists() else None
        time.sleep(.15)
        subprocess.run([twin, *args], cwd=at, env=base | ON, check=True, capture_output=True)
        assert (output.stat().st_mtime_ns == before) == hit, (at, hit, twin.stat())

    twin_build(app, False)
    twin_build(app, True)
    # Linux can still hold the old executable open after the process exits.
    replace(twin, twin.read_bytes() + b'\0')
    twin_build(app, False)

    # Package C bypasses the pack. A pure program needs it even on a published
    # install, where startup doesn't check every file. Confirm a receipt hit
    # before removing the pack, then try that receipt before the clean build.
    pure = package(work / 'pure', files=1)
    run(pure, 'check')
    twin_build(pure, False)
    twin_build(pure, True)
    (runtime / 'std-release.pack').unlink()
    again = subprocess.run([twin, *args], cwd=pure, env=base | ON, capture_output=True)
    clean = subprocess.run([twin, *args, '--no-cache'], cwd=pure, env=base | ON, capture_output=True)
    assert clean.returncode != 0 and (again.returncode, again.stdout, again.stderr) == (
        clean.returncode, clean.stdout, clean.stderr), (clean, again)
    write(body, body.read_text() + '\nfn unrelated() u32 {\n    return missing\n}\n')
    failed = tried(app, *args, '--no-cache', env=ON)
    assert failed[0] != 0 and 'missing' in ''.join(failed[1:]), failed
    assert tried(app, *args, env=ON) == failed


def edited_side():
    """The first body edit after a whole build needs just the system link."""
    tracer = shutil.which('strace')
    if not tracer or sys.platform != 'linux':
        return
    app = package(work / 'edited-side', c=True)
    on = {'XDG_CACHE_HOME': str(work / 'edited-cache')}
    header = app / 'c.h'
    body = app / 'src/limit/limit.kova'
    write(header, header.read_text() + 'static inline int extra(void) { return 1; }\n')
    write(body, body.read_text().replace('import c', 'import c\nimport std::math').replace('pub fn limit', '#c(thread_bound)\npub fn limit')
          .replace('u32(p.b)', 'u32(p.b + c::extra()) + u32(math::sin(0.0))'))
    run(app, 'check', env=on)
    # A traced compiler can't publish objects. Prime without strace, then trace only the edit.
    run(app, 'build', env=on)
    trace = work / 'commands'
    part = app / 'src/part3/part3.kova'
    for path, text in ((part, module(3, 5)), (part, module(3, 6)), (body, body.read_text().replace('0.0', '1.0')), (part, module(3))):
        write(path, text)
        ran = subprocess.run([tracer, '-f', '-e', 'trace=execve', '-o', trace, kova, 'build'],
                             cwd=app, env=base | on, capture_output=True, text=True, timeout=120)
        assert ran.returncode == 0, ran
        commands = [line for line in trace.read_text().splitlines() if 'execve(' in line]
        assert not any(re.search(r'"-(?:c|E|r)"', line) for line in commands), commands
        assert any('"-o"' in line for line in commands), commands
        clean = run(app, 'build', '--no-cache', '--out-dir=clean', env=on)
        assert ran.stderr == clean[1], (ran, clean)
        assert (app / 'kova-out/dev/big').read_bytes() == (app / 'clean/big').read_bytes()


def shared_checks():
    """A warning in an importing file and a field macro don't force a whole build."""
    for cc in ('gcc', 'clang'):
        if not shutil.which(cc, path=base['PATH']):
            continue
        app = package(work / ('shared-' + cc), c=True)
        on = {'XDG_CACHE_HOME': str(work / ('shared-cache-' + cc)), 'CC': cc}
        header, body = app / 'c.h', app / 'src/limit/limit.kova'
        write(header, header.read_text() + '#define other_b b\n#define OTHER 2\n#define MORE 3\n#define Pair pair\n'
              'static inline int visit(int (*f)(void *), void *ctx) { return f(ctx); }\n#define call_it visit\n')
        write(body, 'import c\n\nstruct Count {\n    n: i32 = 2,\n}\n\n'
              'c fn read(count: Count) i32 {\n    return count.n\n}\n\n'
              '#c(never_blocks)\npub fn limit() u32 {\n    let count = Count{ .. }\n    var p = c::pair.zero()\n'
              '    let unused: i32 = c::OTHER\n    p.b = c::LIMIT + c::OTHER\n    return u32(p.other_b + c::call_it(read, count))\n}\n')
        same = Same(app, ('build', 'check', 'test'))
        same.state('callback through alias', on)
        warning = run(app, 'check', env=on)
        assert 'unused' in ''.join(warning), warning
        write(body, body.read_text().replace('c::LIMIT + c::OTHER', 'c::OTHER + c::LIMIT + 1'))
        assert linked(app, on) > 0
        same.state('reorder checks beside warning', on)
        write(app / 'src/part3/part3.kova', module(3, 5))
        assert linked(app, on) > 0
        same.state('edit beside checked field', on)
        # Only the other file probes Pair. The next edit changes the probe list ahead of it.
        other = body.with_name('other.kova')
        write(other, 'import c\n\npub fn item() i32 {\n    let p = c::Pair.zero()\n    return p.other_b\n}\n')
        same.state('alias only in another body', on)
        write(body, body.read_text().replace('c::LIMIT + 1', 'c::LIMIT+c::MORE'))
        same.state('first use ahead of omitted alias', on)
        write(body, body.read_text().replace(' + c::MORE', ''))
        same.state('last use ahead of omitted alias', on)
        write(body, body.read_text().replace('c::call_it', 'c::visit'))
        same.state('direct wrapper instead of alias', on)
        write(header, header.read_text().replace('return f(ctx);', 'return 1 + f(ctx);'))
        same.state('wrapper changed', on)
        write(body, body.read_text().replace('c::visit(read, count)', 'count.n').replace('#c(never_blocks)\n', ''))
        same.state('unpassed callback', on, fails=True)
        text = body.read_text()
        write(body, text[:text.index('c fn read')] + text[text.index('pub fn limit'):])
        same.state('last callback and wrapper gone', on)


def record_checks():
    """Only an omitted body probes the alias of the record passed through the wrapper."""
    app = package(work / 'records', c=True)
    on = {'XDG_CACHE_HOME': str(work / 'records-cache')}
    header, body = app / 'c.h', app / 'src/limit/limit.kova'
    write(header, header.read_text() + '#define Item pair\n#define other_b b\n'
          'static inline pair bump(pair p) { p.b++; return p; }\n')
    write(body.with_name('make.kova'), 'import c\n\nfn make() c::pair {\n    return c::Item.zero()\n}\n')
    direct = ('import c\n\n#c(never_blocks)\npub fn limit() u32 {\n    let p = c::bump(make())\n'
              '    return u32(p.other_b) + c::LIMIT\n}\n')
    plain = 'pub fn limit() u32 {\n    let p = make()\n    return u32(p.other_b)\n}\n'
    same = Same(app, ('build',))
    for flags in ((), ('--release',)):
        write(body, direct)
        same.state('record by value', on, flags)
        write(body, direct.replace(' + c::LIMIT', ' + c::LIMIT + 1'))
        if not flags:
            assert linked(app, on) > 0
        same.state('keep the alias and wrapper', on, flags)
        write(body, plain)
        same.state('drop import and last wrapper call, keep field macro', on, flags)
        write(body, direct)
        same.state('restore import and wrapper', on, flags)


class SideChecks(Same):
    """Compare even the checks that leave no bytes in the object, including a refused slice's."""

    def __init__(self, app):
        super().__init__(app, ('build',))
        driver = app.parent / (app.name + '-cc')
        write(driver, '''#!/bin/sh
case " $* " in
    *" -c c.h.check.c "*) cat c.h.check.c >> "$0.sides"; printf '\\0' >> "$0.sides";;
esac
exec cc "$@"
''')
        driver.chmod(0o755)
        self.driver = str(driver)

    def state(self, what, env, fails=False, keep=False):
        sides = Path(self.driver + '.sides')
        sides.unlink(missing_ok=True)
        if keep:
            # Capture the first build after the edit, not just the unchanged builds that follow.
            report = run(self.app, 'build', env=env | {'KOVA_INTERNAL_REUSE_REPORT': '1'})[1]
            assert re.search(r'reuse: linked [1-9]', report) and 'clean build' not in report, report
        super().state(what, env, fails=fails)
        if not fails and what != 'no C':
            assert sides.exists(), what
        if sides.exists():
            texts = sides.read_bytes().split(b'\0')[:-1]
            assert len(texts) >= 2 and all(text == texts[0] for text in texts), (what, texts)


def changed_calls():
    app = package(work / 'calls')
    same = SideChecks(app)
    on = {'XDG_CACHE_HOME': str(work / 'calls-cache'), 'CC': same.driver}
    body = app / 'src/limit/limit.kova'
    main = app / 'src/big.kova'
    write(main, main.read_text().replace('import big::part0', 'import big::limit\nimport big::part0').replace('var sum: u32 = 0', 'var sum: u32 = limit::limit()'))
    write(body, 'pub fn limit() u32 {\n    return 0\n}\n')
    same.state('no C', on)
    write(app / 'c.h', 'static inline int one(void) { return 1; }\nstatic inline int two(void) { return 2; }\n'
          'static inline int visit(int (*f)(void *), void *ctx) { return f(ctx); }\n')
    first = 'import c\n\n#c(never_blocks)\npub fn limit() u32 {\n    return u32(c::one())\n}\n'
    write(body, first)
    same.state('first import and call', on)
    # A retry after a change of link kind needn't leave an index. Start from a known C build.
    on['XDG_CACHE_HOME'] = str(work / 'wrappers-cache')
    run(app, 'build', env=on)
    write(body, first.replace('one()', 'one(1)'))
    same.state('bad argument', on, fails=True)
    write(body, first.replace('one()', 'absent()'))
    same.state('no such name', on, fails=True)
    write(body, first.replace('one()', 'one() + c::two()'))
    same.state('another wrapper', on, keep=True)
    write(body, first)
    same.state('last use removed', on, keep=True)
    write(body.with_name('other.kova'), first.replace('limit', 'other'))
    same.state('already used in another file', on)
    write(body, first.replace('#c(never_blocks)', 'struct Count {\n    n: i32 = 2,\n}\n\nc fn read(count: Count) i32 {\n    return count.n\n}\n\n#c(never_blocks)')
          .replace('return u32(c::one())', 'let count = Count{ .. }\n    return u32(c::visit(read, count))'))
    same.state('new callback beside an omitted wrapper', on)


def changed_checks():
    """Removing an assertion can change a wrapper or make a later assertion fail."""
    app = package(work / 'checks', c=True)
    same = SideChecks(app)
    on = {'XDG_CACHE_HOME': str(work / 'checks-cache'), 'CC': same.driver}
    header, body = app / 'c.h', app / 'src/limit/limit.kova'
    write(header, header.read_text() + '#define other_b b\nstatic inline int extra(void) { return 1; }\n'
          '#ifndef __ARO_EMULATE__\n#define extra() __LINE__\n#endif\n')
    write(body, 'import c\n\nfn make() c::pair {\n    var p = c::pair.zero()\n    p.b = c::LIMIT\n    return p\n}\n\n'
          '#c(thread_bound)\nfn extra() i32 {\n    return c::extra()\n}\n')
    use = body.with_name('use.kova')
    write(use, 'pub fn limit() u32 {\n    let p = make()\n    return u32(p.other_b + extra())\n}\n')
    same.state('line', on)
    write(use, use.read_text().replace('other_b', 'b'))
    same.state('drop field macro without importing c', on)
    write(body, body.read_text().replace('c::LIMIT', '7'))
    same.state('drop constant', on)

    # Each integer check expands its name twice. Without A, B reads as zero.
    write(header, '#ifdef __ARO_EMULATE__\n#define A 0\n#define B 1\n#else\n'
          '#define A (__COUNTER__ / 2)\n#define B (__COUNTER__ / 2)\n#endif\n')
    use.unlink()
    write(body, 'import c\n\npub fn limit() u32 {\n    return c::A + c::B\n}\n')
    same.state('both constants', on)
    write(body, body.read_text().replace('c::A + ', ''))
    same.state('second constant alone', on, fails=True)
    part = app / 'src/part3/part3.kova'
    write(part, 'import c\n\n' + module(3).replace('return all', 'return all + c::A', 1))
    same.state('one use in each file', on)
    write(part, module(3))
    same.state('last use removed from one file', on, fails=True)
    write(use, 'import c\n\npub fn first() u32 {\n    return c::A\n}\n')
    same.state('new file', on)
    renamed = use.with_name('renamed.kova')
    use.rename(renamed)
    same.state('renamed file', on)
    write(body, body.read_text().replace('return c::B', 'return c::A + c::B'))
    write(renamed, renamed.read_text().replace('import c\n\n', '').replace('c::A', '0'))
    same.state('use moved between files', on)
    write(renamed, body.read_text().replace('limit', 'first').replace(' + c::B', ''))
    write(body, body.read_text().replace('c::A + ', ''))
    same.state('use moved back', on)
    renamed.unlink()
    same.state('whole file deleted', on, fails=True)


def c_side():
    """What only the C compiler or the link says of a program's C, where no body that uses it is checked again."""
    c, dep, body, fine = 'c.h', '../dep/c.h', 'src/part3/part3.kova', '#define LIMIT 7\n'
    clash, limit = '#define WEIGHT 5\nint clash = 2;\n', 'src/limit/limit.kova'
    toml = 'name = "big"\nversion = "0.1.0"\n\n[deps]\ndep = { path = "../dep" }\n'
    asks = 'import c\nimport dep\n\npub fn limit() u32 {\n    return c::LIMIT + dep::weight()\n}\n'
    calls = asks.replace('pub fn', '#c(never_blocks)\npub fn').replace('c::LIMIT', 'u32(c::got())')
    rand = 'int rand(void);\nint got(void) { return rand(); }\n'
    weighs = 'import c\n\n#c(never_blocks)\npub fn weight() u32 {\n    return u32(c::weight())\n}\n'
    valued = ('import c\nimport dep\nimport std::ptr\n\nfn pick() c fn(i32) i32 {\n    return c::in\n}\n\n#c(never_blocks)\npub fn limit() u32 {\n'
              '    return u32(ptr::call(pick(), 6)) + dep::weight()\n}\n')
    reached = calls.replace('c::got()', 'c::in(6)')
    inline, unused = 'static inline int in(int a) { return a + 1; }\n', '\n#c(never_blocks)\nfn unused() i32 {\n    return c::in(1)\n}\n'

    def ours(text):
        """Which `kova` reads otherwise than the C compiler."""
        return f'#ifdef __ARO_EMULATE__\n#define LIMIT 7\n#else\n{text}\n#endif\n'

    flag, edit = {'CC': 'cc -DFLAG'}, {body: module(3, 5)}
    # Of each program, its steps: the files that change, the environment, and whether a build fails.
    programs = {
        'macro-from-flag': [({c: fine + '#ifdef FLAG\n#undef LIMIT\n#define LIMIT 9\n#endif\n'}, {}, False), (edit, flag, True), ({}, {}, False)],
        'a-flag': [({c: '#ifdef FLAG\n#define LIMIT 8\n#else\n#define LIMIT 7\n#endif\n'}, {}, False), ({}, flag, True), (edit, flag, True),
                   ({}, {}, False), ({body: module(3)}, {}, False)],
        'a-compiler-replaced': [({c: '#ifdef FLAG\n#define LIMIT 8\n#else\n#define LIMIT 7\n#endif\n', '../cc': '#!/bin/sh\nexec cc "$@"\n'}, {'CC': '../cc'}, False),
                                ({'../cc': '#!/bin/sh\nexec cc -DFLAG "$@"\n'}, {'CC': '../cc'}, True)],
        'another-value': [({c: ours('#define LIMIT 8')}, {}, True), (edit, {}, True), ({c: fine}, {}, False)],
        'refused': [({c: ours('#error no')}, {}, True), ({c: fine}, {}, False), ({c: ours('#error no')}, {}, True)],
        'a-file-gone': [({c: ours('#include "gone.h"\n#define LIMIT 7')}, {}, True), ({'gone.h': ''}, {}, False), ({'gone.h': None}, {}, True)],
        'a-file-that-comes': [({c: ours('#if __has_include("near.h")\n#define LIMIT 8\n#else\n#define LIMIT 7\n#endif')}, {}, False),
                              ({'near.h': ''}, {}, True), ({'near.h': None}, {}, False)],
        'two-of-a-name': [({c: fine + 'int clash = 1;\n', dep: clash}, {}, True), ({dep: '#define WEIGHT 5\n'}, {}, False), (edit, {}, False),
                          ({dep: clash}, {}, True)],
        'the-other-later': [({dep: clash}, {}, False), ({c: fine + 'int clash = 1;\n'}, {}, True)],
        # A function that nothing calls says nothing of what is linked, there or not, and what a header defines is.
        'unused': [({c: inline + fine, limit: asks + unused}, {}, False), (edit, {}, False), ({limit: asks}, {}, False), ({limit: asks + unused}, {}, False)],
        'unused-with-a-definition': [({c: inline + fine + 'int rand(void) { return 7; }\nint got(void);\n', 'got.c': rand,
                                       'kova.toml': toml + '\n[c]\nsources = ["got.c"]\n', limit: calls + unused}, {}, False),
                                     (edit, {}, False), ({limit: calls}, {}, False), ({limit: calls + unused}, {}, False)],
        'inline-as-a-value': [({c: inline + fine, limit: valued}, {}, False), (edit, {}, False)],
        'a-definition-that-only-kept-code-has': [({c: 'int got(void);\n', dep: '#define WEIGHT 5\nint rand(void) { return 7; }\n', 'got.c': rand,
                                                   'kova.toml': toml + '\n[c]\nsources = ["got.c"]\n', limit: calls}, {}, False), (edit, {}, False)],
        'a-name-of-ours-that-only-kept-code-has': [({dep: '#define WEIGHT 5\nvoid kova_c_call_3_bigin(void);\n', c: inline + fine, limit: reached}, {}, False), (edit, {}, False)],
        # The first file that imports the package's own is kept, so the edited build comes to the dependency's before it.
        'two-that-are-linked': [({c: inline + fine, dep: 'static inline int weight(void) { return 5; }\n', '../dep/src/dep.kova': weighs, limit: reached.replace('import dep', 'import big::first\nimport dep').replace('dep::weight()', 'dep::weight() * first::one() / 7'),
                                  'src/first/first.kova': 'import c\n\npub fn one() u32 {\n    return c::LIMIT\n}\n'}, {}, False), (edit, {}, False)],
        'unused-and-an-error-to-call': [({c: '#ifdef FLAG\n__attribute__((error("no")))\n#endif\n' + inline + fine, limit: asks + unused}, {}, False), ({}, flag, False),
                                        ({limit: reached}, {}, False), ({}, flag, True), ({limit: asks + unused}, flag, False), ({}, {}, False)],
        'two-by-a-place': [({c: '#include <outside.h>\n' + fine, dep: clash, '../a/outside.h': '', '../b/outside.h': 'int clash = 1;\n'}, {'CPATH': '../a'}, False),
                           ({}, {'CPATH': '../b'}, True), ({}, {'CPATH': '../a'}, False)],
        'nothing-to-link': [({}, {}, False), ({c: fine + 'unsigned nowhere(void);\n'}, {}, False),
                            ({limit: 'import c\nimport dep\n\n#c(never_blocks)\npub fn limit() u32 {\n    return c::nowhere() + dep::weight()\n}\n'}, {}, True),
                            (edit, {}, True)],
    }

    def one(name, steps):
        app = package(work / 'c-side' / name / 'app')
        on = {'XDG_CACHE_HOME': str(app.parent / 'cache')}
        write(app / '../dep/kova.toml', 'name = "dep"\nversion = "0.1.0"\n')
        write(app / dep, '#define WEIGHT 5\n')
        write(app / '../dep/src/dep.kova', 'import c\n\npub fn weight() u32 {\n    return c::WEIGHT\n}\n')
        write(app / 'kova.toml', toml)
        write(app / c, fine)
        write(app / limit, asks)
        write(app / 'src/limit/limit.test.kova', 'import std::testing\n\ntest "limit" {\n    testing::expect(limit() == 12)\n}\n')
        main = app / 'src/big.kova'
        write(main, main.read_text().replace('import big::part0\n', 'import big::limit\nimport big::part0\n').replace('var sum: u32 = 0', 'var sum: u32 = limit::limit()'))
        same = Same(app, ('build', 'test'))
        for step, (files, env, fails) in enumerate(steps):
            for path, text in files.items():
                if text is None:
                    (app / path).unlink()
                else:
                    write(app / path, text)
                    (app / path).chmod(0o755)
            env = {name: str(app / value) if value.startswith('..') else value for name, value in env.items()}
            same.state((name, step), on | env, fails=fails)
        if name in ('unused', 'inline-as-a-value'):
            write(app / body, module(3, 6))
            assert linked(app, on) > 0, (name, 'later builds rest on kept code')

    with ThreadPoolExecutor(4) as pool:
        for done in [pool.submit(one, *program) for program in programs.items()]:
            done.result()


TRACED = """import std::ptr
import big::part0

fn deep(n: u32) u32 {
    if n == 0 {
        panic("at the bottom")
    }
    return deep(n - 1) + 1
}

fn at_home(n: u32) bool {
    var here: u32 = n
    return ptr::read(ptr::of(mut here)) == n
}

test "an address" {
    testing::expect(at_home(3))
}

test "part 3" {
    testing::expect(part3::sum() != 0)
}
"""


FLAGS = '--no-cache', '--internal-checked-heap', '--internal-verify-lowered'  # which keep nothing


def one_or_several():
    """What a command says, makes and keeps is the same whether one thread makes the code or several do in another order;
    so is what the command after an edit takes from it. The variable forces them, so a busy machine changes nothing."""
    program, library = package(work / 'workers'), package(work / 'exports')
    tests = program / 'src/big.test.kova'
    write(tests, TRACED.replace('import big::part0\n', 'import std::testing\n' + ''.join(f'import big::part{i}\n' for i in range(FILES)))
          + '\ntest "a sum" {\n    testing::expect(part0::sum() != 0)\n}\n'
          + '\ntest "all parts" {\n' + ''.join(f'    testing::expect(part{i}::sum() != 0)\n' for i in range(FILES)) + '}\n')
    source = library / 'src/big.kova'
    write(source, source.read_text().replace('import std\nimport std::stdout\n', '').replace(
        'fn main(io: std::Io) !std::IoError {', 'export c fn big_sum() u32 {').replace(
        '    try stdout::print("${sum}\\n", io)\n', '    return sum\n'))
    for at in program, library:
        run(at, 'check', '--no-cache')  # formats what this wrote
    hashes = work / 'hashes'

    # macOS won't cache passes through a symlink. Pin the concrete runtime of a development
    # install just as the target runner does, even when running this probe directly.
    runtime = Path(kova).resolve().with_name('kova-runtime')
    pins = {}
    if sys.platform == 'darwin' and runtime.is_symlink():
        root = Path(__file__).resolve().parents[3]
        sys.path.insert(0, str(root / 'tools/gate'))
        import verify_switch
        pins = verify_switch.runtime(root, runtime.resolve(strict=True).parents[1])

    def made(at, command, workers, edits):
        """Of each command in turn: what it says, how much it links, how many functions `workers` made, its image, what
        it leaves in the package and what it keeps."""
        out, before = [], {path: (at / path).read_text() for edit in edits for path in edit}
        env = ON | {'KOVA_INTERNAL_CODE_WORKERS': str(workers), 'KOVA_INTERNAL_REUSE_REPORT': '1', 'KOVA_INTERNAL_RESULT_HASHES': str(hashes)}
        if command == ('test',):
            env.update(pins)
        hashed = command[-1] in FLAGS
        if not hashed:  # the kept file has the image; with these lines the tests run again, whatever passed
            del env['KOVA_INTERNAL_RESULT_HASHES']
        for edit in ({}, *edits):
            for path, text in edit.items():
                write(at / path, text)
                os.utime(at / path, (1e9, 1e9))
            hashes.unlink(missing_ok=True)
            code, said, err = tried(at, *command, env=env)
            helped = re.findall(r'^code workers: (\d+) made (\d+) functions$', err, re.M)
            lines = [line for line in err.splitlines() if not line.startswith(('reuse: ', 'code workers: '))]
            reuse = [line for line in err.splitlines() if line.startswith(('reuse: linked', 'reuse: code'))]
            files = {path.relative_to(at): path.read_bytes() for path in sorted((at / 'kova-out').rglob('*')) if path.is_file()}
            whole = {name: (CACHE / 'kova/programs' / name).read_bytes() for name in kept()}
            # A pass set has a 41-byte envelope and, per pass, a 32-byte key and a timestamp.
            keys = []
            if command == ('test',) and at == program and code == 0:
                size = 41 + 36 * (3 + 2 * len(out))  # two new passes after each change to part 3
                [data] = [p.read_bytes() for p in (CACHE / 'kova/store-v1').glob('??/*') if not p.name.startswith('.') and p.stat().st_size == size]
                keys = [data[i:i + 32] for i in range(41, size, 36)]
            image = hashes.read_text() if hashes.exists() else ''
            assert not hashed or image.count('\n') > 100, (command, image, err)
            out.append((helped, dict(exit=code, says=re.sub(r'\d+(\.\d+)? ?m?s\b', 'TIME', said), errors=lines, reuses=reuse, image=image,
                                     makes=files, keeps=whole, passes=keys)))
        for path, text in before.items():
            write(at / path, text)
        shutil.rmtree(at / 'kova-out', ignore_errors=True)
        fresh()
        return out

    def same(at, command, edits=(), code=0, stored=False):
        one = made(at, command, 1, edits)
        for width in ((2, 4, 8) if edits else (4,)):
            several = made(at, command, width, edits)
            for step, ((none, a), (helped, b)) in enumerate(zip(one, several, strict=True)):
                for what in a:
                    assert a[what] == b[what], (at.name, command, width, step, what, a[what] if what not in ('makes', 'keeps') else '')
                assert none == [] and a['exit'] == code, (command, step, none, a['exit'], a['says'], a['errors'])
                if step and stored:
                    assert helped == [] and int(a['reuses'][0].split()[2]) > 0, (command, step, helped, a['reuses'])
                else:
                    assert len(helped) == 1 and helped[0][0] == str(width) and int(helped[0][1]) > 8, (command, step, helped)
        return [step for _, step in one]

    edit = {'src/part3/part3.kova': module(3, 5)}
    same(program, ('build',), [edit], stored=True)
    # Moving a body must not leave the old line embedded in a debug message.
    part = program / 'src/part3/part3.kova'
    original = part.read_text()
    printed = original.replace('pub fn sum() u32 {', 'pub fn sum() u32 {\n    debug_print("moved")')
    write(part, printed)
    moved = printed.replace('pub fn sum()', '// One line later.\npub fn sum()')
    for step, source in zip(same(program, ('run',), [{'src/part3/part3.kova': moved}], stored=True), (printed, moved), strict=True):
        line = source[:source.index('debug_print')].count('\n') + 1
        assert f'part3.kova:{line}: moved' in '\n'.join(step['errors']), step['errors']
    write(part, original)
    said = [step['says'] for step in same(program, ('test',), [edit, {'src/part3/part3.kova': module(3, 6)}], stored=True)]
    # The edit reaches one test; the pass of the one with an address is never kept.
    for text in said[1:]:
        assert 'cached  ' in text, text
        assert re.search(r'^pass .*"part 3"', text, re.M) and re.search(r'^pass .*"an address"', text, re.M), text
    same(library, ('build',), [edit])
    same(library, ('test',), [edit], stored=True)
    same(program, ('build', '--release'))
    for flag in FLAGS:
        for at, command in (program, 'build'), (program, 'run'), (program, 'test'), (library, 'build'):
            if at != library or flag != '--internal-checked-heap' or sys.platform == 'linux':  # Apple's linker refuses that library
                same(at, (command, flag))

    def trace(path, text):
        assert 'at the bottom' in text, text
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if 'panic("at the bottom")' in line or 'return deep(' in line or 'deep(3)' in line:
                assert f'{path.name}:{number}:' in text, (line, text)

    # The lines of a trace: of a test, and of the program.
    write(tests, tests.read_text() + '\ntest "deep" {\n    testing::expect(deep(3) == 3)\n}\n')
    text = same(program, ('test',), code=1)[0]
    text = text['says'] + '\n'.join(text['errors'])
    trace(tests, text)
    main = program / 'src/big.kova'
    write(main, main.read_text().replace('    try stdout::print', '    sum += deep(3)\n    try stdout::print') + '\n' + TRACED[TRACED.index('fn deep'):TRACED.index('fn at_home')].rstrip() + '\n')
    write(tests, 'test "none" {}\n')
    text = '\n'.join(same(program, ('run',), code=134)[0]['errors'])
    trace(main, text)


parts = {'workers': (one_or_several,), 'places': (places, projects, budget), 'edits': (large_file, slice_work, edit_beside_a_command, unlinked_calls, cached_diagnostic, lambda: side_by_side(False), lambda: side_by_side(True)), 'files': (linked_inputs, changed_files), 'program': (changed_program,), 'release': (release_program,),
         'embed': (embeds,), 'linker': (linker, mapped_inputs), 'shared': (shared_checks, record_checks), 'c-side': (edited_side, changed_checks, changed_calls, c_side),
         'targets': (lambda: side_by_side(False, 'browser-wasm'), lambda: side_by_side(cross_c(), FOREIGN))}
for part in parts[sys.argv[3]]:
    part()

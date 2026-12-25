"""The browser's part of runtime_conformance.py: its runtime's suites, built by Clang and `wasm-ld` and run in node and
in headless Chrome, which `runtime_browser.mjs` drives. One of them is `std_c_test.c`: it runs `std`'s C, whose results
must be those that this machine's own build of it gives."""

import base64
import difflib
import html
from concurrent.futures import ThreadPoolExecutor
from functools import partial
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess

import build_runtime
import runtime_entries

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = Path('lib/runtime')
DRIVER = ROOT / 'tools/runtime_browser.mjs'
RUNNER = ROOT / 'tools/wasm_run.mjs'
STD = Path('tools/std_c_test.c')
CHROME = ('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser')
MODES = {**build_runtime.BROWSER_MODES,
         'checked': [*build_runtime.BROWSER_MODES['dev'], '-DKOVA_LINK_CHECKED_HEAP=1']}
WARNINGS = ['-Wall', '-Wextra', '-Werror', '-Wno-unused-function']
# As the linker lays a page out: the stack first, so that one that overflows traps.
LINK = ['wasm-ld', '--fatal-warnings', '--no-entry', '--stack-first', '-z', 'stack-size=1048576', '--gc-sections',
        '--export-if-defined=main', '--export-if-defined=__main_void', '--export-if-defined=__main_argc_argv']
# The runtime's own search, compare, copy and fill, by tests that ask for memory with no access beside it. Here that
# is ordinary memory, so they check the answers alone.
CORE = ('compare', 'fill', 'find', 'move', 'teddy')
MMAN = """#include <stdlib.h>
#define _SC_PAGESIZE 1
#define sysconf(what) 65536l
#define PROT_NONE 0
#define PROT_READ 1
#define PROT_WRITE 2
#define MAP_PRIVATE 1
#define MAP_ANONYMOUS 2
#define MAP_FAILED NULL
#define mmap(at, n, protection, flags, fd, offset) ((void)(at), calloc(n, 1))
#define mprotect(at, n, protection) ((void)(at), (void)(n), 0)
#define munmap(at, n) ((void)(n), free(at))
#define perror(what) ((void)(what))
"""


def suites():
    """What to build: (name, mode, source, which object links beside it)."""
    yield from (('browser_test.c', mode, RUNTIME / 'os/browser_test.c', None) for mode in MODES)
    yield 'absent_test.c', 'dev', RUNTIME / 'os/absent_test.c', None
    yield from ((f'{name}_test.c', 'release', RUNTIME / f'core/{name}_test.c', 'runtime') for name in CORE)
    yield STD.name, 'release', STD, 'std'


BUILDS = len(list(suites()))


def engines():
    """Each engine, and how to start it, or None where this machine lacks it."""
    chrome = next(filter(None, map(shutil.which, CHROME)), None)
    return {'node': shutil.which('node'), 'chrome': chrome}


def missing():
    return ', '.join(f'no {tool}' for tool in ('clang', 'wasm-ld') if not shutil.which(tool))


def headers(scratch):
    """The headers those tests of `core/` include by names of their own."""
    into = scratch / 'browser-include'
    (into / 'sys').mkdir(parents=True)
    arch = ROOT / RUNTIME / 'arch/wasm'
    for name, path in (('compare_arch.h', 'compare.h'), ('fill_arch.h', 'fill.h'), ('teddy_arch.h', 'teddy.h'),
                       ('find_byte.h', 'find_byte.h')):
        shutil.copy(arch / path, into / name)
    (into / 'sys/mman.h').write_text(MMAN)
    (into / 'unistd.h').write_text('')
    return into


def build(scratch, absent):
    """Every suite's program, in the order of `suites`: (name, mode, its file or None, what to print)."""
    resource = subprocess.check_output(['clang', '--no-default-config', '-print-resource-dir'], env=build_runtime.C_ENV,
                                       text=True).strip()
    plain = build_runtime.browser_cc(Path(resource) / 'include')
    cc = [*plain, *WARNINGS, runtime_entries.flag(scratch)]
    dirs = {None: ['-I', RUNTIME], 'runtime': ['-I', headers(scratch)], 'std': ['-I', RUNTIME, '-I', 'lib/std']}
    beside = {'runtime': scratch / 'browser-runtime.o', 'std': scratch / 'browser-std.o'}

    def run(*command):
        done = subprocess.run([*map(str, command)], cwd=ROOT, env=build_runtime.C_ENV, capture_output=True, text=True)
        return done.returncode == 0, f'$ {shlex.join(done.args)}\n{done.stdout}{done.stderr}'

    def one(suite):
        name, mode, source, other = suite
        obj = scratch / f'browser-{name}-{mode}.o'
        first = ['-I', absent] if name == 'absent_test.c' else []
        ok, said = run(*cc, *MODES[mode], *first, *dirs[other], '-c', source, '-o', obj)
        if ok:
            ok, more = run(*LINK, obj, *([beside[other]] if other else []), '-o', obj.with_suffix('.wasm'))
            said += more
        return name, mode, obj.with_suffix('.wasm') if ok else None, said

    ok, said = run(*cc, *MODES['release'], '-c', RUNTIME / 'object.c', '-o', beside['runtime'])
    print(said, end='')
    objects, work = build_runtime.std_objects(scratch / 'browser-std', plain)
    build_runtime.parallel(work)
    build_runtime.join_std(objects, beside['std'])
    with ThreadPoolExecutor(min(4, os.cpu_count() or 1)) as pool:
        return list(pool.map(one, suites()))


def on_this_machine(scratch, how):
    """What `STD` prints here, built by the toolchain HOW. Raises CalledProcessError with what a compiler said."""
    scratch.mkdir()
    std, sources, dirs = build_runtime.std_c()
    flags = ['-std=gnu11', '-O2', '-w', '-pthread', '-ffp-contract=off', '-fno-math-errno']
    objects = [scratch / f'{i}.o' for i in range(len(sources))]

    def compile(*args):
        how.compile(*args).check_returncode()

    work = [partial(compile, *flags, *dirs, '-include', std / s.parts[0] / f'{s.parts[0]}_names.h', '-c', std / s, '-o', obj)
            for s, obj in zip(sources, objects)]
    if how.heap:
        work.append(lambda: how.build_heap().check_returncode())
    build_runtime.parallel(work)
    program = scratch / STD.stem
    compile(*flags, runtime_entries.flag(scratch), '-I', RUNTIME, '-I', 'lib/std', STD, *objects, *how.inputs, '-o', program)
    return subprocess.run([program], stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True).stdout


def in_node(node, programs, timeout):
    """What each program said in node, and whether it passed."""
    for program in programs:
        ran = subprocess.run([node, DRIVER, program], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        yield ran.stdout + ran.stderr, ran.returncode == 0


def in_chrome(chrome, programs, scratch, timeout):
    """The same in a page, which has every program in it and writes what `run` gives, as JSON, into itself."""
    page = scratch / 'browser.html'
    # A page of a file may import no other file.
    shared = base64.b64encode(RUNNER.read_bytes()).decode()
    data = json.dumps([[p.name, base64.b64encode(p.read_bytes()).decode()] for p in programs])
    page.write_text(f"""<!doctype html><meta charset="utf-8"><pre id="said"></pre>
<script type="importmap">{{"imports": {{"./{RUNNER.name}": "data:text/javascript;base64,{shared}"}}}}</script>
<script type="module">
{DRIVER.read_text(encoding='utf-8')}
document.getElementById("said").textContent = JSON.stringify({data}.map(([name, text]) =>
    run(name, Uint8Array.from(atob(text), (c) => c.charCodeAt(0)))));
</script>""", encoding='utf-8')
    ran = subprocess.run([chrome, '--headless=new', '--disable-gpu', '--no-first-run', f'--user-data-dir={scratch}/chrome',
                          '--dump-dom', page.as_uri()], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
    said = ran.stdout.partition('<pre id="said">')[2].partition('</pre>')[0]
    try:
        results = json.loads(html.unescape(said))
    except ValueError:
        results = [{'said': [f'the page gave no result: {ran.stdout[-500:]}{ran.stderr[-500:]}'], 'passed': False}] * len(programs)
    return [('\n'.join(r['said']) + '\n', r['passed']) for r in results]


def conformance(target, scratch, absent, host, timeout):
    """Builds and runs all of it, prints the log, and gives how many passed, failed and weren't run. HOST is this
    machine's own toolchain."""
    if why := missing():
        print(f'{target} not run ({why})')
        return 0, 0, 2 * BUILDS
    passed = failed = not_run = 0
    programs = []
    for name, mode, program, said in build(scratch, absent):
        print(said, end='')
        if program is None:
            print(f'{target} {mode}: {name} does not build')
            failed += 2
        else:
            programs.append((name, mode, program))
    try:
        expected = on_this_machine(scratch / 'native', host)
    except subprocess.CalledProcessError as error:
        expected = None
        print(f'{STD.name} for this machine failed: {error}\n{error.stdout}{error.stderr}')
    for engine, path in engines().items():
        if path is None:
            print(f'{target} not run in {engine} (none on the PATH)')
            not_run += len(programs)
            continue
        files = [program for *_, program in programs]
        try:
            results = list(in_node(path, files, timeout) if engine == 'node' else in_chrome(path, files, scratch, timeout))
        except subprocess.TimeoutExpired:
            print(f'{target}: {engine} ran past {timeout:g} s')
            failed += len(programs)
            continue
        for (name, mode, _), (said, ok) in zip(programs, results):
            if name == STD.name and said != expected:
                print(f'{target} {mode} in {engine}: this machine gives otherwise (`-`):')
                print('\n'.join(difflib.unified_diff((expected or '').splitlines(), said.splitlines(), n=0, lineterm='')))
                ok = False
            for line in said.splitlines():
                print(f'{target} {mode} in {engine}: {line}')
            if ok:
                print(f'runtime passed: {target} {name} {mode} {engine}')
                passed += 1
            else:
                print(f'{target} {mode} in {engine}: {name} failed')
                failed += 1
    return passed, failed, not_run

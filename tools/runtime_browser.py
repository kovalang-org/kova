"""The browser's part of runtime_conformance.py: its runtime's suites, built by Clang and `wasm-ld` and run in node and
in headless Chrome, which `runtime_browser.mjs` drives."""

import base64
import html
from concurrent.futures import ThreadPoolExecutor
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
CHROME = ('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser')
MODES = {**build_runtime.BROWSER_MODES,
         'checked': [*build_runtime.BROWSER_MODES['dev'], '-DKOVA_LINK_CHECKED_HEAP=1']}
WARNINGS = ['-Wall', '-Wextra', '-Werror', '-Wno-unused-function']
# As the linker lays a page out: the stack first, so that one that overflows traps.
LINK = ['wasm-ld', '--fatal-warnings', '--no-entry', '--stack-first', '-z', 'stack-size=1048576', '--gc-sections',
        '--export-if-defined=main', '--export-if-defined=__main_void']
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
    """What to build: (name, mode, source, whether the runtime links beside it)."""
    yield from (('browser_test.c', mode, RUNTIME / 'os/browser_test.c', False) for mode in MODES)
    yield 'absent_test.c', 'dev', RUNTIME / 'os/absent_test.c', False
    yield from ((f'{name}_test.c', 'release', RUNTIME / f'core/{name}_test.c', True) for name in CORE)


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
    cc = [*build_runtime.browser_cc(Path(resource) / 'include'), *WARNINGS, runtime_entries.flag(scratch)]
    include = headers(scratch)
    runtime = scratch / 'browser-runtime.o'

    def run(*command):
        done = subprocess.run([*map(str, command)], cwd=ROOT, env=build_runtime.C_ENV, capture_output=True, text=True)
        return done.returncode == 0, f'$ {shlex.join(done.args)}\n{done.stdout}{done.stderr}'

    def one(suite):
        name, mode, source, beside = suite
        obj = scratch / f'browser-{name}-{mode}.o'
        dirs = ['-I', include] if beside else ['-I', absent, '-I', RUNTIME] if name == 'absent_test.c' else ['-I', RUNTIME]
        ok, said = run(*cc, *MODES[mode], *dirs, '-c', source, '-o', obj)
        if ok:
            ok, more = run(*LINK, obj, *([runtime] if beside else []), '-o', obj.with_suffix('.wasm'))
            said += more
        return name, mode, obj.with_suffix('.wasm') if ok else None, said

    ok, said = run(*cc, *MODES['release'], '-c', RUNTIME / 'object.c', '-o', runtime)
    print(said, end='')
    with ThreadPoolExecutor(min(4, os.cpu_count() or 1)) as pool:
        return list(pool.map(one, suites()))


def in_node(node, programs, timeout):
    """What each program said in node, and whether it passed."""
    for program in programs:
        ran = subprocess.run([node, DRIVER, program], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        yield ran.stdout + ran.stderr, ran.returncode == 0


def in_chrome(chrome, programs, scratch, timeout):
    """The same in a page, which has every program in it and writes what `run` gives, as JSON, into itself."""
    page = scratch / 'browser.html'
    data = json.dumps([[p.name, base64.b64encode(p.read_bytes()).decode()] for p in programs])
    page.write_text(f"""<!doctype html><meta charset="utf-8"><pre id="said"></pre><script type="module">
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


def conformance(target, scratch, absent, timeout):
    """Builds and runs all of it, prints the log, and gives how many passed, failed and weren't run."""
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
            for line in said.splitlines():
                print(f'{target} {mode} in {engine}: {line}')
            if ok:
                print(f'runtime passed: {target} {name} {mode} {engine}')
                passed += 1
            else:
                print(f'{target} {mode} in {engine}: {name} failed')
                failed += 1
    return passed, failed, not_run

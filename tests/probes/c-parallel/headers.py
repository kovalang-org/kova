"""Checking several C headers at once changes neither the program nor what fails first."""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

kova, root = map(Path, sys.argv[1:])
cpus = os.sched_getaffinity(0)
app = root / 'headers'
cache = root / 'headers-cache'
out = app / 'kova-out'
env = dict(os.environ, XDG_CACHE_HOME=str(cache), SOURCE_DATE_EPOCH='1700000000')
# With the program's own header, more than one window of 12 compiles.
deps = [f'dep{i:02}' for i in range(13)]


def header(i, extra=''):
    (root / f'dep{i:02}/c.h').write_text(
        f'#define LIMIT {i}\nstatic inline int twice(int n) {{ return n * 2 + {i}; }}\n{extra}')


for i, name in enumerate(deps):
    (root / name / 'src').mkdir(parents=True)
    (root / name / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
    (root / name / f'src/{name}.kova').write_text(
        'import c\n\n#c(never_blocks)\npub fn value() i32 {\n    return c::twice(c::LIMIT)\n}\n')
    header(i)
(app / 'src').mkdir(parents=True)
(app / 'kova.toml').write_text('name = "headers"\nversion = "0.1.0"\n\n[deps]\n'
                              + ''.join(f'{d} = {{ path = "../{d}" }}\n' for d in deps))
(app / 'c.h').write_text('static inline int own(void) { return 7; }\n')
total = 7 + sum(3 * i for i in range(len(deps)))
(app / 'src/headers.kova').write_text(
    'import c\n' + ''.join(f'import {d}\n' for d in deps)
    + '\n#c(never_blocks)\nfn main() {\n    var sum: i32 = c::own()\n'
    + ''.join(f'    sum += {d}::value()\n' for d in deps)
    + f'    if sum != {total} {{\n        panic("sum")\n    }}\n}}\n')


def build(mask, *flags, cc='cc', keep=False):
    if not keep:
        shutil.rmtree(cache, ignore_errors=True)
    shutil.rmtree(out, ignore_errors=True)
    os.sched_setaffinity(0, mask)
    result = subprocess.run([kova, 'build', *flags], cwd=app, env=dict(env, CC=cc), capture_output=True)
    products = {p.relative_to(out): p.read_bytes() for p in out.rglob('*') if p.is_file()}
    objects = cache / 'kova/obj'
    # A record of a generated file names its private directory: compare how many there are.
    return (result.returncode, result.stdout, result.stderr, products,
            len(list(objects.glob('*.deps'))), sorted(p.read_bytes() for p in objects.glob('*.o')))


def compare(*flags, **options):
    first = build({min(cpus)}, *flags, **options)
    other = build(cpus, *flags, **options)
    assert first == other, [(a, b) for a, b in zip(first[:3], other[:3]) if a != b] or 'products or records'
    return other


for cc in ('gcc', 'clang'):
    if not shutil.which(cc):
        continue
    for flags in ((), ('--release',)):
        result = compare(*flags, cc=cc)
        assert result[0] == 0, result[2]
        subprocess.run([next(p for p in out.rglob('*') if p.is_file() and os.access(p, os.X_OK))], check=True)

    # Only the C objects stay: one header misses among hits, then all but one hit again.
    objects = cache / 'kova/obj'
    build(cpus, cc=cc)
    before = {p.name for p in objects.glob('*.o')}
    for path in (cache / 'kova').iterdir():
        if path != objects:
            shutil.rmtree(path) if path.is_dir() else path.unlink()
    header(2, '#define ADDED 1\nstatic inline int added(void) { return ADDED; }\n')
    mixed = build(cpus, cc=cc, keep=True)
    assert mixed[0] == 0, mixed[2]
    assert before <= {p.name for p in objects.glob('*.o')}
    assert mixed[3] == build(cpus, '--no-cache', cc=cc)[3]
    header(2)

    # Two bad headers among good ones: both are reported, in header order.
    header(1, '#ifndef __ARO_EMULATE__\n#error broken1\n#endif\n')
    header(12, '#ifndef __ARO_EMULATE__\n#error broken12\n#endif\n')
    result = compare(cc=cc)
    assert result[0] and 0 <= result[2].find(b'broken1') < result[2].find(b'broken12'), result[2]
    header(1)
    header(12)

# The second check exits without a depfile. Let it finish before the first dies; on a
# serial host the wait times out and the first still has to win.
wrapper = root / 'headers-compiler'
wrapper.write_text(f'''#!/bin/sh
case " $* " in
    *" -c dep00@"*)
        for i in $(seq 100); do
            if test -s {root}/late && ! kill -0 "$(cat {root}/late)" 2>/dev/null; then break; fi
            sleep .01
        done
        kill -KILL $$ ;;
    *" -c dep01@"*) echo $$ >{root}/late; exit 0 ;;
    *) exec cc "$@" ;;
esac
''')
wrapper.chmod(0o755)
result = build(cpus, '--no-cache', cc=str(wrapper))
assert result[0] and b'killed by signal 9' in result[2], result[2]

# Ctrl-C while the checks run leaves no compiler and no file.
started = root / 'started'
started.mkdir()
tmp = root / 'headers-tmp'
tmp.mkdir()
wrapper.write_text(f'''#!/bin/sh
case " $* " in
    *" -c "*.check.c*) echo >{started}/$$; exec sleep 60 ;;
    *) exec cc "$@" ;;
esac
''')
with subprocess.Popen([kova, 'build', '--no-cache'], cwd=app, start_new_session=True,
                      env=dict(env, CC=str(wrapper), TMPDIR=str(tmp))) as child:
    try:
        deadline = time.monotonic() + 15
        while not list(started.iterdir()):
            assert child.poll() is None and time.monotonic() < deadline
            time.sleep(.01)
        time.sleep(.1)
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGINT)
    assert child.wait(timeout=10) != 0
assert not [p for p in started.iterdir() if Path('/proc', p.name).exists()]
assert not list(tmp.iterdir()), list(tmp.iterdir())

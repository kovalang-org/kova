"""Changing the worker count changes neither C products nor the selected diagnostic."""
import os
from pathlib import Path
import resource
import shutil
import signal
import time
import subprocess
import sys

kova, root = map(Path, sys.argv[1:])
cpus = os.sched_getaffinity(0)
cache = root / 'cache'
out = root / 'kova-out'
env = dict(os.environ, XDG_CACHE_HOME=str(cache), SOURCE_DATE_EPOCH='1700000000')
(root / 'src').mkdir()
sources = [f'part{i}.c' for i in range(12)]
(root / 'kova.toml').write_text('name = "parts"\nversion = "0.1.0"\n\n[c]\nsources = ['
                               + ', '.join(f'"{s}"' for s in sources) + ']\n')
(root / 'c.h').write_text('int part0(void);\n')
for i, name in enumerate(sources):
    (root / name).write_text(f'#include "c.h"\nint part{i}(void) {{ return {i}; }}\n')


def build(mask, flags, broken):
    shutil.rmtree(cache, ignore_errors=True)
    shutil.rmtree(out, ignore_errors=True)
    os.sched_setaffinity(0, mask)
    result = subprocess.run([kova, 'build', *flags], cwd=root, env=env, capture_output=True)
    if broken:
        assert result.returncode and b'broken1' in result.stderr and b'broken3' not in result.stderr, result
    else:
        assert result.returncode == 0, result.stderr
        assert out.is_dir()
    products = {p.relative_to(out): p.read_bytes() for p in out.rglob('*') if p.is_file()}
    objects = cache / 'kova/obj'
    # The first string is a random object filename; the trailing checksum covers it.
    # Compare the observations, read list, root and object digest, not those two fields.
    records = {}
    for path in objects.glob('*.deps'):
        data = path.read_bytes()
        # Generated check files have a new private root on each build.
        if any(source.encode() in data for source in sources):
            records[path.name] = data[4 + int.from_bytes(data[:4], 'little'):-32]
    return result.returncode, result.stdout, result.stderr, products, records, sorted(p.read_bytes() for p in objects.glob('*.o'))


def compare(*flags, broken=False):
    first = build({min(cpus)}, flags, broken)
    other = build(cpus, flags, broken)
    assert first == other, [i for i, (a, b) in enumerate(zip(first, other)) if a != b]


main = root / 'src/parts.kova'
main.write_text('import c\n\n#c(never_blocks)\nfn main() {\n    if c::part0() != 0 {\n        panic("part")\n    }\n}\n')
compare()
compare('--release')
main.write_text('import c\n\n#c(never_blocks)\nexport c fn answer() i32 {\n    return c::part0()\n}\n')
compare()
compare('--release', '--no-cache')
# Even with all CPUs available, a serial build's descriptor budget must suffice.
if shutil.which('gcc'):
    def low_limit():
        resource.setrlimit(resource.RLIMIT_NOFILE, (24, 24))

    gcc = dict(env, CC='gcc', GCC_COLORS='')
    subprocess.run([kova, 'build'], cwd=root, env=gcc, preexec_fn=low_limit, check=True)

for i in (1, 3):
    (root / sources[i]).write_text(f'#error broken{i}\n')
compare(broken=True)

# Part 1 exits without a depfile. Let it finish before part 0 dies; on a
# serial host the wait times out and part 0 still has to win.
wrapper = root / 'compiler'
wrapper.write_text('''#!/bin/sh
case " $* " in
    *part0.c*)
        for i in $(seq 100); do
            if test -s second && ! kill -0 "$(cat second)" 2>/dev/null; then break; fi
            sleep .01
        done
        kill -KILL $$ ;;
    *part1.c*) echo $$ >second; exit 0 ;;
    *) exec cc "$@" ;;
esac
''')
wrapper.chmod(0o755)
result = subprocess.run([kova, 'build', '--no-cache'], cwd=root, env=dict(env, CC=str(wrapper)),
                        capture_output=True, timeout=15)
assert result.returncode and b'killed by signal 9' in result.stderr, result

if shutil.which('gcc'):
    # Block real compilers after they have opened their temporary assembly.
    tmp = root / 'tmp'
    tmp.mkdir()
    os.mkfifo(root / 'blocked.h')
    for name in sources:
        (root / name).write_text('#include "blocked.h"\n')
    with subprocess.Popen([kova, 'build', '--no-cache'], cwd=root, start_new_session=True,
                          env=dict(gcc, TMPDIR=str(tmp))) as child:
        try:
            deadline = time.monotonic() + 15
            while not list(tmp.glob('cc*.s')):
                assert child.poll() is None and time.monotonic() < deadline
                time.sleep(.01)
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGINT)
        assert child.wait(timeout=10) != 0
    assert not list(tmp.iterdir()), list(tmp.iterdir())

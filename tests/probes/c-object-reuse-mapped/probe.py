"""A second store to a dirty page need not change either timestamp."""

import mmap
from pathlib import Path
import subprocess
import sys

kova, root = sys.argv[1], Path(sys.argv[2])
env = dict(HOME=str(root), PATH='/usr/bin:/bin', XDG_CACHE_HOME=str(root / 'cache'))
(root / 'src').mkdir()
(root / 'kova.toml').write_text('name = "sample"\nversion = "0.1.0"\n\n[c]\nsources = ["value.c"]\n')
(root / 'c.h').write_text('unsigned char answer(void);\n')
(root / 'src/main.kova').write_text('import c\n\n#c(never_blocks)\nfn main() u8 {\n    return c::answer()\n}\n')
(root / 'src/main.test.kova').write_text('import std::testing\n\ntest "result" {\n    testing::expect(main() == 2)\n}\n')
source = root / 'value.c'
header = root / 'src/value.h'


def build():
    subprocess.run([kova, 'build', '--release', '.'], cwd=root, env=env, check=True)
    return subprocess.run([root / 'kova-out/release/sample']).returncode


def test(*flags, **extra):
    done = subprocess.run([kova, 'test', *flags, 'src'], cwd=root, env={**env, **extra}, capture_output=True, text=True)
    if done.returncode:
        assert 'main(): 3' in done.stdout, done.stdout + done.stderr
    return done.returncode


def edit(path, run, first):
    with path.open('r+b') as f, mmap.mmap(f.fileno(), 0) as data:
        at = data.find(b'1')
        assert at >= 0
        data[at] = ord('2')
        before = path.stat()
        assert run() == first
        data[at] = ord('3')
    after = path.stat()
    assert (before.st_mtime_ns, before.st_ctime_ns) == (after.st_mtime_ns, after.st_ctime_ns)


# The receipt can skip even the primary file's object lookup.
source.write_text('unsigned char answer(void){return 1;}\n')
edit(source, build, 2)
assert build() == 3, 'old executable after a mapped source edit'

# A folder test needs the same check on the object's includes, independently of the receipt.
source.write_text('#include "src/value.h"\nunsigned char answer(void){return N;}\n')
header.write_text('#define N 1\n')
edit(header, test, 0)
objects = root / 'cache/kova/obj'
before = set(objects.glob('*.o'))
assert before
assert test('--no-cache') == 1 and test(KOVA_CACHE='0') == 1
assert set(objects.glob('*.o')) == before, 'fresh test populated the object cache'
assert test() == 1, 'old object after a mapped header edit'

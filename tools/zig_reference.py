"""Private std input for builds of the frozen Zig reference only."""
from contextlib import contextmanager
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

# The frozen compiler lacks these entry recipes. Delete when the reference
# lanes move to Kova or Zig retires. Never ignore a compiler or pack error.
MMAP_BINDINGS = ('file_map', 'mapped_bytes', 'file_unmap')
MMAP_CASES = {'ptr_mmap', 'err_ptr_mmap'}


def filter_std(files):
    """Project both the embedded sources and their installed snapshot identically."""
    if b'ptr/mmap.kova' not in files:  # historical snapshots
        return
    del files[b'ptr/mmap.kova']
    os = files[b'os/os.kova'].decode().replace('import std::ptr\n', '')
    for name in MMAP_BINDINGS:
        # With its comment and the blank line after it: the frozen unit tests require formatted std.
        os, count = re.subn(rf'^(?://[^\n]*\n)*pub fn {name}\([^\n]*\{{\n'
                            r'    panic\("the compiler writes this body"\)\n\}\n\n?',
                            '', os, flags=re.M)
        if count != 1:
            raise ValueError(f'expected one frozen reference exception for {name}')
    files[b'os/os.kova'] = os.encode()
    api = files[b'API.txt']
    files[b'API.txt'], count = re.subn(rb'^std::ptr: pub .*\bMmap\b.*\n', b'', api, flags=re.M)
    if count != 3:
        raise ValueError('unexpected Mmap API')


@contextmanager
def checkout(root):
    """Never edit live std: candidate builds can run concurrently with Zig."""
    root = root.resolve()
    if not (root / 'lib/std/ptr/mmap.kova').exists():  # older revisions
        yield root
        return
    with tempfile.TemporaryDirectory(prefix='kova-zig-') as tmp:
        stage = Path(tmp).resolve()
        for name in ('.zig-cache', 'zig-out'):
            (root / name).mkdir(exist_ok=True)
        for path in root.iterdir():
            if path.name not in ('.git', 'lib'):
                (stage / path.name).symlink_to(path)
        shutil.copytree(root / 'lib', stage / 'lib')
        std = stage / 'lib/std'
        files = {p: (std / p.decode()).read_bytes() for p in (b'ptr/mmap.kova', b'os/os.kova', b'API.txt')}
        filter_std(files)
        (std / 'ptr/mmap.kova').unlink()
        for name, data in files.items():
            (std / name.decode()).write_bytes(data)
        yield stage


if __name__ == '__main__':
    with checkout(Path.cwd()) as tree:
        sys.exit(subprocess.call(['zig', 'build', *sys.argv[1:]], cwd=tree))

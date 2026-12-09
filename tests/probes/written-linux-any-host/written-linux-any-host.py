"""Every install, on Linux or a Mac, writes a static executable of pure Kova for each Linux architecture with nothing
but itself (no C compiler); one of the machine's own architecture runs here."""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

kova, scratch = map(Path, sys.argv[1:])
programs = Path(__file__).resolve().parents[2] / 'cases/programs'
hello = scratch / 'hello'
shutil.copytree(programs / 'hello', hello)
lru = scratch / 'lru'
lru.mkdir()
(lru / 'lru.kova').write_text((programs / 'lru/lru.kova').read_text() + '''
fn main() u8 {
    var c = Lru.new(2)
    c->put(1, 10)
    c->put(2, 20)
    c->put(3, 30)
    if c->get(1) == null && c->get(3) == 30 {
        return 42
    }
    return 1
}
''')
# Each Linux target: its ELF machine, and the `uname -m` of a machine that runs it.
TARGETS = {'linux-x86_64': (62, 'x86_64'), 'linux-arm64': (183, 'aarch64')}
PT_DYNAMIC, PT_INTERP = 2, 3


def static_elf(data, machine):
    assert data[:6] == b'\x7fELF\x02\x01', data[:6]  # 64-bit, little-endian
    e_type, e_machine = struct.unpack_from('<HH', data, 16)
    assert (e_type, e_machine) == (2, machine), (e_type, e_machine)  # ET_EXEC
    phoff, = struct.unpack_from('<Q', data, 32)
    phentsize, phnum = struct.unpack_from('<HH', data, 54)
    kinds = {struct.unpack_from('<I', data, phoff + i * phentsize)[0] for i in range(phnum)}
    assert not kinds & {PT_DYNAMIC, PT_INTERP}, kinds


here = os.uname()
for target, (machine, uname) in TARGETS.items():
    for mode in ('dev', 'release'):
        for folder, args, name, ran in ((hello, (), 'hello', (0, b'hello, world\n')), (lru, ('lru.kova',), 'lru', (42, b''))):
            built = subprocess.run([kova, 'build', f'--target={target}', *(('--release',) if mode == 'release' else ()), *args],
                                   cwd=folder, env=dict(os.environ, CC='/dev/null'), capture_output=True, timeout=120)
            # This machine's own target's outputs go where a build without `--target` writes them.
            own = here.sysname == 'Linux' and here.machine == uname
            out = f'kova-out/{mode}/{name}' if own else f'kova-out/{target}/{mode}/{name}'
            assert (built.returncode, built.stdout, built.stderr) == (0, f'{out}\n'.encode(), b''), (target, mode, built)
            static_elf((folder / out).read_bytes(), machine)
            if own:
                run = subprocess.run([folder / out], capture_output=True, timeout=30)
                assert (run.returncode, run.stdout, run.stderr) == (*ran, b''), (target, mode, run)

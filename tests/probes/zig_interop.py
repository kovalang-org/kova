"""External Zig linker/TLS qualification. Never rebuild the library in the consumer."""

import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile


SHARED = 'libunload.dylib' if sys.platform == 'darwin' else 'libunload.so'
STATIC = 'libunload.a'
HOST = """extern fn unload_add(a: u64, b: u64) u64;
extern fn unload_tasks(n: u32) u32;

pub fn main() u8 {
    return @intFromBool(unload_add(2, 3) != 5 or unload_tasks(10) != 42);
}
"""


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def manifest(folder, compiler):
    return dict(source=subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=Path(__file__).parent,
                                               text=True).strip(),
                system=platform.system(), arch=platform.machine(), compiler=compiler,
                libraries={name: digest(folder / name) for name in (STATIC, SHARED)})


def export(folder, kova):
    folder.mkdir()
    inputs = manifest(Path.cwd(), digest(kova))
    for name in inputs['libraries']:
        shutil.copyfile(name, folder / name)
    (folder / 'manifest.json').write_text(json.dumps(inputs, sort_keys=True) + '\n')


def verify(folder, expected):
    path = folder / 'manifest.json'
    if digest(path) != expected:
        raise ValueError('wrong Zig interop manifest')
    inputs = json.loads(path.read_text())
    if manifest(folder, inputs['compiler']) != inputs:
        raise ValueError('wrong Zig interop libraries, source or host')
    return inputs


def check(folder, expected):
    print(verify(folder, expected), flush=True)
    zig = Path(shutil.which('zig')).resolve(strict=True)
    print(f'Zig consumer: {zig} sha256={digest(zig)}', flush=True)
    subprocess.run([zig, 'version'], check=True)
    # Zig's own linker doesn't define _TLS_MODULE_BASE_. Exercise the runtime
    # and heap thread-locals with both Linux linkers, regardless of the default.
    rows = [('host-zig', [], STATIC, ['-lm'])]
    if sys.platform == 'linux':
        rows += [('host-zig-ld', ['-fno-lld'], STATIC, ['-lm']),
                 ('host-lld', ['-fllvm', '-flld'], STATIC, ['-lm'])]
    rows.append(('host-zig-shared', [], SHARED, ['-rpath', str(folder)]))
    with tempfile.TemporaryDirectory() as work:
        (Path(work) / 'host.zig').write_text(HOST)
        for name, flags, library, link in rows:
            command = [str(zig), 'build-exe', *flags, 'host.zig', str(folder / library), '-lc', *link,
                       '-femit-bin=' + name]
            print(' '.join(command), flush=True)
            subprocess.run(command, cwd=work, check=True)
            subprocess.run(['./' + name], cwd=work, check=True)
            print(f'{name}: passed', flush=True)
    verify(folder, expected)


if __name__ == '__main__':
    action, folder, value = sys.argv[1:]
    if action == 'export':
        export(Path(folder), Path(value))
    elif action == 'check':
        check(Path(folder).resolve(), value)
    else:
        sys.exit('expected export or check')

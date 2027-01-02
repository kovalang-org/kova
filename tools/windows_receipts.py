"""Exercise the installed compiler and the published .exe together on native Windows."""
import os
from pathlib import Path
from statistics import median
import subprocess
from time import perf_counter

from windows_target import native


def fixture(root, target, modules, functions):
    # The arithmetic chain from issue 2, including its one-digit edit.
    src = root / 'src'
    src.mkdir(parents=True)
    (root / 'kova.toml').write_bytes(f'name = "release_cache_repro"\nversion = "0.1.0"\ntargets = ["{target}"]\n'.encode())
    imports = ['import std', 'import std::stdout']
    body = ['fn main(args: []String, io: std::Io) !std::IoError {', '    var v: u64 = u64(args.len())']
    for m in range(modules):
        mod = f'm_{m:02}'
        imports.append(f'import release_cache_repro::{mod}')
        body.append(f'    v = {mod}::run(v)')
        lines = []
        for f in range(functions):
            lines.extend([f'fn mix_{f:03}(x: u64) u64 {{',
                          f'    let y: u64 = (x +% {1009+m*113+f*17}) *% {65537+m*17+f*19}',
                          f'    return (y ^ ({17+f%11} +% x)) +% (y >> 5)', '}', ''])
        lines.extend(['pub fn run(input: u64) u64 {', '    var v: u64 = input'])
        lines.extend(f'    v = mix_{f:03}(v)' for f in range(functions))
        (src / mod).mkdir()
        (src / mod / 'functions.kova').write_bytes('\n'.join(lines + ['    return v', '}', '']).encode())
    (src / 'main.kova').write_bytes('\n'.join(imports + [''] + body + ['    try stdout::print("${v}\\n", io)', '}', '']).encode())
    return src / 'm_00/functions.kova'


def check(kova, scratch, env, target):
    env = dict(env, KOVA_INTERNAL_REUSE_REPORT='1')
    for modules, functions in [(1, 1), (64, 128)]:
        for mode in ['release', 'dev']:
            root = scratch / f'{modules}-{mode}'
            leaf = fixture(root, target, modules, functions)
            exe = root / f'kova-out/{mode}/release_cache_repro.exe'
            args = [kova, 'build', '.'] + (['--release'] if mode == 'release' else [])

            def build(hit=False, extra=(), may_fail=False, **variables):
                start = perf_counter()
                p = subprocess.run([*args, *extra], cwd=root, env=env | variables, capture_output=True, timeout=120)
                elapsed = (perf_counter() - start) * 1000
                if not may_fail or not p.returncode:
                    assert p.returncode == 0 and Path(p.stdout.decode().strip()) == exe.relative_to(root), p
                assert (b'reuse: program receipt hit' in p.stderr) == hit, (root, hit, p)
                return elapsed

            def product():
                st = exe.stat()
                return st.st_ino, st.st_mtime_ns, exe.read_bytes()

            cold = build()
            times = []
            before = subprocess.check_output([exe])
            for count in [7, 5]:
                saved = product()
                for _ in range(count):
                    times.append(build(True))
                    assert product() == saved
                if count == 7:
                    st = leaf.stat()
                    leaf.write_bytes(leaf.read_bytes().replace(b'+% 1009)', b'+% 1010)', 1))
                    os.utime(leaf, ns=(st.st_atime_ns, st.st_mtime_ns))
                    edited = build()
                    assert subprocess.check_output([exe]) != before
            fresh = build(extra=['--no-cache'])
            print(f'{target} {modules}x{functions} {mode}: 12/12 receipt hits; ms cold {cold:.2f}, '
                  f'edited {edited:.2f}, unchanged {median(times):.2f}, fresh {fresh:.2f}', flush=True)
            if modules == 1 and mode == 'release':
                misses(kova, root, exe, build)


def misses(kova, root, exe, build):
    # A previous product under the unsuffixed name must never vouch for the .exe.
    build(True)
    good = exe.read_bytes()
    exe.rename(exe.with_suffix(''))
    build()
    assert exe.read_bytes() == good
    build(True)
    st = exe.stat()
    exe.write_bytes(b'!' + good[1:])
    os.utime(exe, ns=(st.st_atime_ns, st.st_mtime_ns))
    build()
    assert exe.read_bytes() == good
    build(True)
    exe.chmod(0o444)
    try:
        build(may_fail=True)
    finally:
        exe.chmod(0o666)
    for _ in range(2):
        build(extra=['--no-cache'])
        build(KOVA_CACHE='0')
        build(kOvA_iNtErNaL_bLoCk_MaP='blocks')
        (root / 'blocks').unlink()

    build(True)
    manifest = root / 'kova.toml'
    manifest.write_bytes(manifest.read_bytes().replace(b'0.1.0', b'0.1.1'))
    build()
    build(True)
    installed = kova.parent / 'kova-runtime/snapshot/manifest'
    original = installed.read_bytes()
    stamp = installed.stat()
    try:
        installed.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        os.utime(installed, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        build()
    finally:
        installed.write_bytes(original)
    build()  # Restoring the bytes changes the installed file's change time again.
    build(True)

    index = kova.parent / 'kova-runtime' / native().runtime / 'runtime-release.idx'
    # An empty index falls back to the archives. A sharing violation leaves its stamp intact.
    import _winapi
    index.touch(exist_ok=False)
    try:
        build()
        build(True)
        held = _winapi.CreateFile(str(index), _winapi.GENERIC_READ, 0, 0, _winapi.OPEN_EXISTING, 0, 0)
        try:
            build()
        finally:
            _winapi.CloseHandle(held)
        build(True)
    finally:
        index.unlink()
    build(True)

    dep = root / 'lib/src/value/value.kova'
    dep.parent.mkdir(parents=True)
    (root / 'lib/kova.toml').write_bytes(b'name = "lib"\nversion = "0.1.0"\npublic = ["value"]\n')
    dep.write_bytes(b'pub fn get() u64 {\n    return 7\n}\n')
    manifest.write_bytes(manifest.read_bytes() + b'\n[deps]\nlib = { path = "lib" }\n')
    main = root / 'src/main.kova'
    main.write_bytes(main.read_bytes().replace(b'import release_cache_repro', b'import lib::value\nimport release_cache_repro')
                     .replace(b'u64(args.len())', b'u64(args.len()) + value::get()'))
    build()
    build(True)
    before = subprocess.check_output([exe])
    dep.write_bytes(dep.read_bytes().replace(b'7', b'8'))
    build()
    assert subprocess.check_output([exe]) != before
    print('Windows receipt misses: missing, decoy, corrupt, read-only, cache off, mixed-case side effect, '
          'manifest, installation, runtime index, dependency', flush=True)

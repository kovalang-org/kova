#!/usr/bin/env python3
"""Capture a Linux x86-64 proof or run a native development seed without its build tree."""
import argparse
from functools import cache
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib


ASSETS = Path('bin/kova-runtime')
MUSL = ASSETS / 'x86_64-linux-musl'
RUNTIMES = {'x86_64': MUSL, 'aarch64': ASSETS / 'aarch64-linux-musl', 'arm64': ASSETS / 'aarch64-macos'}
SYSTEM = {'PATH': '/usr/bin', 'LC_ALL': 'C'}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


# Only the compiler's pinned Git input crosses into a fresh build cache. The
# seed checks BLAKE3 on every resolution; SHA-256 also checks transfers and
# shared build hits without executing a compiler or allowing a repair fetch.
KSTASH = dict(git='https://github.com/kovalang-org/kstash', version='0.1.0',
              hash='b3:3d09c20c9fe4a3ade59fddde4a84a5b1e00430f709d99a89b620aab7a31ca9b3')
KSTASH_ENTRY = Path('kova/deps') / (KSTASH['hash'].replace(':', '-') + '-d7a61deb1c7f8bab')
KSTASH_TREE = '69896ae184dbc1817ca797a6852a146331a7ec1a6626a6a4e8f2e1cfc414c7a8'


def cache_home(env):
    home = env.get('XDG_CACHE_HOME') or (Path(env['HOME']) / '.cache' if env.get('HOME') else None)
    require(home, 'set XDG_CACHE_HOME or HOME for the offline compiler dependency')
    return Path(home)


def verify_dependency(entry):
    require(entry.is_dir() and not entry.is_symlink(),
            f'missing offline compiler dependency: {entry}; run tools/bootstrap/seed.py deps first')
    tree = hashlib.sha256()
    for path in sorted(entry.rglob('*')):
        require(not path.is_symlink(), f'linked compiler dependency: {path}')
        if not path.is_dir():
            require(path.is_file(), f'invalid compiler dependency: {path}')
            tree.update(str(path.relative_to(entry)).encode() + b'\0' + hashlib.sha256(path.read_bytes()).digest())
    require(tree.hexdigest() == KSTASH_TREE, f'wrong SHA-256 for cached kstash: {entry}')


def compiler_deps(root, env, *, stage=True):
    manifest = root / 'compiler/kova.toml'
    deps = tomllib.loads(manifest.read_text()).get('deps', {})
    git = {name: spec for name, spec in deps.items() if 'git' in spec}
    env['GIT_ALLOW_PROTOCOL'] = 'none'
    if not git:
        return
    require(git == {'kstash': KSTASH}, f'unexpected compiler Git dependency or hash in {manifest}')
    dest = cache_home(env) / KSTASH_ENTRY
    if stage:
        source = cache_home(os.environ) / KSTASH_ENTRY
        verify_dependency(source)
        shutil.copytree(source, dest, symlinks=True)
    verify_dependency(dest)


def provision(kova, env):
    entry = cache_home(os.environ) / KSTASH_ENTRY
    if not entry.exists() and not entry.is_symlink():
        if 'GIT_ALLOW_PROTOCOL' in os.environ:
            env = dict(env, GIT_ALLOW_PROTOCOL=os.environ['GIT_ALLOW_PROTOCOL'])
        # Resolve the pinned line with Kova, not a separate Git downloader.
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp)
            (probe / 'src').mkdir()
            (probe / 'src/probe.kova').write_text('pub fn ok() {}\n')
            line = ', '.join(f'{key} = "{value}"' for key, value in KSTASH.items())
            (probe / 'kova.toml').write_text('name = "probe"\nversion = "0.1.0"\n[deps]\nkstash = { ' + line + ' }\n')
            subprocess.run([kova, 'check', '.'], cwd=probe, check=True,
                           env=dict(env, XDG_CACHE_HOME=str(cache_home(os.environ).resolve())))
    verify_dependency(entry)
    print(entry)


def host(*, minimum=(2, 38)):
    system = platform.system(), platform.machine()
    if system == ('Darwin', 'arm64'):
        return {'os': system[0], 'arch': system[1], 'macos': platform.mac_ver()[0]}
    require(system in (('Linux', 'x86_64'), ('Linux', 'aarch64')), f'unsupported seed host: {system}')
    libc = os.confstr('CS_GNU_LIBC_VERSION')
    require(libc and libc.startswith('glibc ') and tuple(map(int, libc.split()[1].split('.'))) >= minimum,
            f'seed requires glibc >= {minimum[0]}.{minimum[1]}, found {libc}')
    return {'os': system[0], 'arch': system[1], 'libc': libc}


@cache
def report_fallback(name):
    print(f'compiler tools: {name} unavailable; using the system linker', file=sys.stderr)


def linker(search=SYSTEM['PATH']):
    directory = os.environ.get('KOVA_TOOL_LINKER_DIR')
    if directory:
        ld = Path(directory).absolute() / 'ld'
        if ld.is_file() and os.access(ld, os.X_OK):
            return ld
        report_fallback(ld)
    elif found := shutil.which('ld.lld', path=search):
        return Path(found).absolute()
    else:
        report_fallback('ld.lld')
    return None


def tools(*, system_ld=False):
    if sys.platform == 'darwin':
        names = ['cc', 'ld']
    else:
        names = ['cc', 'as']
        if system_ld:
            names.append('ld')
        elif shutil.which('ld.lld', path=SYSTEM['PATH']):
            names.append('ld.lld')
    return {name: subprocess.check_output([name, '-v' if name == 'ld' else '--version'], env=SYSTEM,
                                          stderr=subprocess.STDOUT, text=True).splitlines()[0]
            for name in names}


def inventory(root):
    files = {}
    for path in sorted(root.rglob('*')):
        name = str(path.relative_to(root))
        require(not path.is_symlink(), f'unexpected seed symlink: {name}')
        if not path.is_dir() and name != 'manifest.json':
            require(path.is_file(), f'not a regular file: {name}')
            files[name] = [digest(path), path.stat().st_mode & 0o777]
    return files


def runtime_id(root, arch='x86_64'):
    # The static linker falls back to reading archives when even one input is newer.
    directory = root / RUNTIMES[arch]
    inputs = [p for p in directory.iterdir() if p.suffix in ('.a', '.o')]
    for index in directory.glob('*.idx'):
        stamp = index.stat()
        for path in inputs:
            data = path.stat()
            require(data.st_mtime_ns <= stamp.st_mtime_ns and data.st_ctime_ns <= stamp.st_ctime_ns,
                    f'stale {index.name}: {path.name} newer; capture again')
    with (directory / 'runtime-dev.idx').open('rb') as f:
        header = f.read(40)
    require(len(header) == 40 and header.startswith(b'KOVARIX\x03'), 'invalid runtime-dev.idx')
    return header[8:].hex()


def runtime_files():
    yield from ('commit', 'std-prefix.image', 'std-written.pack', 'std-hosted.pack')
    for module in ('checksum', 'crypto', 'math', 'password_kdf'):
        yield f'std/{module}.so'
    musl = MUSL.name
    for name in ('COPYRIGHT', 'Zig-LICENSE', 'mimalloc-LICENSE', 'crt1.o', 'libc.a', 'libcompiler_rt.a',
                 'libkova-heap.a', 'libkova-std.a', 'libzigc.a'):
        yield f'{musl}/{name}'
    for mode in ('dev', 'release'):
        for threads in ('', '-threads'):
            variant = mode + threads
            yield f'{musl}/libkova-runtime-{variant}.a'
            yield f'{musl}/runtime-{variant}.idx'
            for checks in ('', '-checked'):
                yield f'libkova-runtime-{variant}{checks}.so'
                yield f'x86_64-linux-gnu/kova-runtime-{variant}{checks}.o'
        yield f'x86_64-linux-gnu/kova-runtime-{mode}-threads-library.o'


def reader(source):
    # Capture runs in the checkout. Keep run independent of it, including under -I.
    checkout = Path(__file__).resolve().parents[2]
    sys.path.insert(0, str(checkout / 'tools'))
    import cread
    variant = ('linux-x86_64-native' if source == '2dabda44b17ed670bff1783f3aec3f1e72bf2d24'
               else 'linux-x86_64')
    return cread.verified(checkout, variant)


def capture(proof, root):
    # Trust the supplied verification run, not any paths recorded in it (including
    # dev/bin/kova-runtime, an absolute link which can outlive its destination).
    require(host()['arch'] == 'x86_64', 'capture requires a Linux x86-64 proof')
    receipt = (proof / 'compiler.txt').read_text().strip()
    match = re.fullmatch(r'compiler: .+ sha256=([0-9a-f]{64}) source=([0-9a-f]{40})', receipt)
    require(match, 'invalid compiler.txt')
    expected, source = match.groups()
    reference = proof / 'reference'
    require((reference / ASSETS / 'commit').read_text().strip() == source, 'runtime commit mismatch')
    require(digest(proof / 'self/bin/kova') == expected, 'self build mismatch')
    tree = subprocess.check_output(['git', 'rev-parse', source + '^{tree}'], text=True).strip()
    manifest = dict(source=source, tree=tree, host=host(), tools=tools(),
                    origin='verify_switch.py dev/bin/kova; ReleaseFast reference; native development build',
                    receipt=digest(proof / 'compiler.txt'))
    return pack(root, manifest, proof / 'dev/bin/kova', expected, reference, reader(source))


def pack(root, manifest, binary, expected, reference, pair):
    archive = subprocess.check_output(['git', 'archive', manifest['source'], 'lib/std', 'lib/runtime', 'docs'])
    root.mkdir()
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        tar.extractall(root, filter='data')

    def copy(path, name):
        dest = root / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, dest)
        dest.chmod(0o555 if name == 'bin/kova' else 0o444)

    copy(binary, 'bin/kova')
    require(digest(root / 'bin/kova') == expected, 'compiler digest mismatch')
    copy(pair / 'kova_cread.h', 'kit/include/kova_cread.h')
    copy(pair / 'libkova_cread.a', 'kit/lib/libkova_cread.a')
    # Older verified installs predate the external std source binding.
    binding = ASSETS / 'std.inputs'
    if (reference / binding).is_file():
        copy(reference / binding, binding)
    for name in sorted(runtime_files(), key=lambda name: name.endswith('.idx')):
        copy(reference / ASSETS / name, ASSETS / name)
    for path in root.rglob('*'):
        if path.is_file() and not path.is_relative_to(root / 'bin'):
            path.chmod(0o444)
    manifest.update(runtime_id=runtime_id(root), files=inventory(root))
    path = root / 'manifest.json'
    path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
    path.chmod(0o444)
    for directory in [root, *root.rglob('*')]:
        if directory.is_dir():
            directory.chmod(0o555)
    return digest(path)


def verify(root, pin):
    root = root.resolve(strict=True)
    require(':' not in str(root), 'seed path cannot contain a search path separator')
    path = root / 'manifest.json'
    require(not path.is_symlink() and digest(path) == pin, 'seed manifest digest mismatch')
    manifest = json.loads(path.read_text())
    # Public seeds pin the ABI rather than the SDK that produced them.
    expected_host = manifest['host']
    if 'minimum_glibc' in expected_host:
        current = host(minimum=tuple(map(int, expected_host['minimum_glibc'].split('.'))))
        require(current['os'] == 'Linux' and current['arch'] == expected_host['arch'],
                f'wrong seed host: expected {expected_host}')
    elif 'minimum_macos' in expected_host:
        current = host()
        require(current['os'] == 'Darwin' and current['arch'] == expected_host['arch'] and
                tuple(map(int, current['macos'].split('.'))) >= tuple(map(int, expected_host['minimum_macos'].split('.'))),
                f'wrong seed host: expected {expected_host}')
    else:
        require(host() == manifest['host'], f"wrong seed host: expected {manifest['host']}")
        expected_tools = manifest['tools'].copy()
        installed = tools(system_ld='ld' in expected_tools)
        if 'ld.lld' not in installed:
            expected_tools.pop('ld.lld', None)
        require(installed == expected_tools, f"wrong system tools: expected {manifest['tools']}")
    files = inventory(root)
    expected = manifest['files']
    for name in files.keys() | expected.keys():
        require(files.get(name) == expected.get(name), f'missing, unexpected or changed seed file: {name}')
    require(runtime_id(root, manifest['host']['arch']) == manifest['runtime_id'], 'runtime identity mismatch')
    return manifest


def environment(root, pin, work):
    root = root.resolve(strict=True)
    manifest = verify(root, pin)
    # Reproduce seeds that explicitly pin system ld. Otherwise use the usual
    # Linux development linker; GCC looks for ld on PATH.
    system = SYSTEM.copy()
    pinned_ld = 'ld' in manifest['tools'] and not os.environ.get('KOVA_TOOL_LINKER_DIR')
    if manifest['host']['os'] == 'Linux' and not pinned_ld:
        if ld := linker():
            (work / 'ld').symlink_to(ld)
    if manifest['host']['arch'] != 'x86_64':
        system['ZERO_AR_DATE'] = '1'
    kit = root / 'kit'
    # CC splits on spaces. Use the temporary directory even if the seed path contains spaces.
    (work / 'kit').symlink_to(kit)
    return dict(system, PATH=f'{work}:/usr/bin', HOME=str(work), TMPDIR=str(work),
                CC=f'cc -L{work}/kit/lib', CPATH=f'{kit}/include',
                LIBRARY_PATH=f'{kit}/lib',
                KOVA=str(root / 'bin/kova'), KOVA_SELFHOST_RUNTIME_BIN=str(root / 'bin'),
                KOVA_SELFHOST_RUNTIME_ID=manifest['runtime_id'],
                KOVA_SELFHOST_STD_PREFIX=str(root / ASSETS / 'std-prefix.image'),
                KOVA_SELFHOST_STD_SOURCE=str(root / 'lib/std'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    export = commands.add_parser('capture')
    export.add_argument('proof', type=Path)
    export.add_argument('seed', type=Path)
    release = commands.add_parser('capture-release', help='build and check a native release seed from Git')
    shadow = commands.add_parser('shadow-release', help='check a release build from the public Linux x86-64 seed')
    for command in (release, shadow):
        command.add_argument('source', help='full Git commit ID')
        command.add_argument('proof', type=Path, help='new output directory')
    install = commands.add_parser('install-release', help='materialize a checked Linux x86-64 build with cross assets')
    install.add_argument('proof', type=Path)
    install.add_argument('release_sha256', help='digest printed by shadow-release')
    install.add_argument('darwin', type=Path, help='verified SDK transfer directory')
    install.add_argument('darwin_sha256', help='manifest digest from the macOS build job')
    install.add_argument('dest', type=Path, help='new directory for kova and kova-runtime')
    deps = commands.add_parser('deps', help='fetch and verify the compiler Git dependency')
    run = commands.add_parser('run')
    for command in (deps, run):
        command.add_argument('seed', type=Path)
        command.add_argument('sha256')
    run.add_argument('args', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command in ('capture-release', 'shadow-release', 'install-release'):
        tools_dir = Path(__file__).resolve().parents[1]
        sys.path[:0] = [str(tools_dir), str(tools_dir / 'gate')]
        from bootstrap import release_seed
        if args.command == 'install-release':
            release_seed.install(args.proof.resolve(), args.release_sha256, (args.darwin, args.darwin_sha256),
                                 args.dest.absolute())
            return 0
        action = release_seed.capture if args.command == 'capture-release' else release_seed.shadow
        print(action(args.source, args.proof.resolve()))
        return 0
    if args.command == 'capture':
        print(capture(args.proof, args.seed))
        return 0
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
        env = environment(args.seed, args.sha256, Path(tmp))
        if args.command == 'deps':
            return provision(env['KOVA'], env)
        # Only `deps` may fetch, even when running from outside the source tree.
        env['GIT_ALLOW_PROTOCOL'] = 'none'
        if args.args and args.args[0] not in ('--version', 'version', '--help'):
            cwd = Path.cwd()
            for root in (cwd, *cwd.parents):
                if (root / 'compiler/kova.toml').is_file():
                    compiler_deps(root, env)
                    break
        return subprocess.call([env['KOVA'], *args.args], env=env)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'seed: {error}')

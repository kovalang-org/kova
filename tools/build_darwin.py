"""Build the three arm64 macOS cross archives, or static archives for iOS devices and the simulator with --ios."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import tomllib
from typing import NamedTuple

ARCHIVES = ('libkova-std.a', 'libkova-runtime-dev-threads.a', 'libkova-runtime-release-threads.a')
MACOS = 'arm64-apple-macos15.0'
# Each slice of iOS: its folder, its SDK and its target. 17.4 is the first with `os_sync_wait_on_address`.
IOS = {'aarch64-ios': ('iphoneos', 'arm64-apple-ios17.4'),
       'aarch64-ios-simulator': ('iphonesimulator', 'arm64-apple-ios17.4-simulator')}
ENV = dict(PATH='/usr/bin:/bin', LC_ALL='C', SOURCE_DATE_EPOCH='0', ZERO_AR_DATE='1')


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def inputs(root):
    # Compile only this snapshot. Include names as well as contents so that a
    # new header shadowing another on the include path invalidates the archives.
    files = [Path('lib/std/kova.toml')]
    for base in ('lib/std', 'lib/runtime', 'vendor/mimalloc'):
        files.extend(p.relative_to(root) for p in (root / base).rglob('*') if p.suffix in ('.c', '.h', '.S', '.inc'))
    return {str(name): digest(root / name) for name in files}


def key(root):
    # What verify() compares with the checkout.
    return hashlib.sha256(json.dumps([digest(Path(__file__)), inputs(root)], sort_keys=True).encode()).hexdigest()


def verify(root, bundle, expected):
    manifest = bundle / 'manifest.json'
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError(f'missing Darwin archive manifest: {manifest}')
    data = manifest.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError('wrong Darwin archive manifest SHA-256')
    record = json.loads(data)
    if (record.get('host') != 'macos-arm64' or not all(record.get(k) for k in ('sdk', 'sdk_build', 'clang', 'flags'))
            or not all(record.get('tools', {}).get(k) for k in ('clang', 'libtool'))):
        raise ValueError('incomplete Darwin build identity')
    print(f"Darwin C manifest: {expected} SDK {record['sdk']} ({record['sdk_build']}) {record['clang']}", flush=True)
    if record['recipe'] != digest(Path(__file__)) or record['sources'] != inputs(root):
        raise ValueError('Darwin C inputs changed; rebuild the archives on arm64 macOS')
    archives = {}
    for name in ARCHIVES:
        source = bundle / name
        if not source.is_file() or source.is_symlink():
            raise ValueError(f'missing Darwin archive: {source}')
        archives[name] = source.read_bytes()
        if not archives[name] or hashlib.sha256(archives[name]).hexdigest() != record['archives'][name]:
            raise ValueError(f'wrong Darwin archive SHA-256: {name}')
    return archives


def install(root, dest, bundle, expected):
    # Install exactly the bytes checked above, without reopening the bundle.
    archives = verify(root, bundle, expected)
    dest.mkdir()
    for name, data in archives.items():
        (dest / name).write_bytes(data)


class SDK(NamedTuple):
    tools: dict
    sysroot: str
    record: dict


def sdk_inputs(platform_sdk='macosx'):
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise ValueError('expected an arm64 Mac')

    def query(*args):
        return subprocess.check_output(args, env=ENV, text=True).strip()

    def sdk(*args):
        return query('xcrun', '--sdk', platform_sdk, *args)

    tools = {name: Path(sdk('--find', name)) for name in ('clang', 'libtool', 'ld')}
    sysroot = sdk('--show-sdk-path')
    record = dict(host='macos-arm64',
                  recipe=digest(Path(__file__)), sources=inputs(Path.cwd()), env=ENV,
                  sdk=sdk('--show-sdk-version'), sdk_build=sdk('--show-sdk-build-version'),
                  clang=query(tools['clang'], '--version').splitlines()[0],
                  tools={name: digest(path) for name, path in tools.items()})
    return SDK(tools, sysroot, record)


def build(work, dest, *, native_sdk=None, target=MACOS, libraries_only=False):
    # With `target` a slice of iOS, `dest` gets static archives alone, a library's and the checking heap's too.
    ios = target != MACOS
    tools, sysroot, record = native_sdk or sdk_inputs()
    archives = dest
    if native_sdk and not ios:
        archives = dest / 'aarch64-macos'
        archives.mkdir(parents=True)
        (dest / 'std').mkdir()
    for name in record['sources']:
        (work / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(name, work / name)
    if inputs(work) != record['sources']:
        raise ValueError('Darwin sources changed during snapshot')

    def compile_one(source, obj, flags):
        subprocess.run([tools['clang'], *common, '-isysroot', sysroot, *flags, '-c', source, '-o', obj],
                       cwd=work, env=ENV, check=True)
        return obj

    def archive(name, objects):
        subprocess.run([tools['libtool'], *archive_flags, '-o', archives / name, *objects],
                       cwd=work, env=ENV, check=True)

    def shared(name, objects):
        # Neither the install name nor the linker's UUID should depend on the staging path.
        subprocess.run([tools['clang'], *common, '-isysroot', sysroot, '-dynamiclib',
                        '-install_name', f'@rpath/{name}', '-o', dest / name, *objects],
                       cwd=work, env=ENV, check=True)

    common = ['--no-default-config', '-target', target, '-Werror=unguarded-availability',
              '-ffile-prefix-map=lib/=', '-ffunction-sections', '-fdata-sections', '-fvisibility=hidden',
              '-ffp-contract=off', '-fno-math-errno', '-pthread']
    archive_flags = ['-static', '-D']
    release = ['-O2', '-fno-optimize-sibling-calls']
    std = Path('lib/std')
    sources = [Path(s) for s in tomllib.loads((work / std / 'kova.toml').read_text())['c']['sources']]
    dirs = dict.fromkeys(f'-I{std / d}' for s in sources for d in (s.parent, s.parts[0]))
    std_flags = [*release, *dirs, '-include']
    objects = [compile_one(std / s, f'std{i}.o', [*std_flags, std / s.parts[0] / f'{s.parts[0]}_names.h'])
               for i, s in enumerate(sources)]
    archive(ARCHIVES[0], objects)
    if native_sdk and not ios:
        for module in dict.fromkeys(s.parts[0] for s in sources):
            shared(f'std/{module}.dylib', [o for s, o in zip(sources, objects) if s.parts[0] == module])
    heap_flags = ['-O2', '-DNDEBUG', '-Ivendor/mimalloc/include', '-include', 'vendor/mimalloc/kova_names.h']
    # A program's heap goes with its process; a library can be unloaded, and gives its memory back then.
    program_flags = [*heap_flags, '-DMI_SKIP_COLLECT_ON_EXIT=1']
    heap = None if libraries_only else compile_one('vendor/mimalloc/src/static.c', 'heap.o', program_flags)
    runtime = ['-std=gnu11', '-Wno-psabi']
    # The frames a development trace walks, as in build_runtime.py, which isn't sent to the Mac with this file.
    debug = [*release, '-fno-omit-frame-pointer', '-mno-omit-leaf-frame-pointer', '-mllvm', '-enable-shrink-wrap=false']
    dev = [*debug, '-DKOVA_TRACE=1']

    def runtime_objects(options, heap=heap):
        return [compile_one('lib/runtime/object.c', 'object.o', runtime + options), heap]

    if native_sdk:
        library_heap = compile_one('vendor/mimalloc/src/static.c', 'library-heap.o', heap_flags)
    for name, flags, library in zip(ARCHIVES[1:], (dev, release), (debug, release), strict=True):
        stem = name.removesuffix('.a')
        if not libraries_only:
            program = runtime_objects(flags)
            archive(name, program)
            if native_sdk:
                if not ios:
                    shared(stem + '.dylib', program)
                archive(stem + '-checked.a', runtime_objects([*flags, '-DKOVA_LINK_CHECKED_HEAP=1']))
        if native_sdk:
            # A library has no start-up and never traces frames, even in development.
            options = [*library, '-DKOVA_LIBRARY=1']
            if ios:
                options.extend(['-DKOVA_PLAIN_HEAP=1', '-fno-common'])
            archive(stem + '-library.a', runtime_objects(options, library_heap))
    if native_sdk:
        return
    record['flags'] = dict(common=common, archive=archive_flags, std=std_flags, heap=program_flags,
                           runtime=runtime, dev=dev, release=release)
    record['archives'] = {name: digest(dest / name) for name in ARCHIVES}
    manifest = dest / 'manifest.json'
    manifest.write_text(json.dumps(record, sort_keys=True, indent=2) + '\n')
    print(digest(manifest))


def build_ios(work, output, *, libraries_only=False):
    for name, (sdk, target) in IOS.items():
        dest = output.resolve() / name
        dest.mkdir()
        build(work / name, dest, native_sdk=sdk_inputs(sdk), target=target, libraries_only=libraries_only)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    what = parser.add_mutually_exclusive_group(required=True)
    what.add_argument('output', type=Path, nargs='?')
    what.add_argument('--key', action='store_true', help='print a digest of the archives\' inputs, on any machine')
    parser.add_argument('--ios', action='store_true', help=f'build {" and ".join(IOS)} into folders of these names')
    args = parser.parse_args()
    if args.key:
        if args.ios:
            parser.error('--key is for the macOS cross archives only')
        print(key(Path.cwd()))
        raise SystemExit
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        parser.error('run from the repository root on arm64 macOS')
    args.output.mkdir()
    with tempfile.TemporaryDirectory() as tmp:
        if args.ios:
            build_ios(Path(tmp), args.output)
        else:
            build(Path(tmp), args.output.resolve())

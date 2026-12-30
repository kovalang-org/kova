#!/usr/bin/env python3
"""Build the runtime and std with the Android NDK. Run from the checkout root.

  python3 tools/build_android.py DIR

Each triple gets libkova-std.a and libkova-runtime-{dev,release}-threads[-library].a.
The runtime includes its private heap. Link one runtime and std with the same
Clang target, -lm and LINK below. The final link of any shared library that
includes a runtime archive must add -Wl,-z,nodelete so host threads can run
their heap destructors after dlclose. Only the program archives trace development builds.
"""
import argparse
from functools import partial
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

import build_darwin
import build_runtime
import runtime_entries

TARGETS = {'aarch64-linux-android29': 'arm64-v8a', 'x86_64-linux-android29': 'x86_64'}
INSTALL = {'libkova-std.a', *(f'libkova-runtime-{mode}-threads-library.a' for mode in build_runtime.MODES)}
LINK = ['-Wl,-z,max-page-size=16384', '-Wl,-z,defs']
# The heap is private even in a program. Don't change the host's huge-page
# policy or probe /proc/buddyinfo, which an app can't read. Let mimalloc use
# its Android pthread key; a dlopen'd library can't require static TLS.
HEAP = ['-DMI_KOVA_LOCAL_THP=1', '-DMI_NO_THP=1']


def toolchain():
    host = platform.system().lower()
    pinned = os.environ.get('ANDROID_NDK_HOME') or os.environ.get('ANDROID_NDK_ROOT')
    default = 'Library/Android/sdk' if host == 'darwin' else 'Android/Sdk'
    sdk = os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or Path.home() / default
    base = Path(pinned) if pinned else Path(sdk) / 'ndk'
    choices = []
    for ndk in [base] if pinned else base.glob('*'):
        tools = ndk.resolve() / 'toolchains/llvm/prebuilt' / f'{host}-x86_64/bin'
        properties = ndk / 'source.properties'
        if not properties.is_file() or not (tools.parent / 'sysroot/usr/include').is_dir():
            continue
        revision = re.search(r'^Pkg.Revision\s*=\s*(\d+\.\d+\.\d+)\s*$', properties.read_text(), re.M)
        if revision and all(os.access(tools / name, os.X_OK) for name in ('clang', 'llvm-ar', 'ld.lld')):
            choices.append((tuple(map(int, revision[1].split('.'))), tools))
    if not choices or max(choices)[0][0] < 28:
        raise SystemExit(f'no complete stable Android NDK r28+ at {base}; set ANDROID_NDK_HOME or ANDROID_NDK_ROOT')
    version, tools = max(choices)
    print(f'Android NDK {".".join(map(str, version))}: {tools.parents[4]}', flush=True)
    return tools


def compiler(tools, target):
    return [str(tools / 'clang'), '--no-default-config', f'--target={target}', '-fPIC']


def build(tools, target, work, dest, *, libraries_only=False):
    dest.mkdir()
    cc = compiler(tools, target)
    common = ['-ffile-prefix-map=lib/=', '-ffunction-sections', '-fdata-sections', '-fvisibility=hidden',
              '-ffp-contract=off', '-fno-math-errno', '-pthread']
    runtime = ['-std=gnu11', '-Wno-psabi', '-DKOVA_LINK_PRIVATE_HEAP=1']
    heap = ['-O2', '-DNDEBUG', *HEAP, '-Ivendor/mimalloc/include', '-include', 'vendor/mimalloc/kova_names.h']
    std, sources, dirs = build_runtime.std_c()
    entries = runtime_entries.flag(work)
    objects = []

    def compile_one(source, obj, flags):
        extra = [entries] if source == 'lib/runtime/object.c' else []
        subprocess.run([*cc, *common, *flags, *extra, '-c', source, '-o', work / obj],
                       env=build_runtime.C_ENV, check=True)

    for i, s in enumerate(sources):
        names = std / s.parts[0] / f'{s.parts[0]}_names.h'
        # Bionic lacks explicit_bzero. Use the vendored volatile wipe.
        wipe = ['-DLINUX_NO_EXPLICIT_BZERO', '-Wno-#warnings'] if s.name == 'Lib_Memzero0.c' else []
        objects.append((std / s, f'std{i}.o', [*build_runtime.RELEASE, *dirs, *wipe, '-include', names]))
    archives = {'libkova-std.a': [obj for _, obj, _ in objects]}
    objects.append(('vendor/mimalloc/src/static.c', 'heap.o', heap))
    for mode, flags in build_runtime.MODES.items():
        for suffix in ('-library',) if libraries_only else ('', '-library'):
            name = f'libkova-runtime-{mode}-threads{suffix}'
            # A library has no startup that can turn on the checking heap. Let Clang drop it.
            options = ['-DKOVA_LIBRARY=1', '-DKOVA_PLAIN_HEAP=1'] if suffix else ['-DKOVA_TRACE=1'] if mode == 'dev' else []
            objects.append(('lib/runtime/object.c', name + '.o', [*runtime, *flags, *options]))
            archives[name + '.a'] = [name + '.o', 'heap.o']
    build_runtime.parallel([partial(compile_one, *args) for args in objects])
    for name, members in archives.items():
        subprocess.run([tools / 'llvm-ar', 'rcsD', dest / name, *members], cwd=work, check=True)
    # Check even entries no test program calls against the minimum API's stubs.
    for name in archives:
        if name != 'libkova-std.a':
            subprocess.run([*cc, '-shared', *LINK, '-Wl,-z,nodelete', '-Wl,--whole-archive', dest / name, dest / 'libkova-std.a',
                            '-Wl,--no-whole-archive', '-lm', '-o', work / 'check.so'], env=build_runtime.C_ENV, check=True)
    return dict(flags=cc[1:] + common, objects=objects,
                archives={name: build_runtime.digest(dest / name) for name in archives})


def check_install(root):
    for target in TARGETS:
        directory = root / target
        if not directory.is_dir() or {p.name for p in directory.iterdir()} != INSTALL:
            raise ValueError(f'unexpected Android archives: {directory}')
        for name in INSTALL:
            with (directory / name).open('rb') as archive:
                if archive.read(8) != b'!<arch>\n' or not archive.read(1):
                    raise ValueError(f'invalid Android archive: {directory / name}')


def release(dest, work):
    # Only the Linux kits builder needs the NDK. Never use a locally selected SDK here.
    import pinned
    path = pinned.fetch('https://dl.google.com/android/repository/android-ndk-r30-linux.zip',
                        '753611f410d002cfcd3f3dc2ef49aad532089d3180b436c060a90bf0fcb64df2', work / 'ndk.zip')
    subprocess.run(['unzip', '-q', path, '-d', work], check=True)
    ndk = work / 'android-ndk-r30'
    if 'Pkg.Revision = 30.0.16248370' not in (ndk / 'source.properties').read_text().splitlines():
        raise ValueError('wrong Android NDK revision')
    tools = ndk / 'toolchains/llvm/prebuilt/linux-x86_64/bin'
    for target in TARGETS:
        objects = work / target
        objects.mkdir()
        build(tools, target, objects, dest / target, libraries_only=True)
    check_install(dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    dest = parser.parse_args().output.resolve()
    tools = toolchain()
    dest.mkdir(parents=True)
    record = dict(host=tools.parent.name, clang=subprocess.check_output([tools / 'clang', '--version'], text=True).splitlines()[0],
                  ndk=(tools.parents[4] / 'source.properties').read_text().strip(),
                  sources=build_darwin.inputs(Path.cwd()), link=LINK, targets={})
    for target in TARGETS:
        with tempfile.TemporaryDirectory() as work:
            record['targets'][target] = build(tools, target, Path(work), dest / target)
    if build_darwin.inputs(Path.cwd()) != record['sources']:
        raise SystemExit('Android sources changed during build')
    manifest = dest / 'manifest.json'
    manifest.write_text(json.dumps(record, sort_keys=True, indent=2, default=str) + '\n')
    print(build_runtime.digest(manifest))


if __name__ == '__main__':
    main()

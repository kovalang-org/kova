#!/usr/bin/env python3
"""Exercise the native main adapters, including a normal Kova call to main."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from program_exit import capture_to_exit

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from executable import copy_executable  # noqa: E402
from kova_output import executable_path, without_package_banner  # noqa: E402

kova = Path(sys.argv[1]).resolve()
source = r'''import std
import std::env

fn main(args: []String, io: std::Io) u8 {
    if args.len() == 4 {
        if args[0] != "argv_probe" {
            return 10
        }
        return main(args[1..], io)
    }
    if args.len() != 3 || args[0] != "" || args[1] != "two words" || args[2] != "\xff" {
        return 11
    }
    if env::get("KOVA_ARGV_PROBE", io) != "inherited value" {
        return 12
    }
    if env::get("KOVA_ARGV_PANIC", io) == "yes" {
        panic("argv probe panic")
    }
    return 173
}
'''

with tempfile.TemporaryDirectory(prefix='main-parameters-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    env = dict(os.environ, KOVA_ARGV_PROBE='inherited value', TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))
    env.pop('KOVA_ARGV_PANIC', None)
    panic_env = dict(env, KOVA_ARGV_PANIC='yes')
    words = (b'', b'two words', b'\xff')
    pure = root / 'argv_probe.kova'
    pure.write_text(source)
    mixed = root / 'mixed'
    (mixed / 'src').mkdir(parents=True)
    (mixed / 'src' / 'main.kova').write_text(source)
    (mixed / 'kova.toml').write_text('name = "argv_probe"\nversion = "0.1.0"\n\n[c]\nsources = ["probe.c"]\n')
    (mixed / 'probe.c').write_text('void probe(void) {}\n')

    # Prove that `run` of each compiler takes the runtime beside it, even when
    # the ordinary compiler receives the obsolete environment setting: on Linux
    # it loads a shared object. macOS has the thread backend alone, as a `.dylib`
    # for a compiler that loads programs in memory and as the archives of
    # `aarch64-macos` for one that writes and starts an executable.
    linux = sys.platform == 'linux'
    hosted = []
    for compiler, suffix in ((kova, ''), (kova.with_name('kova-threads'), '-threads')):
        bin_dir = root / compiler.name
        support = bin_dir / 'kova-runtime'
        support.mkdir(parents=True)
        installed = bin_dir / compiler.name
        copy_executable(compiler, installed)
        hosted.append(installed)
        for mode in ('dev', 'release'):
            dso = f'libkova-runtime-{mode}{suffix}.so' if linux else f'libkova-runtime-{mode}-threads.dylib'
            (support / dso).symlink_to(kova.parent / 'kova-runtime' / dso)
        if not linux:
            (support / 'aarch64-macos').symlink_to(kova.parent / 'kova-runtime/aarch64-macos')
    hosted_env = dict(env, CC='/dev/null', KOVA_INTERNAL_IO_SELECT='threads')

    def run(argv, benv, **kwargs):
        return subprocess.run(argv, env=benv, capture_output=True, timeout=30, **kwargs)

    def expect_ok(p):
        assert (p.returncode, p.stdout, p.stderr) == (173, b'', b''), p

    def expect_panic(p, status):
        assert p.returncode == status and b'panic: argv probe panic' in p.stderr, p
        assert not p.stdout, p

    for tier in ([], ['--release']):
        for compiler in hosted:
            expect_ok(run([compiler, 'run', *tier, pure, '--', *words], hosted_env))
        expect_panic(run([hosted[0], 'run', *tier, pure, '--', *words], dict(hosted_env, KOVA_ARGV_PANIC='yes')),
                     128 + signal.SIGABRT)
        for target in (pure, mixed):
            p = run([kova, 'build', '--out-dir=.', *tier, target], env, cwd=root)
            assert p.returncode == 0 and not without_package_banner(p.stderr, target, root), p
            exe = executable_path(p.stdout, root)
            argv = [b'argv_probe', *words]
            expect_ok(run(argv, env, executable=exe))
            expect_panic(capture_to_exit(argv, timeout=30, env=panic_env, executable=exe), -signal.SIGABRT)
            exe.unlink()

print('main parameters: argv bytes, inherited environment, recursive call, exit 173 and panic from run, a written '
      'executable and a system link in both tiers; run by both compilers')

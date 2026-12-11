"""The gate's multi-worker and name-lookup executable checks."""

import os
from pathlib import Path
import shutil
import subprocess
import sys


def call(argv, cwd, env, seconds=120):
    return subprocess.run(['timeout', '--kill-after=3s', f'{seconds}s', *argv],
                          check=True, cwd=cwd, env=env)


def epoll(fixture, tier, workers, mode, kova, work):
    work.mkdir()
    source = Path(__file__).resolve().parent / f'epoll-{fixture}'
    cc = ['clang', '-Qunused-arguments']
    flags = ['--release'] if tier == 'release' else []
    if mode == 'threaded':
        kova = kova.with_name('kova-threads')
    else:
        cc.append('-DKOVA_INTERNAL_IO_EPOLL')
    if mode == 'heap':
        flags.append('--internal-checked-heap')
    if mode == 'asan':
        flags.append('--sanitize')
    if mode == 'tsan':
        # --sanitize=thread drops the fixture-specific CC flags.
        cc += ['-fsanitize=thread', '-fno-omit-frame-pointer']
    pkg = work / 'pkg'
    if fixture == 'multi':
        cc.append(f'-DKOVA_INTERNAL_IO_WORKERS={workers}')
        (pkg / 'src').mkdir(parents=True)
        shutil.copy2(source / 'ordered.test.kova', pkg / 'src')
        # A real C input makes a system link, which compiles the runtime from source with CC
        # (KOVA_INTERNAL_RUNTIME_SOURCE) rather than taking the install's runtime, whose worker
        # count is fixed at installation.
        (pkg / 'kova.toml').write_text('name = "epoll_multi"\nversion = "0.1.0"\n\n[c]\nsources = ["side.c"]\n')
        (pkg / 'side.c').write_text('void gate_epoll_side(void) {}\n')
    else:
        cc += ['-Wl,--wrap=getaddrinfo,--wrap=freeaddrinfo']
        shutil.copytree(source, pkg, symlinks=True)
    # CC's defines and ThreadSanitizer reach the runtime only if the build compiles it from
    # source, not the install's object.
    env = dict(os.environ, CC=' '.join(cc), KOVA_INTERNAL_RUNTIME_SOURCE='1',
               # The probe runner's cache, whose C objects the run's probes share.
               XDG_CACHE_HOME=os.environ.get('XDG_CACHE_HOME') or str(work / 'cache'),
               ASAN_OPTIONS='detect_leaks=1:detect_stack_use_after_return=1:halt_on_error=1',
               UBSAN_OPTIONS='halt_on_error=1', TSAN_OPTIONS='halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66')
    if fixture == 'multi':
        call([kova, 'test', *flags, pkg], work, env)
    else:
        call([kova, 'build', '--out-dir=.', *flags, pkg], work, env)
        scenario = 'named' if mode == 'threaded' else 'detached'
        call([sys.executable, source / 'drive.py', './epoll_lookup', scenario], work, env, seconds=20)
    print(f'epoll: {fixture} {tier} {workers} workers {mode}: pass', flush=True)


if __name__ == '__main__':
    fixture, variant, kova, work = sys.argv[1:]
    tier, *count, mode = variant.split('-')
    workers = count[0] if count else 'default'
    if mode in {'heap', 'asan', 'tsan'}:
        kova = os.environ.get('KOVA_PROBE_RELEASE', kova)
    try:
        epoll(fixture, tier, workers, mode, Path(kova), Path(work))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f'epoll: {exc}')

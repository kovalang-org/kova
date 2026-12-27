#!/usr/bin/env python3
"""Run with an installed Linux kova: nice python3 launch-state.py path/to/kova."""
import fcntl
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import test_counts  # noqa: E402

kova = Path(sys.argv[1]).resolve()
probe = Path(__file__).resolve().with_suffix('.c')
signals = (signal.SIGPIPE, signal.SIGIO, signal.SIGCHLD, signal.SIGXFSZ)

with tempfile.TemporaryDirectory(prefix='launch-state-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    so = root / 'probe.so'
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC', '-o', so, probe, '-ldl'],
                   env=env, check=True)
    pkg = root / 'launch_probe'
    (pkg / 'src').mkdir(parents=True)
    (pkg / 'kova.toml').write_text('name = "launch_probe"\nversion = "0.1.0"\n')
    program = root / 'program' / pkg.name
    program.mkdir(parents=True)
    (program / 'main.kova').write_text('fn main() u8 {\n    return 42\n}\n')
    (pkg / 'src/a.test.kova').write_text('test "ordinary entry" {}\n')
    (pkg / 'src/b.test.kova').write_text('''test "expected panic, with a panic note" panics "probe panic" {
    panic("probe panic")
}
''')

    files = (root / 'passed-low', root / 'passed-high')
    with files[0].open('w') as low, files[1].open('w') as high:
        passed = (fcntl.fcntl(low, fcntl.F_DUPFD_CLOEXEC, 29),
                  fcntl.fcntl(high, fcntl.F_DUPFD_CLOEXEC, 103))
        try:
            def run(cmd, ignored, *, caught=0, blocked=False, fd_probe=False, child_status=0):
                def set_signals():
                    for i, sig in enumerate(signals):
                        action = signal.SIG_IGN if ignored & (1 << i) else signal.SIG_DFL
                        signal.signal(sig, (lambda *_: None) if caught & (1 << i) else action)
                    if blocked:
                        signal.pthread_sigmask(signal.SIG_BLOCK, (*signals, signal.SIGUSR1))

                launch_env = dict(env, PROBE_SIGNALS=str(ignored), LD_PRELOAD=str(so),
                                  PROBE_DUMPABLE=str(int(cmd == 'run')))
                if blocked:
                    launch_env['PROBE_BLOCKED'] = '1'
                if fd_probe:
                    launch_env.update(PROBE_FD_LOW=str(passed[0]), PROBE_FD_HIGH=str(passed[1]),
                                      PROBE_FILE_LOW=str(files[0]), PROBE_FILE_HIGH=str(files[1]))
                if child_status:
                    launch_env['PROBE_ABORT' if child_status == -signal.SIGABRT else 'PROBE_EXIT'] = '1'
                p = subprocess.run([kova, cmd, program / 'main.kova' if cmd == 'run' else '.'],
                                   cwd=None if cmd == 'run' else pkg, env=launch_env, capture_output=True,
                                   restore_signals=False, preexec_fn=set_signals,
                                   pass_fds=passed if fd_probe else (), timeout=60)
                want = (child_status or 42) if cmd == 'run' else int(child_status != 0)
                assert p.returncode == want, p
                if cmd == 'run':
                    assert not p.stdout and not p.stderr, p
                else:
                    assert b'launch probe failed' not in p.stdout, p
                    if child_status:
                        if child_status == -signal.SIGABRT:
                            assert b'killed by signal 6' in p.stdout, p
                            assert b'it ended by signal 6, with no panic' in p.stdout, p
                        else:
                            assert b'exited with code 37' in p.stdout, p
                            assert b'wanted a panic' in p.stdout and b'it ended with no panic' in p.stdout, p
                        assert test_counts(p.stdout, 0, 2), p
                    else:
                        assert test_counts(p.stdout, 2), p
                    assert not p.stderr, p

            for cmd in ('run', 'test'):
                for mask in (0, 1, 2, 4, 8):
                    run(cmd, mask)
                run(cmd, 7, fd_probe=True, child_status=37)
                run(cmd, 4, caught=3, blocked=True, child_status=37)
            run('test', 4, child_status=-signal.SIGABRT)
        finally:
            for fd in passed:
                os.close(fd)

print('launch state: native run and test preserve dispositions, blocked mask and exact inherited fds; '
      'only tests are non-dumpable; wait reports nonzero status and SIGABRT under SIGCHLD=SIG_IGN')

#!/usr/bin/env python3
"""Build and run with exactly the selected musl runtime archive installed (Linux, whose programs choose between
epoll and threads), after tests that read their own file, in each runtime, on any host."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from executable import copy_executable  # noqa: E402
from kova_output import test_counts  # noqa: E402

kova = Path(sys.argv[1]).resolve()
support = Path('kova-runtime', f'{os.uname().machine}-linux-musl')
source = '''import std
import std::http
import std::math
import std::process

fn main(io: std::Io) u8 {
    let own_path: String!std::IoError = process::executable(io)
    if own_path.error != null {
        return 2
    }
    if !own_path.ends_with("/static_io") {
        return 3
    }
    if http::percent_encode("x\\0é ") != "x%00%C3%A9%20" {
        return 4
    }
    let values: [_]f64 = [math::cos(0.0), 2.0, -1.0]
    if values.sum() == 2.0 {
        return 42
    }
    return 1
}
'''
mark = '''#c(thread_bound)
fn marked(value: f64) f64 {
    return math::cos(value)
}

'''

with tempfile.TemporaryDirectory(prefix='static-io-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    output = root / 'output'
    output.mkdir()
    for marked in (False, True):
        package = root / ('marked' if marked else 'eligible') / 'static_io'
        package.mkdir(parents=True)
        text = source.replace('math::cos(0.0)', 'marked(0.0)').replace('fn main', mark + 'fn main') if marked else source
        (package / 'static_io.kova').write_text(text)

    in_memory = root / 'in_memory'
    in_memory.mkdir()
    (in_memory / 'self_file.test.kova').write_text('''import std
import std::process
import std::testing

test "self-file" (io: std::Io) panics "from the written test" {
    let path = try process::executable(io)
    testing::expect(path.ends_with("/tests"))
    panic("from the written test")
}
''')
    for mode, flags in (('dev', []), ('release', ['--release'])):
        for runtime, cc in (([], '/dev/null'), (['--internal-checked-heap'], '/dev/null'), (['--sanitize'], 'clang')):
            written_test = subprocess.run([kova, 'test', *flags, *runtime, in_memory / 'self_file.test.kova'],
                                          env=dict(os.environ, CC=cc, TMPDIR=tmp), capture_output=True, timeout=30)
            assert written_test.returncode == 0, written_test
            assert test_counts(written_test.stdout, 1) and not written_test.stderr, written_test
            assert not list(root.glob('kova-*')), list(root.iterdir())
        if sys.platform != 'linux':
            continue

        threaded = kova.with_name('kova-threads')
        for backend, suffix in (('auto', ''), ('threads', '-threads')):
            installed = root / f'{mode}-{backend}'
            (installed / support).mkdir(parents=True)
            copy_executable(kova, installed / kova.name)
            if backend == 'threads':
                copy_executable(threaded, installed / threaded.name)
            # Keep the compiler/runtime identity for a launch without environment pins.
            snapshot = kova.parent / 'kova-runtime/snapshot'
            if snapshot.is_dir():
                (installed / 'kova-runtime/snapshot').symlink_to(snapshot)
            selected = f'libkova-runtime-{mode}{suffix}.a'
            for artifact in (kova.parent / support).iterdir():
                if artifact.name.startswith('libkova-runtime-') and artifact.name != selected:
                    continue
                (installed / support / artifact.name).symlink_to(artifact)

        for package_kind, compiler, selected in (
            ('eligible', kova, 'auto'),
            ('eligible', threaded, 'threads'),
            ('marked', kova, 'threads'),
        ):
            exe = root / f'{mode}-{selected}' / compiler.name
            package = root / package_kind / 'static_io'
            # The single-archive fixture is deliberately incomplete, not a sealed install.
            # Use live std and only this fixture's runtime, never the launcher's full kit.
            env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_SELFHOST_')}
            # An obsolete setting must neither change the selected archive nor suppress the note.
            env.update(CC='/dev/null', TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'),
                       KOVA_SELFHOST_STD_SOURCE=str(Path(__file__).resolve().parents[3] / 'lib/std'),
                       KOVA_INTERNAL_IO_SELECT='threads')
            for command, status in (('build', 0), ('run', 42)):
                build_flags = ['--out-dir=.'] if command == 'build' else []
                p = subprocess.run([exe, command, *build_flags, *flags, package / 'static_io.kova'],
                                   cwd=output, env=env, capture_output=True, timeout=30)
                assert (p.returncode, p.stdout) == (status, b'static_io\n' if build_flags else b''), p
                if package_kind == 'marked':
                    assert p.stderr.startswith(b'note[threaded-io]: ') and p.stderr.count(b'note[threaded-io]: ') == 1, p
                    assert b'`marked`' in p.stderr, p
                else:
                    assert not p.stderr, p
                if command == 'build':
                    p = subprocess.run([output / 'static_io'], cwd=output, env=env, capture_output=True, timeout=30)
                    assert (p.returncode, p.stdout, p.stderr) == (42, b'', b''), p
                    (output / 'static_io').unlink()

if sys.platform == 'linux':
    print('static I/O: automatic, forced threads and thread-bound reach selected the only installed archive in both tiers; written builds and self-file runs exited 42')
else:
    print('static I/O: self-file tests passed in both tiers, plain, under the checking heap and sanitized')

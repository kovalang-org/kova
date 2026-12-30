"""Transfer cross runtimes to a Mac; --release adds Android for every distribution."""
import argparse
import hashlib
import io
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_android  # noqa: E402
import build_runtime as runtime  # noqa: E402
from windows_target import RUNTIMES  # noqa: E402
import build_windows  # noqa: E402
from release import version  # noqa: E402


def build(output, release):
    _, commit = version.checkout(Path.cwd())
    runtime.C_ENV['PATH'] = '/usr/bin'
    resource = subprocess.check_output(['/usr/bin/clang', '--no-default-config', '-print-resource-dir'], text=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / 'kits'
        runtime.build_c(root, Path(tmp) / 'obj', Path(resource.strip()) / 'include', cross=True)
        build_windows.release(root)
        if release:
            build_android.release(root, Path(tmp))
        with tarfile.open(output, 'x:gz') as tar:
            tar.add(root, arcname=commit)
    print(runtime.digest(output))


def install(dest, commit, archive, expected, *, release=False, android_only=False):
    # Unpack the bytes we checked, not a second read of the transfer path.
    data = archive.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError('wrong Linux kit SHA-256')
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            for member in tar:
                if member.name.split('/', 1)[0] != commit:
                    raise ValueError('wrong Linux kit commit')
                if not (member.isdir() or member.isfile()):
                    raise ValueError(f'unexpected Linux kit member: {member.name}')
            tar.extractall(tmp, filter='data')
        root = Path(tmp) / commit
        names = {*runtime.PINS, runtime.BROWSER, 'include', *RUNTIMES}
        if release:
            build_android.check_install(root)
            names.update(build_android.TARGETS)
        if {p.name for p in root.iterdir()} != names:
            raise ValueError('unexpected Linux kit contents')
        for name in build_android.TARGETS if android_only else names:
            (root / name).rename(dest / name)
    print(f'Linux written targets: {commit} {expected}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('--release', action='store_true')
    args = parser.parse_args()
    build(args.output, args.release)

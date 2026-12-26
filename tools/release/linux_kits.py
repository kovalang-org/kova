"""Transfer the Linux, Windows and browser runtimes, to a Mac. The Mac writes its own indexes."""
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_runtime as runtime  # noqa: E402
from windows_target import RUNTIMES  # noqa: E402
import build_windows  # noqa: E402
from release import version  # noqa: E402


def build(output):
    _, commit = version.checkout(Path.cwd())
    runtime.C_ENV['PATH'] = '/usr/bin'
    resource = subprocess.check_output(['/usr/bin/clang', '--no-default-config', '-print-resource-dir'], text=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / 'kits'
        runtime.build_c(root, Path(tmp) / 'obj', Path(resource.strip()) / 'include', cross=True)
        build_windows.release(root)
        with tarfile.open(output, 'x:gz') as tar:
            tar.add(root, arcname=commit)
    print(runtime.digest(output))


def install(dest, commit, archive, expected):
    if runtime.digest(archive) != expected:
        raise ValueError('wrong Linux kit SHA-256')
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        with tarfile.open(archive) as tar:
            tar.extractall(tmp, filter='data')
        root = Path(tmp) / commit
        if {p.name for p in root.iterdir()} != {*runtime.PINS, runtime.BROWSER, 'include', *RUNTIMES}:
            raise ValueError('unexpected Linux kit contents')
        for path in root.iterdir():
            path.rename(dest / path.name)
    print(f'Linux written targets: {commit} {expected}')


if __name__ == '__main__':
    build(Path(sys.argv[1]))

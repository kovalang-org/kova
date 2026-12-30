"""Transfer cross runtimes to a Mac; --release adds Android for every distribution."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_android  # noqa: E402
import build_runtime as runtime  # noqa: E402
from windows_target import RUNTIMES  # noqa: E402
import build_windows  # noqa: E402
from release import kits, version  # noqa: E402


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
            kits.check_mobile(root, build_android.TARGETS, 'Android')
        kits.pack(root, commit, output)


def install(dest, commit, archive, expected, *, release=False, android_only=False):
    with kits.unpack(dest, commit, archive, expected, 'Linux') as root:
        names = {*runtime.PINS, runtime.BROWSER, 'include', *RUNTIMES}
        if release:
            kits.check_mobile(root, build_android.TARGETS, 'Android')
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

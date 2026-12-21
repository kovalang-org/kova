"""Rehearse the arm64 macOS archive without replacing the publishing producer."""
import argparse
import ctypes
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools'), str(ROOT / 'tools/gate')]
from bootstrap import release_seed, seed  # noqa: E402
from release import archive, macos_floor, version  # noqa: E402

TOP = 'kova-macos-arm64'


def build(work, commit, kits):
    proof = work / 'proof'
    receipt = release_seed.shadow(commit, proof, release_seed.MAC)
    print(f'checked macOS build: {receipt}')
    digest = release_seed.install(proof, receipt, kits, work / 'bin', release_seed.MAC)
    macos_floor.check(work / 'bin')
    result = work / f'{TOP}.tar.gz'
    archive.write(result, TOP, archive.files(release_seed.MAC, work), archive.commit_time())
    return result, digest


def smoke(path, release, commit, digest):
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        with tarfile.open(path) as tar:
            tar.extractall(work, filter='data')
        install = work / TOP
        compiler = install / 'kova'
        seed.require(seed.digest(compiler) == digest, 'extracted compiler differs from release C')
        assets = install / 'kova-runtime'
        for library in sorted(assets.rglob('*.dylib')):
            ctypes.CDLL(str(library))
        shutil.copytree(ROOT / 'tests/cases/programs/hello', work / 'hello')
        env = dict(HOME=tmp, PATH='', LC_ALL='C')

        def run(*args, expect=None):
            text = subprocess.check_output(args, cwd=work, env=env, text=True)
            if expect is not None and text != expect + '\n':
                raise ValueError(f'{args}: unexpected output {text!r}')
            print(*args, text.strip(), flush=True)

        run(compiler, 'version', expect=f'kova {release} (commit {commit[:12]})')
        run(compiler, '--internal-verify-std-packs', assets)
        run(compiler, 'run', 'hello', expect='hello, world')
        run(compiler, 'test', 'hello')
        run(compiler, 'build', '--release', 'hello')
        program = work / 'hello/kova-out/release/hello'
        archive.check_macos_link(program, native=True)
        run(program, expect='hello, world')
        seed.require(seed.digest(compiler) == digest, 'extracted compiler changed during smoke test')
        print(f'Executed extracted {digest} on macOS {platform.mac_ver()[0]} {platform.machine()}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kits', type=Path)
    parser.add_argument('sha256')
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    release, commit = version.checkout(ROOT)
    args.out.mkdir()
    first = None
    for prefix in ('first-', 'shifted-path-'):
        with tempfile.TemporaryDirectory(prefix=prefix, dir=args.out.resolve()) as tmp:
            path, digest = build(Path(tmp), commit, (args.kits, args.sha256))
            if first is None:
                first = path.rename(args.out / path.name)
            elif seed.digest(first) != seed.digest(path):
                raise ValueError('macOS archives differ across cold builds')
    print(f'Identical macOS archives including UUIDs and timestamps: {seed.digest(first)}')
    smoke(first, release, commit, digest)


if __name__ == '__main__':
    main()

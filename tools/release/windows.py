"""Build the Windows zip twice with the Linux release compiler and its cross targets.

    python3 tools/release/windows.py --target=windows-arm64 LINUX_INSTALL OUT

LINUX_INSTALL is the extracted release archive from this commit. OUT gets the zip and SHA256SUMS.
"""
import argparse
from pathlib import Path
import sys
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import windows_compiler as compiler  # noqa: E402
from windows_target import DEFAULT, TARGETS  # noqa: E402
from release import archive  # noqa: E402


def build(linux, out, target):
    archive.checked_runtime(linux)
    out.mkdir()
    first = None
    for prefix in ('first-', 'shifted-path-'):
        with tempfile.TemporaryDirectory(dir=out, prefix=prefix) as tmp:
            work = Path(tmp)
            binary = compiler.build(work / 'bin', linux / 'kova', target=target)
            binary.with_suffix('.map').unlink()
            packed = archive.pack(target.name, binary.parent, work)
            if first is None:
                first = packed.rename(out / packed.name)
            elif packed.read_bytes() != first.read_bytes():
                raise ValueError('Windows archives differ across builds')
    with zipfile.ZipFile(first) as z:
        target.check_compiler(zipfile.Path(z, f'{first.stem}/kova.exe'))
        print(f'{first.name}: {first.stat().st_size} bytes; longest path {max(map(len, z.namelist()))} characters')
        for kit in compiler.KITS:
            size = sum(i.compress_size for i in z.infolist() if i.filename.startswith(f'{first.stem}/kova-runtime/{kit}/'))
            if not size:
                raise ValueError(f'missing {kit}')
            print(f'{kit}: {size} compressed bytes')
        for item in sorted(z.infolist(), key=lambda i: -i.compress_size)[:10]:
            print(f'{item.compress_size:10} of {item.file_size:10} bytes  {item.filename}')
    archive.sums(out)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', choices=TARGETS, default=DEFAULT.name)
    parser.add_argument('linux', type=Path)
    parser.add_argument('out', type=Path)
    args = parser.parse_args()
    build(args.linux.resolve(), args.out.resolve(), TARGETS[args.target])

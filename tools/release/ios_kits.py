"""Build the device and simulator libraries once on a Mac with Xcode."""
import argparse
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_darwin  # noqa: E402
import ios_names  # noqa: E402
from release import kits, version  # noqa: E402


def build(output):
    _, commit = version.checkout(Path.cwd())
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / 'ios'
        root.mkdir()
        build_darwin.build_ios(Path(tmp), root, libraries_only=True)
        kits.check_mobile(root, build_darwin.IOS, 'iOS')
        if ios_names.main(root):
            raise SystemExit('unexpected iOS imports')
        kits.pack(root, commit, output)


def install(dest, commit, archive, expected):
    with kits.unpack(dest, commit, archive, expected, 'iOS') as root:
        if {p.name for p in root.iterdir()} != set(build_darwin.IOS):
            raise ValueError('unexpected iOS kit contents')
        kits.check_mobile(root, build_darwin.IOS, 'iOS')
        for name in build_darwin.IOS:
            (root / name).rename(dest / name)
    print(f'iOS libraries: {commit} {expected}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    build(parser.parse_args().output)

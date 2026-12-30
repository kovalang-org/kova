"""Run the iOS cases in a fresh iPhone simulator on Apple silicon."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import build_darwin
import ios_phone
import mobile_lane
import runtime_conformance
import target_cases

sys.path.insert(0, str(target_cases.ROOT / 'tests/probes/ios-object'))
import ios_library  # noqa: E402


def cases(args, kova, scratch, device):
    subprocess.run(['xcrun', '--sdk', 'iphonesimulator', 'clang', '-target', 'arm64-apple-ios17.4-simulator',
                    '-dynamiclib', 'tools/ios_stdio.c', '-o', scratch / 'stdio.dylib'], check=True)
    return mobile_lane.run(args, kova, 'ios-arm64', scratch, os.environ.copy(), 'ios_relay.py', device)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('report', type=Path, nargs='?')
    parser.add_argument('--phone', action='store_true', help='run both installed apps on a connected iPhone')
    parser.add_argument('--team', help='Apple development Team ID for --phone')
    parser.add_argument('--filter')
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()
    if bool(args.report) == bool(args.phone):
        parser.error('give a case report path or --phone --team ID')
    kova = Path(os.environ.get('KOVA', target_cases.DEV_COMPILER)).resolve(strict=True)
    with tempfile.TemporaryDirectory() as tmp:
        scratch = Path(tmp)
        runtime = kova.parent / 'kova-runtime'
        if not any((runtime / name).exists() for name in build_darwin.IOS):
            build_darwin.build_ios(scratch / 'runtime', runtime)
        if args.phone:
            ios_phone.run(kova, scratch, args.team, ios_library.activity_project)
            return 0
        with runtime_conformance.simulator() as device:
            ios_library.activity(kova, scratch, device)
            return cases(args, kova, scratch, device)


if __name__ == '__main__':
    sys.exit(main())

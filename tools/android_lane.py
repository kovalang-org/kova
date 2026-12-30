"""Run the Android cases on ANDROID_SERIAL, with the development compiler and NDK r28+."""

import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import sys
import tempfile

import android_app
import build_android
import runtime_conformance
import target_cases
import mobile_lane

TARGETS = {'android-arm64': 'aarch64-linux-android29', 'android-x86_64': 'x86_64-linux-android29'}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target', choices=TARGETS)
    parser.add_argument('report', type=Path, nargs='?')
    parser.add_argument('--phone', action='store_true', help='only run the installed app, including public HTTPS')
    parser.add_argument('--filter')
    parser.add_argument('--jobs', type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.phone == bool(args.report):
        parser.error('give a report path or --phone')
    target = args.target
    triple = TARGETS[target]
    kova = Path(os.environ.get('KOVA', target_cases.DEV_COMPILER)).resolve(strict=True)
    with ExitStack() as cleanup:
        scratch = Path(cleanup.enter_context(tempfile.TemporaryDirectory()))
        folder = runtime_conformance.android_device(triple, cleanup)
        tools = build_android.toolchain()
        dest = kova.parent / 'kova-runtime' / triple
        if not dest.exists():
            build_android.build(tools, triple, scratch, dest)
        android_app.run(kova, target, triple, tools, scratch, phone=args.phone)
        if args.phone:
            return 0
        env = dict(os.environ, ANDROID_NDK_HOME=str(tools.parents[4]))
        return mobile_lane.run(args, kova, target, scratch, env, 'android_relay.py', folder)


if __name__ == '__main__':
    sys.exit(main())

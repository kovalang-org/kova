#!/usr/bin/env bash
# needs: python3
set -eu
cp "$(dirname "$0")"/*.kova .
# Check the bytes of the report itself, not the separate message that `panics` matches.
python3 -B - "$1" <<'PY'
import subprocess
import sys

run = subprocess.run([sys.argv[1], 'run', 'main.kova'], capture_output=True)
assert run.returncode != 0 and b'panic: ax\0yb at main.kova:3:5\n  in main ' in run.stderr, run
report = subprocess.run([sys.argv[1], 'test', 'reason.test.kova'], capture_output=True)
assert report.returncode == 1, report
assert b'panic: ax\0yb at reason.test.kova:5:5\n        in fail ' in report.stdout, report
assert b'panic: expect failed: s == "x"' in report.stdout and b'y" at reason.test.kova:16:5' in report.stdout, report
PY

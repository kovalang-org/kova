"""Run a fuzzer against a compiler that gives up on checks containing a chosen string."""

from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


def stand_in(directory, given_up):
    # Hundreds of invocations per run. Only checks need Python, and none need site or pathlib.
    kova = Path(directory) / 'kova'
    kova.write_text(f'''#!/bin/sh
[ "$1" = check ] || exit 0
exec {shlex.quote(sys.executable)} -S - <<'PY'
import os
for root, _, files in os.walk('.'):
    for name in files:
        if name.endswith('.kova'):
            with open(os.path.join(root, name)) as source:
                if {given_up!r} in source.read():
                    print("a.kova:1:1: error[cannot-check]: the compiler can't check this construct yet: it may be right")
                    raise SystemExit(1)
PY
''')
    kova.chmod(0o755)
    return kova


def run_with_declines(driver, seeds, given_up):
    with tempfile.TemporaryDirectory() as tmp:
        done = subprocess.run([sys.executable, '-B', driver, 'run', '--seeds', seeds, '--kova', stand_in(tmp, given_up),
                               '--out', Path(tmp) / 'out'], capture_output=True, text=True)
        return done.returncode, done.stdout

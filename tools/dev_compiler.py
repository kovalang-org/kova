#!/usr/bin/env python3
"""Build this checkout's development compiler from the public bootstrap seed, without Zig.

  python3 tools/dev_compiler.py

It replaces kova-out/compiler and prints kova-out/compiler/bin/kova, which finds its runtime and std beside it and
has its threaded twin, kova-threads, there too. The seed and the compiler's Git dependency are fetched on first use.
The compiler builds itself until two generations agree (verify_switch.py's bootstrap), so don't edit compiler/ or
lib/ meanwhile. On Linux it links for both Linux targets; on a Mac, for macOS alone.
`tools/test.py fast` keeps a compiler of its own; this one is for running tools and programs by hand, and is what
remote_run.py builds on another host.
"""

import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'kova-out/compiler'
KOVA = OUT / 'bin/kova'


def provision():
    """The public seed and the compiler's Git dependency, fetched only if missing."""
    import seed_build
    import workflow
    pin = seed_build.PUBLIC[workflow.host_target()].manifest
    try:
        seed = seed_build.location(pin)
    except ValueError:
        workflow.install_seed()
    else:
        subprocess.run([sys.executable, '-I', '-S', ROOT / 'tools/bootstrap/seed.py', 'deps', seed, pin], check=True)


def main():
    if len(sys.argv) > 1:
        sys.exit(__doc__)
    sys.path.insert(0, str(ROOT / 'tools/gate'))
    import verify_switch

    def git(*args):
        return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()

    source = git('rev-parse', 'HEAD') + ('\nmodified' if git('status', '--porcelain') else '')
    stage = OUT.with_name('compiler.new')
    shutil.rmtree(stage, ignore_errors=True)
    stage.parent.mkdir(exist_ok=True)
    # Only the compiler's path goes to stdout, for `kova=$(python3 tools/dev_compiler.py)`; the build's log to stderr.
    stdout = os.dup(1)
    os.dup2(2, 1)
    try:
        provision()
        binary, _ = verify_switch.bootstrap(ROOT, stage, source, mode='hosted' if sys.platform == 'linux' else 'install',
                                            threaded=True)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f'dev_compiler: {error}')
    (stage / 'bin').symlink_to(os.path.relpath(binary.parent, stage))
    shutil.rmtree(OUT, ignore_errors=True)
    stage.rename(OUT)  # the install pins its files' identities, which a rename keeps
    sys.stdout.flush()
    os.dup2(stdout, 1)
    print(KOVA)


if __name__ == '__main__':
    main()

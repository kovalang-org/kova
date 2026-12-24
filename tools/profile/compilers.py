"""Release builds of this checkout's compiler that differ only in how its code is laid out."""
from pathlib import Path
import shutil
import subprocess
import sys

from workloads import ROOT  # noqa: F401  first: it finds the modules below
import cread
from target_cases import host_target
import verify_switch


def environment(work, **more):
    """What a release build of the compiler gets: the pinned C reader, and a linker that is quick with its size."""
    env = dict(PATH='/usr/bin:/bin', LC_ALL='C', HOME=str(work / 'home'), TMPDIR=str(work),
               XDG_CACHE_HOME=str(work / 'cache'), **more)
    return cread.tool_env(env | cread.compiler_env(ROOT, host_target()))


def build(base, dest, **settings):
    """Builds the compiler with the one installed at BASE, under SETTINGS (KOVA_INTERNAL_...), and installs it at DEST
    over BASE's runtime and packs, which must be of the same sources. Returns DEST/bin/kova."""
    work = dest / 'work'
    shutil.rmtree(dest, ignore_errors=True)
    (work / 'home').mkdir(parents=True)
    env = environment(work, KOVA_CACHE='0') | settings
    command = [base / 'bin/kova', 'build', '--no-cache', '--release', f'--out-dir={work / "out"}', 'cmd/kova']
    with open(dest / 'log', 'wb') as log:
        done = subprocess.run(command, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
    if done.returncode:
        raise SystemExit(f'building {dest.name}: exit {done.returncode}\n{(dest / "log").read_text()[-2000:]}')
    (dest / 'bin').mkdir()
    kova = Path(shutil.move(work / 'out/kova', dest / 'bin/kova'))
    verify_switch.cross_install(ROOT, base, dest, None)
    shutil.rmtree(work)
    return kova


def installed():
    """This commit's release compiler; refuses uncommitted changes."""
    return Path(subprocess.check_output([sys.executable, ROOT / 'tools/kova_at.py', 'HEAD'], text=True).strip())


def cache():
    """Where fetched programs stay."""
    path = Path('/var/tmp') / 'kova-base/programs'
    path.mkdir(parents=True, exist_ok=True)
    return path

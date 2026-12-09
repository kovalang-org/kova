#!/usr/bin/env python3
"""Check a code address erasure and per-test native root selection in both tiers."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import selected_test_fragments, summary, test_counts  # noqa: E402
import tempfile

kova = Path(sys.argv[1]).resolve()
probes = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory(prefix='tags-format-', dir=os.environ.get('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))

    def fixture(name):
        pkg = root / name
        pkg.mkdir()
        source = pkg / f'{name}.test.kova'
        shutil.copyfile(probes / source.name, source)
        return source

    def run(pkg, mode, *, test=None):
        args = [kova, 'test', *mode]
        if test is not None:
            args.extend((f'--internal-test={test}', '--internal-test-fragments'))
        return subprocess.run([*args, pkg], env=dict(env, CC='/dev/null'),
                              capture_output=True, timeout=60)

    def pair(pkg, mode, passed, attempted, test=None, *, eligible=None):
        native = run(pkg, mode, test=test)
        stderr = native.stderr
        if test is not None:
            fragments, stderr = selected_test_fragments(stderr)
            assert fragments is not None, native
        assert (native.returncode, stderr) == (int(passed != attempted), b''), native
        counts = summary(native.stdout)
        assert counts and (counts.total, counts.passed, counts.eligible) == (attempted, passed, eligible), native
        return native.stdout

    # A code address erased to a void pointer compiles and runs.
    pkg = fixture('ptr_code_erasure')
    for mode in ([], ['--release']):
        native = subprocess.run([kova, 'test', *mode, pkg], capture_output=True, timeout=60, env=dict(env, CC='/dev/null'))
        assert (native.returncode, native.stderr) == (0, b'') and test_counts(native.stdout, 1), native
    print('Code address erasure to void: runs in both tiers', flush=True)

    pkg = fixture('tagged_places')
    for mode in ([], ['--release']):
        pair(pkg, mode, 1, 1, 'a mutable match edits both fields in the item it selects once', eligible=3)
        pair(pkg, mode, 1, 1, 'a field taken from a placed enum leaves its sibling live', eligible=3)
        pair(pkg, mode, 1, 1, 'a partial result cleans only its live payload fields or its whole error', eligible=3)
    print('tagged_places: mutable match, enum take and partial result pass in both tiers', flush=True)

    pkg = fixture('owner_graph')
    for mode in ([], ['--release']):
        out = pair(pkg, mode, 3, 4)
        assert b'Fault.Bad{ text: "a" }' in out, out
        pair(pkg, mode, 1, 1, 'replace a field of an own parameter, then move the whole', eligible=4)
        pair(pkg, mode, 1, 1, 'replace through a writable name and move the owner after the last use', eligible=4)
    print('owner_graph: 2 selected tests pass in development and release')

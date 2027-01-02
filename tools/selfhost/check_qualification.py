"""Check every case cold and hold the reviewed ones to their recorded results, without a std image or packs."""

import io
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time

import cases_runner as runner
import check_baseline as baseline
import check_contract as contract
import check_inventory
import oracle


def target_skips(paths):
    for path in paths:
        for need in contract.case_files.needs(path):
            if need.startswith('targets:') and (reason := contract.case_files.target_skip(need)):
                yield path.name, f'{reason}, which its `needs.txt` names; expected.txt kept'
                break


def validate(paths, receipt, *, frozen=None, inventory=False):
    statuses, skips, _ = json.loads((receipt / 'summary.json').read_text())
    expected = dict(target_skips(paths)) if inventory else {}
    if skips != expected or statuses != {p.name: 'not-run' if p.name in expected else 'pass' for p in paths}:
        raise ValueError(f'incomplete check report or wrong skips: expected {expected}, got {skips}')
    count, rows = 0, []
    for path in paths:
        trace = receipt / path.name
        if path.name in expected:
            if trace.exists() or trace.is_symlink():
                raise ValueError(f'unexpected trace for skipped case {path}')
            print(f'skip {path.name}: {expected[path.name]}')
            continue
        case = frozen[path.relative_to(oracle.CASES).as_posix()] if frozen is not None else None
        n, results = contract.validate(
            path, case.required if case else (), trace, case.bindings if case else {},
            case.expectations if case else [], setup=baseline.SOURCE, sidecars=False,
            lane_root=receipt.parent, inventory_reader=check_inventory.completed if inventory else None)
        count += n
        rows.extend(results)
    if inventory:
        if not count:
            raise ValueError('no observed check actions')
        print(f'check inventory: {len(paths)} cases, {len(skips)} skipped, {count} actions')
    return count, rows


def collect(compiler, receipt, observer):
    root = receipt.parent
    exe = root / 'active/bin/kova'

    def observe(side):
        oracle.install(compiler, exe.parent)
        observer(side)

    oracle.collect(exe, root, observe, receipt)


def frozen_inputs(root, inputs, candidate):
    """Give the candidate the producer's std and a declarations image it writes from exactly those sources."""
    # Checked-body spans refer to the exact std sources embedded in the producer.
    producer = '2dabda44b17ed670bff1783f3aec3f1e72bf2d24'
    archive = subprocess.check_output(['git', 'archive', producer, 'lib/std'], cwd=oracle.ROOT)
    with tarfile.open(fileobj=io.BytesIO(archive)) as sources:
        sources.extractall(root, filter='data')
    std = root / 'lib/std'
    # The producer read `\0` before an octal digit as a NUL; the language has since refused it. Only the generated
    # tables hold one, and they write a backslash as `\x5C`, so each `\0` in them is an escape of its own.
    for name in ('regex', 'unicode'):
        tables = std / name / 'tables.kova'
        tables.write_bytes(re.sub(rb'\\0(?=[0-7])', rb'\\x00', tables.read_bytes()))
    # A callback was `export fn` there, and is a `c fn` now. The spaces keep every later span where it was.
    for name in ('os/os.kova', 'testing/testing.kova'):
        source = std / name
        source.write_bytes(source.read_bytes().replace(b'export fn', b'c      fn'))
    # Every built-in type needs a line in std. Those added to the language since come last, after every span.
    with (std / 'builtin.kova').open('a') as lines:
        for name in ('u128', 'i128', 'u256', 'i256'):
            lines.write(f'\npub builtin {name} implements std::Equality, std::Order, std::Hash\n')
    image = std_image(candidate, std, root / 'std-image', inputs[runner.BOOTSTRAP_ID])
    return inputs | {'KOVA_SELFHOST_STD_SOURCE': str(std), 'KOVA_SELFHOST_STD_PREFIX': str(image)}


def std_image(candidate, std, assets, build):
    # Without an image the compiler checks std in the same arena as the package
    # and reuses no summaries, so it cannot replay the baseline's warm checks.
    # The compiler uses the image only if it decodes and std.inputs names this
    # build and the digest of the source directory. Otherwise it reads the
    # sources: a warning or the lost replay then fails parity.
    sys.path.insert(0, str(oracle.ROOT / 'tools/gate'))
    sys.path.insert(0, str(oracle.ROOT / 'tools'))
    try:
        from std_objects import std_digest
    finally:
        del sys.path[:2]
    assets.mkdir()
    image = assets / 'std-prefix.image'
    env = {'PATH': '/usr/bin', 'LC_ALL': 'C', 'HOME': str(assets), 'TMPDIR': str(assets),
           'KOVA_SELFHOST_STD_SOURCE': str(std), runner.BOOTSTRAP_ID: build}
    subprocess.run([candidate, '--internal-std-prefix-image', image, '--frozen'], env=env, check=True)
    if not image.is_file() or not image.stat().st_size:
        raise ValueError('candidate wrote no std declarations image')
    names = sorted(os.fsencode(path.relative_to(std)) for path in std.rglob('*') if not path.is_dir())
    identity = bytes.fromhex(build)
    digest = std_digest(identity, {name: (std / os.fsdecode(name)).read_bytes() for name in names})
    (assets / 'std.inputs').write_bytes(identity + digest)
    return image


def qualify(args, paths, health_paths):
    started = time.monotonic()
    os.umask(0o022)
    inputs = runner.bootstrap_inputs()
    for path in health_paths:
        oracle.require_local_links(path)
    print(f'check qualification: {len(paths)} parity, {len(health_paths)} inventory', flush=True)
    with tempfile.TemporaryDirectory(prefix='kova-command-', dir=args.scratch) as work:
        root = Path(work).resolve()
        left, right = root / 'reference', root / 'candidate'
        frozen = baseline.load(root)
        parity_inputs = frozen_inputs(root, inputs, args.candidate)
        for path in paths:
            case = frozen[path.relative_to(oracle.CASES).as_posix()]
            decision = left / path.name / 'run-eligible'
            decision.parent.mkdir(parents=True)
            decision.write_bytes(b'1' if case.run_eligible else b'0')
        parity = oracle.check_observer(paths, args.jobs, reference=left, candidate_inputs=parity_inputs)
        inventory = oracle.check_observer(health_paths, args.jobs, inventory=True, candidate_inputs=inputs)
        collect(args.candidate, right, parity)
        _, rows = validate(paths, right, frozen=frozen)
        collect(args.candidate, root / 'inventory', inventory)
        count, _ = validate(health_paths, root / 'inventory', inventory=True)
        print(f'check no-crash: {count} actions, 0 failures')
    return rows, time.monotonic() - started

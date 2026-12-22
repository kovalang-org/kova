"""Cold, independently selectable replacements for the absent-sidecar check comparison."""

import io
import json
import os
from pathlib import Path
import shutil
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


def collect(compiler, receipt, observer, *, record=False):
    root = receipt.parent
    exe = root / 'active/bin/kova'

    def observe(side, i):
        oracle.install(compiler, exe.parent, sidecars=False)
        if record:
            runner.record(side)
        observer(side, i)

    oracle.collect(exe, root, observe, receipt)


def frozen_inputs(root, inputs, candidate):
    """Give the candidate the producer's std and a declarations image it writes from exactly those sources."""
    # Checked-body spans refer to the exact std sources embedded in the producer.
    producer = '2dabda44b17ed670bff1783f3aec3f1e72bf2d24'
    archive = subprocess.check_output(['git', 'archive', producer, 'lib/std'], cwd=oracle.ROOT)
    with tarfile.open(fileobj=io.BytesIO(archive)) as sources:
        sources.extractall(root, filter='data')
    std = root / 'lib/std'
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
    subprocess.run([candidate, '--internal-std-prefix-image', image], env=env, check=True)
    if not image.is_file() or not image.stat().st_size:
        raise ValueError('candidate wrote no std declarations image')
    names = sorted(os.fsencode(path.relative_to(std)) for path in std.rglob('*') if not path.is_dir())
    identity = bytes.fromhex(build)
    digest = std_digest(identity, {name: (std / os.fsdecode(name)).read_bytes() for name in names})
    (assets / 'std.inputs').write_bytes(identity + digest)
    return image


def qualify(args, paths, health_paths, ratchet):
    started = time.monotonic()
    os.umask(0o022)
    inputs = runner.bootstrap_inputs()
    for path in health_paths:
        oracle.require_local_links(path)
    print(f'check qualification: {args.qualify}, {len(paths)} parity, {len(health_paths)} inventory', flush=True)
    with tempfile.TemporaryDirectory(prefix='kova-command-', dir=args.scratch) as work:
        root = Path(work).resolve()
        left, right = root / 'reference', root / 'candidate'
        if args.qualify != 'baseline-python':
            tool = shutil.copy2(args.runner.resolve(strict=True), root / 'cases')
        frozen = baseline.load(root)
        if args.qualify == 'live-python':
            reference = oracle.install(args.reference, root / 'probe', sidecars=False)
            (reference.parent / 'kova-runtime/commit').unlink(missing_ok=True)
            oracle.check_installed(False, [reference], root)
            collect(reference, left, oracle.case_observer(tool, paths, args.jobs, 'command', {
                'KOVA_CASE_TRACE_COMMANDS': ','.join(runner.COMMANDS),
            }), record=True)
            validate(paths, left)
            frozen = None
            parity_inputs = inputs
        else:
            parity_inputs = frozen_inputs(root, inputs, args.candidate)
            for path in paths:
                case = frozen[path.relative_to(oracle.CASES).as_posix()]
                decision = left / path.name / 'run-eligible'
                decision.parent.mkdir(parents=True)
                decision.write_bytes(b'1' if case.run_eligible else b'0')

        if args.qualify == 'baseline-runner':
            env = {'KOVA_CASE_TRACE_COMMANDS': 'check'}
            parity = oracle.case_observer(tool, paths, args.jobs, 'command',
                                          parity_inputs | env | {'KOVA_CASE_TRACE_REFERENCE': str(left)})
            inventory = oracle.case_observer(tool, health_paths, args.jobs, 'command',
                                             inputs | env | {'KOVA_SELFHOST_INVENTORY': '/dev/stderr'})
        else:
            parity = oracle.check_observer(paths, args.jobs, reference=left, candidate_inputs=parity_inputs)
            inventory = oracle.check_observer(health_paths, args.jobs, inventory=True, candidate_inputs=inputs)
        collect(args.candidate, right, parity, record=args.qualify == 'baseline-runner')
        _, rows = validate(paths, right, frozen=frozen)
        if frozen is None:
            rows = [row for row in runner.compare_cases(paths, [left, right], 'absent', ratchet=True)
                    if row[1:5] in ratchet]
        collect(args.candidate, root / 'inventory', inventory)
        count, _ = validate(health_paths, root / 'inventory', inventory=True)
        print(f'check no-crash: {count} actions, 0 failures')
    return rows, [], time.monotonic() - started

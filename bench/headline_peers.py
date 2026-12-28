"""Refresh Kova against a complete headline, using C as a live control."""
import hashlib
import json
import os
from pathlib import Path
from statistics import median

from common import ROOT, chosen
import headline_summary as h
import scoreboard_inputs as inputs

CONTROL = 'c-handwritten'
LIMIT = .01


def fingerprint(conf):
    # Hash the actual ports, drivers and timing code, not the revision of the compiler being compared.
    bench = ROOT / 'bench'
    files = {p.name: inputs.digest(p) for pattern in ('*.py', '*.c') for p in bench.glob(pattern)}
    cargo = {Path(os.environ.get('CARGO_HOME', Path.home() / '.cargo'))}
    for key in h.ROWS:
        directory = bench / inputs.package_dir(key.removesuffix('-main'))
        # A new Go file or Rust build script participates even before it is tracked.
        files[key] = {name: inputs.file_hashes(directory / name) for name in ('c', *h.LANES[2:])}
        files[key]['kova'] = inputs.file_hashes(directory / 'kova', '*.kova')
        files[key]['manifest'] = inputs.digest(directory / 'kova/kova.toml')
        cargo.update(parent / '.cargo' for parent in (directory, *directory.parents))
    for folder in cargo:
        for name in ('config', 'config.toml'):
            if (path := folder / name).is_file():
                files[str(path)] = inputs.digest(path)
    key = hashlib.sha256(Path('/etc/machine-id').read_bytes())
    settings = {k: conf.get(k) for k in ('reps', 'machine', 'hold_tests', 'bench_mode', 'timing_cpu')}
    key.update(json.dumps([files, settings, inputs.tools(conf['timing_cpu'])], sort_keys=True).encode())
    return key.hexdigest()


def complete(data, lanes):
    conf = data['config']
    return (data['schema'] == 3 and conf.get('headline') and not conf['smoke'] and conf['reps'] == h.REPS
            and h.receipt_lanes(data) == lanes and set(data['results']) == set(data['prepare']['rows']) == set(h.ROWS)
            and all(not row['errors'] and all(lane in row['checks'] and len(chosen(row, lane, h.REPS)) == h.REPS
                                              for lane in lanes) for row in data['results'].values()))


def control(data):
    return {key: median(s['wall_ns'] for s in chosen(row, CONTROL, h.REPS)) for key, row in data['results'].items()}


def refresh(base, live):
    """Return None rather than carry a single unqualified sample forward."""
    if (not complete(live, h.LANES[:2]) or not complete(base, h.LANES)
            or base['config'].get('fingerprint') != live['config'].get('fingerprint')
            or base['prepare']['frozen'] != live['prepare']['frozen']
            or base['prepare']['tools'] != live['prepare']['tools'] or base['prepare']['rows'] != live['prepare']['rows']
            or any(base['host'].get(k) != live['host'].get(k) for k in ('isolated', 'cpus', 'affinity'))):
        return None
    # Always compare against the original session; small changes must not accumulate across refreshes.
    anchor = base.get('peers') or dict(date=base['date'], git=base['prepare']['git'], control=control(base))
    for key, value in control(live).items():
        old = anchor['control'][key]
        if old <= 0 or abs(value - old) > LIMIT * old:
            print(f'{key}: C moved from {old} to {value} ns; measuring all languages')
            return None
    live['peers'] = anchor
    live['config']['lanes'] = list(h.LANES)
    for key, row in live['results'].items():
        old = base['results'][key]
        package = live['prepare']['rows'][key]['package']
        for lane in h.LANES[2:]:
            row['samples'].extend(chosen(old, lane, h.REPS))
            row['checks'][lane] = old['checks'][lane]
            row['spread'][0][lane] = old['spread'][0][lane]
            live['prepare']['packages'][package]['lanes'][lane] = base['prepare']['packages'][package]['lanes'][lane]
    return live

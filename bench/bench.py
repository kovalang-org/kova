#!/usr/bin/env python3
"""Measure runtime CPU time and peak RSS, and compiler CPU time and memory."""

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import signal
import statistics
import subprocess as sp
import sys
import time

import build_cost
import build_job
from common import (ROOT, capture, cell, chosen, counts, executable, measured, memory, memory_report, pair, perf, ratio,
                    refusal, spread, table, uptime, values)
from executable import copy_executable
import frontend_row
import headline_summary
from kova_output import build_output_flags, executable_path, without_package_banner
import references
import results_summary
import spills
import scoreboard_inputs as inputs
from scoreboard_inputs import digest
from shared_host import SHARED_HOST, TIMING_CPU, TIMING_ONLY

HEAVY = ROOT / 'tools/heavy.sh'
EVENTS = ('cycles:u', 'instructions:u', 'branch-misses:u')
HEADLINE = ('cpu_us', 'max_rss_kib', 'wall_ns')
ENV = {'PATH': os.environ['PATH'], 'LC_ALL': 'C', 'TZ': 'UTC',
       'GOMAXPROCS': '1'}
SCRIPT = [sys.executable, '-B', str(Path(__file__).resolve())]
TARGETS = Path(__file__).resolve().with_name('targets.py')
NOISY, NOISY_FULL = .05, inputs.REPEAT_OVER  # spread flagged; --full repeats a row over its limit
DRIFT = .10  # Kova via C live / cached CPU beyond this is flagged
CPU_SYSFS = Path('/sys/devices/system/cpu')
RUN_TIMEOUT = 300  # s per program run; the longest full input takes about 35 s


def save(path, data):
    tmp = path.with_suffix('.tmp')
    tmp.write_text(json.dumps(data, indent=2) + '\n')
    tmp.replace(path)


def read(path):
    return json.loads(path.read_text())


def native(out, kova, src, name, counted):
    out.mkdir(parents=True)
    selected = out / 'selected.jsonl'
    output_flags = build_output_flags(kova)
    command = [str(kova), 'build', '--release', *output_flags, spills.FLAG + str(selected), str(src)]
    tmp = out / 'tmp'
    tmp.mkdir()
    env = dict(ENV, CC='/bin/false', TMPDIR=str(tmp), XDG_CACHE_HOME=str(out / 'cache'))
    build_perf = out / 'compile.perf'
    full = perf(build_perf, ('instructions:u',), command) if counted else command
    with (out / 'build.log').open('w') as log:
        p = sp.run(full, cwd=out, env=env, stdout=sp.PIPE, stderr=log, text=True, timeout=180)
    if p.returncode:
        with (out / 'build.log').open('a') as log:
            log.write(p.stdout)
        raise ValueError(('decline: ' if p.returncode == 125 else '')
                         + build_job.logged_failure(command, p.returncode, out / 'build.log'))
    # Compilers predating published paths wrote the binary in the working directory.
    exe = executable_path(p.stdout, out) if output_flags else out / name
    diagnostics = without_package_banner((out / 'build.log').read_text(), src, out).strip()
    if diagnostics:
        raise ValueError(f'nonempty build diagnostics: {diagnostics.splitlines()[0]} ({out / "build.log"})')
    elf = inputs.require_static(exe)
    code_bytes = sum(int(fields[4], 16) for line in elf.splitlines()
                     if (fields := line.split()) and fields[0] == 'LOAD' and 'E' in fields[6:-1])
    allocation = spills.decode(selected, out / 'selected.bin', out / 'functions.jsonl')
    return {'exe': str(exe), 'sha256': digest(exe), 'build': command, 'env': env,
            'bytes': exe.stat().st_size, 'code_bytes': code_bytes, 'static': vars(allocation),
            'compile': counts(build_perf, ('instructions:u',)) if counted else {}}


def reference_info(package, lane):
    if lane == 'clang':
        return {}
    info = {'source': inputs.file_hashes(inputs.reference_source(package, lane))}
    return dict(info, flags=list(inputs.c_flags(package))) if lane == 'c-handwritten' else info


def runtime_references(name, rows, conf, tools, manifest, cache):
    """Key the cacheable reference lanes, so a --full run's can be adopted; read them from the cache.

    Host state (contention, memory, frequency) moves every lane of a row by a shared factor, up to 3x between
    sessions, and Kova-heap lanes apart from glibc ones. So Kova via C, the score denominator, always runs
    live, and its cached runs gauge that drift; matched C shares the native lane's heap and is never cached.
    --full leaves matched C out: no published figure reads it, and core_llvm.py times it against Kova's LLVM lanes.
    """
    refs = dict(keys={}, cached={}, live={}, drift={})
    if conf['pair']:
        return [], refs
    if conf.get('headline'):
        return [lane for lane in conf['lanes'] if lane != 'native'], refs
    if name == frontend_row.ROW:
        return ['zig'], refs
    if manifest is None:
        # Standalone rows require live ports, without a historical drift gauge: Go and Rust always, C where a
        # qualified C port is registered, so a missing port directory fails its lane rather than dropping it.
        return ['c-handwritten'] * (name in inputs.HANDWRITTEN) + ['go', 'rust'], refs
    lanes = [lane for lane in inputs.REFERENCES
             if lane == 'clang' or lane == 'matched' and not conf['full'] or inputs.reference_source(name, lane)]
    for lane in lanes:
        if lane == 'matched':
            continue
        try:
            key = refs['keys'][lane] = references.runtime_key(lane, tools, manifest, reference_info(name, lane))
        except OSError as e:
            refs['live'][lane] = f'no key: {e}'
            continue
        if not cache:
            continue
        hit, reason = references.lookup_runtime(cache, name, lane, key, rows)
        if lane == 'clang':
            refs['drift'] = hit or {}
            if reason:
                refs['live'][lane] = f'{reason}; no drift gauge'
        elif hit:
            refs['cached'][lane] = hit
        else:
            refs['live'][lane] = reason
    return [lane for lane in lanes if lane not in refs['cached']], refs


def cached_builds(rows, tools, cache):
    """Key the Kova via C, Go and Rust build lanes; with a cache, move matching ones from live to cached."""
    for name, row in rows.items():
        row['keys'] = {lane: references.build_key(lane, tools, spec) for lane, spec in row['lanes'].items()
                       if lane in references.BUILD_TOOL}
        row['cached'], row['live'] = {}, {}
        for lane, key in row['keys'].items() if cache else ():
            entry, row['live'][lane] = references.lookup_build(cache, name, lane, key)
            if entry:
                row['cached'][lane] = entry
                del row['lanes'][lane], row['live'][lane]
    return rows


def prepare(out, conf):
    runtime = conf['only'] if not conf['build_only'] else []
    build = conf['only'] if not conf['runtime_only'] else []
    extra = conf['compile_only']
    extra_graphs = ['llm_server'] if 'llm_server' in extra else []
    frozen_runtime = [k for k in runtime if k not in inputs.STANDALONE_OUTPUTS]
    frozen_build = [k for k in build if k not in inputs.STANDALONE_OUTPUTS]
    references_wanted = not conf['pair'] and not conf.get('headline') and bool(frozen_runtime)
    manifest = (inputs.open_frozen(out, frozen_runtime, references_wanted,
                                   extra_graphs if not conf['pair'] else (), frozen_build if not conf['pair'] else ())
                if frozen_runtime or frozen_build or extra_graphs else None)
    frozen = inputs.provenance(out, manifest) if manifest else None
    tools = inputs.tools(conf['timing_cpu'])
    cache = (references.collect(results_summary.read_receipt(results_summary.LATEST))
             if conf['cached'] and not conf['smoke'] else None)
    launcher = inputs.build_launcher(out) if runtime else None
    rows, packages, sources = {}, {}, {}
    if runtime or build:
        for src, name, keys in inputs.packages():
            keys = [key for key in keys if key in conf['only']]
            if not keys:
                continue
            lanes, errors, excluded, changed = {}, {}, {}, None
            source = inputs.file_hashes(src, '*.kova')
            graph = None
            if keys[0] not in inputs.STANDALONE_OUTPUTS:
                graph = manifest['actions'][inputs.action_key(keys[0])]['graph']
                try:
                    changed = inputs.require_frozen_source(manifest, graph, source)
                except ValueError as e:
                    errors['source'] = str(e)
            if build:
                sources[name] = src, graph, keys, errors.get('source'), changed
            if not runtime:
                continue
            package = out / 'packages' / name
            package.mkdir(parents=True)
            # The checks off lane measures the checks' cost, not a compiler change or the README's figures.
            unchecked = name in inputs.UNCHECKED and not conf['pair'] and not conf.get('headline')
            for lane, path in [('native', conf['kova']), ('base', conf['pair']),
                               (inputs.UNCHECKED_LANE, unchecked and conf['kova'])]:
                if path and 'source' not in errors:
                    try:
                        lane_src = (inputs.unchecked_package(src, package / 'unchecked-source')
                                    if lane == inputs.UNCHECKED_LANE else src)
                        lanes[lane] = native(package / lane, path, lane_src, name, counted(conf) and not conf['smoke'])
                    except (OSError, ValueError, sp.SubprocessError) as e:
                        errors[lane] = str(e)
            wanted, refs = runtime_references(name, keys, conf, tools, frozen['manifest'] if graph else None, cache)
            if 'source' not in errors:
                inputs.prepare_lanes(out, package, graph, manifest, lanes, errors, excluded, conf['kova'], wanted)
            packages[name] = dict(lanes=lanes, errors=errors, excluded=excluded, source=source,
                                  source_changed=changed, **refs)
            for key in keys:
                rows[key] = dict(inputs.action(out, manifest, key), package=name,
                                 ports=inputs.PORTS.get(key, {}), kernel=key in inputs.KERNELS)
            print(f'{name}: {len(keys)} runtime action(s), lanes {", ".join(lanes)}'
                  + (f'; cached {", ".join(refs["cached"])}' if refs['cached'] else ''), flush=True)
    for name in extra:
        graph = 'llm_server' if name == 'llm_server' else None
        src = ROOT / 'bench' / name / 'kova' if name not in build_cost.SIZES else None
        error = changed = None
        if graph:
            try:
                changed = inputs.require_frozen_source(manifest, graph, inputs.file_hashes(src, '*.kova'))
            except ValueError as e:
                error = str(e)
        sources[name] = src, graph, [], error, changed
    assert set(rows) == set(runtime)
    compilers = {label: inputs.compiler_info(path) for label in ('kova', 'pair') if (path := conf[label])}
    build_rows = cached_builds(build_cost.prepare(out, conf, sources, manifest) if sources else {}, tools, cache)
    prep = dict(rows=rows, packages=packages, frozen=frozen, build_rows=build_rows, compilers=compilers,
                tools=tools, launcher=launcher, git=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'))
    if conf.get('headline'):
        try:
            prep['system_reference'] = headline_summary.system_reference(
                results_summary.read_receipt(results_summary.LATEST))
        except (OSError, ValueError, KeyError) as e:
            print(f'bench: no system-time reference: {e}', flush=True)
        prep['kova_revision'] = headline_summary.provenance(conf['kova'])
    return prep


def usage_counts(path):
    wall, user, system, rss = map(int, path.read_text().split())
    if wall <= 0 or min(user, system) < 0 or rss <= 0:
        raise ValueError(f'invalid resource usage in {path}')
    return dict(wall_ns=wall, user_us=user, sys_us=system, cpu_us=user + system, max_rss_kib=rss)


def sample(out, action, lane, binary, launcher, tag, timed, counted=True):
    log = out / f'{tag}-{lane}'
    exe = binary['exe']
    env = dict(ENV, **action.get('env', {}))
    cmd, env = inputs.launch(launcher, exe, action, binary, log, env)
    full = perf(log.with_suffix('.perf'), EVENTS, cmd) if timed and counted else cmd
    evidence = log.with_suffix('.usage' if timed else '.threads')
    env['SCORE_USAGE_LOG' if timed else 'SCORE_THREADS_LOG'] = str(evidence)
    product = Path(action['product']) if 'product' in action else None
    if product:
        product.unlink(missing_ok=True)
    if timed and action.get('process_log'):
        env['SCORE_PROCESS_LOG'] = str(log.with_suffix('.cpu'))
    run = inputs.session if action.get('process_log') else sp.run
    p = run(full, env=env, cwd=action.get('cwd', out), stdin=sp.DEVNULL, stdout=sp.PIPE, stderr=sp.PIPE,
            timeout=RUN_TIMEOUT)
    if action['kind'] != 'compare':
        log.with_suffix('.stdout').write_bytes(p.stdout)
    log.with_suffix('.stderr').write_bytes(p.stderr)
    if p.returncode or (p.stderr and 'cwd' not in action):
        raise ValueError(f'exit {p.returncode} or unexpected stderr: {log}.stderr')
    if action['kind'] == 'compare':
        actual = [hashlib.sha256(p.stdout).hexdigest(), digest(product) if product else None,
                  hashlib.sha256(p.stderr).hexdigest()]
        if actual[1] != action.get('expected_product', actual[1]):
            raise ValueError(f'output differs: {log}: {actual}')
        if lane == 'change' and action.get('keep_product'):
            copy_executable(product, product.with_suffix('.candidate'))
    seed_reads = inputs.verify_seed(binary, log)
    output = p.stdout
    work = 1 if action['kind'] == 'compare' else inputs.oracle(action, lane, output)
    rec = {'lane': lane, 'argv': action['argv'], 'work': work,
           'seed': binary.get('seed'), 'seed_reads': seed_reads, 'uptime': uptime()}
    if action['kind'] == 'compare':
        rec['stdout_sha256'], rec['product_sha256'], rec['stderr_sha256'] = actual
    elif 'expected_sha256' in action:
        rec['stdout_sha256'] = action['expected_sha256']  # Verified by the oracle above.
    else:
        rec['stdout'] = output.decode()
    if timed:
        rec.update(usage_counts(evidence), **(counts(log.with_suffix('.perf'), EVENTS) if counted else {}))
        if action.get('process_log'):
            usage = map(int, log.with_suffix('.cpu').read_text().split())
            rec.update(zip(('process_us', 'minflt', 'majflt', 'nvcsw', 'nivcsw'), usage, strict=True))
    else:
        peak = int(evidence.read_text())
        if peak <= 0:
            raise ValueError(f'invalid thread observation in {evidence}')
        rec['peak_threads_observed'] = peak
    if action['kind'] == 'frontend':
        rec['phase_ns'] = frontend_row.phase_ns(output)
    if action['kind'] == 'text':
        rec['walk_ns_per_item'] = int(output.split()[1]) / work
    if action['kind'] == 'loc':
        rec['physical_lines'] = sum(map(int, rec['stdout'].splitlines()[-1].split('\t')[2:]))
    return rec


def flagged(result, limit):
    return [lane for lane, spreads in result.get('spread', [{}])[-1].items() if max(spreads.values()) > limit]


def measure(out, key, conf, prep, series):
    action = prep['rows'][key]
    package = prep['packages'][action['package']]
    lanes = package['lanes']
    here = out / 'runs' / key
    path = here / 'result.json'
    if series == 0:
        here.mkdir(parents=True)
        long = conf.get('long_rows') and inputs.long_row(key)
        excluded = {lane: reason for lane, reason in action.get('excluded', {}).items()
                    if lane in lanes or lane in package['errors']}
        result = {'samples': [], 'checks': {}, 'errors': {}, 'excluded': excluded, 'series': [],
                  'reps': long[1] if long else conf['reps']}
    else:
        result = read(path)
    record = dict(series=series, load_start=uptime(), memory_start=memory())
    result['series'].append(record)
    save(path, result)
    launcher = prep['launcher']['exe']
    if digest(launcher) != prep['launcher']['sha256']:
        raise ValueError('launcher changed since preparation')
    if conf['smoke']:
        os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
    inputs.warm_fixture(action)
    # The timed runs check the oracle too; the untimed run adds a warm-up and the thread count.
    check = conf['smoke'] or conf['full'] or conf.get('headline')
    valid = []
    for lane, binary in lanes.items():
        if lane in result['errors'] or lane in result['excluded']:
            continue
        try:
            if digest(binary['exe']) != binary['sha256']:
                raise ValueError('binary changed since preparation')
            if check:
                result['checks'][lane] = sample(here, action, lane, binary, launcher, f'check-{series}', False)
            valid.append(lane)
        except inputs.NotComparable as e:
            result['excluded'][lane] = str(e)
        except (OSError, ValueError, sp.SubprocessError) as e:
            result['errors'][lane] = str(e)
        save(path, result)
    valid = [lane for lane in valid if lane not in result['excluded'] and lane not in result['errors']]
    if not conf['smoke'] and (not conf['pair'] or len(valid) == 2):
        # Each row's rotation starts where the previous row's ended, so that over a run every lane leads about equally
        # often, whatever the number of lanes and rounds.
        start = list(prep['rows']).index(key) * conf['reps']
        for round_ in range(result['reps']):
            # Keep the original rotation even when a lane fails mid-series.
            # For triples, the three reverse rotations complete all six orders.
            turn = round_ + (series * result['reps'] if conf.get('counterbalance') else 0)
            order = pair(valid, start + turn) if valid else []
            if conf.get('counterbalance') and turn // 3 % 2:
                order.reverse()
            for lane in order:
                if lane in result['errors'] or lane in result['excluded']:
                    continue
                try:
                    s = sample(here, action, lane, lanes[lane], launcher, f'{series}-{round_}', True, counted(conf))
                    result['samples'].append(dict(s, series=series, round=round_,
                                                  variable_work=action.get('benchmark') == 'zoo_batch'))
                except inputs.NotComparable as e:
                    result['excluded'][lane] = str(e)
                except (OSError, ValueError, sp.SubprocessError) as e:
                    result['errors'][lane] = str(e)
                save(path, result)
        rows = [s for s in result['samples'] if s['series'] == series]
        noise = {lane: {e: spread(values(samples, e)) for e in (EVENTS[:2] if counted(conf) else ('cpu_us',))}
                 for lane in valid if lane not in result['excluded']
                 and (samples := [s for s in rows if s['lane'] == lane])}
        result.setdefault('spread', []).append(noise)
    if conf['pair']:
        result.update(paired_deltas=paired_deltas(result, conf['reps'], 'cycles:u'),
                      paired_cpu_deltas_us=paired_deltas(result, conf['reps'], 'cpu_us'))
    record['load_end'] = uptime()
    record['memory_end'] = memory()
    save(path, result)
    label = chunk_label(key, record)
    passed = result['checks'].keys() | {s['lane'] for s in result['samples']}
    failed = (result['errors'].keys() | package['errors'].keys()) - result['excluded'].keys()
    print(f'{label}: {len(passed)} lane(s) pass the oracle, {len(result["samples"])} timed runs, '
          f'{len(failed)} blocked or failed'
          + (f', {n} not comparable' if (n := len(result['excluded']) + len(package['excluded'])) else ''),
          flush=True)


def chunk_label(key, record):
    return key + (' (repeat)' if record['series'] else '')


def build_label(name, tier, k, rep):
    return f'{name} build {tier} K={k} round {rep + 1}'


def chunks(data):
    """(label, record) per timing chunk in timing order: row series, then build rounds."""
    for key, r in data['results'].items():
        yield from ((chunk_label(key, record), record) for record in r.get('series', []))
    for name, tiers in data.get('build_results', {}).items():
        for tier, widths in tiers.items():
            for k, rounds in widths.items():
                yield from ((build_label(name, tier, k, rep), r) for rep, r in enumerate(rounds))


def paired_deltas(result, reps, metric):
    before, after = (values(chosen(result, lane, reps), metric) for lane in ('base', 'native'))
    return [a - b for a, b in zip(after, before, strict=True)] if before and after else []


def median_of(samples, metric):
    return statistics.median(values(samples, metric)) if samples and all(metric in s for s in samples) else None


def median_metric(result, lane, reps, metric):
    return median_of(chosen(result, lane, reps), metric)


def diff(previous, data, key, lanes):
    if not previous:
        return []
    old = previous['results'].get(key)
    if old is None:
        return [(key, '—', 'no previous row', '—', '—')]
    def comparable(receipt):
        prep = receipt['prepare']
        a = prep['rows'][key].copy()
        if 'input_sha256' in a:
            del a['argv']  # Same digest, different extraction directory.
        # The capture, by the archive's digest: the archive's manifest and its in-tree copy define the same rows.
        capture = None if key in inputs.STANDALONE_OUTPUTS else (prep['frozen'] or {}).get('archive')
        return receipt['mode'], a, capture, inputs.cpu_config(prep['tools']['cpu']), prep['tools'].get('cpu_policy')

    if comparable(previous) != comparable(data):
        return [(key, '—', 'different mode, fixture or CPU configuration', '—', '—')]
    def change(lane, metric):
        prior = median_metric(old, lane, previous['config']['reps'], metric)
        value = median_metric(data['results'][key], lane, data['config']['reps'], metric)
        return f'{(value / prior - 1):+.2%}' if value is not None and prior else '—'
    return [(key, inputs.lane_name(lane), *(change(lane, m) for m in ('cpu_us', 'max_rss_kib', 'cycles:u')))
            for lane in lanes]


def report(data, previous):
    conf, prep, results = (data[k] for k in ('config', 'prepare', 'results'))
    headline, instrument, failures, static, aux, pairs, differences, excluded = [], [], [], [], [], [], [], []
    noisy, live, dates, drift = [], [], set(), []
    cpu_pairs = {}
    limit = NOISY_FULL if conf['full'] else NOISY
    previous = previous or {}
    build_tables, build_notes = build_cost.report(data, previous)
    for key, r in results.items():
        action = prep['rows'][key]
        pkg = prep['packages'][action['package']]
        errors = {lane: error for lane, error in {**pkg['errors'], **r['errors']}.items()
                  if lane not in action.get('excluded', {})}
        failures.extend((key, inputs.lane_name(lane), msg) for lane, msg in errors.items())
        if not pkg['lanes']:
            # Nothing was built (e.g. the source differs from the frozen capture): no row to compare cached lanes to.
            reason = '; '.join(f'{inputs.lane_name(lane)}: {msg}' for lane, msg in errors.items()) or 'no lane prepared'
            headline.extend([f'### {key}', f'refused: {reason}',
                             *build_tables.pop(action['package'], [])])
            continue
        cached = {lane: rows[key] for lane, rows in pkg['cached'].items()}
        series = {**{lane: chosen(r, lane, conf['reps']) for lane in pkg['lanes']},
                  **{lane: entry['samples'] for lane, entry in cached.items()}}
        if conf.get('pair'):
            cpu_pairs[key] = list(zip(series.get('base', []), series.get('native', [])))
        def relative(lane, metric):
            return ratio(median_of(series.get('native'), metric), median_of(series[lane], metric)) if lane != 'native' else '—'
        head_rows = []
        omitted = {**pkg['excluded'], **r['excluded']}
        excluded.extend((key, inputs.lane_name(lane), msg) for lane, msg in omitted.items())
        noisy.extend(f'{key} {inputs.lane_name(lane)}' for lane in flagged(r, limit))
        anchor = pkg['drift'].get(key)
        if cached and anchor and (now := median_of(series.get('clang'), 'cpu_us')):
            shift = now / median_of(anchor['samples'], 'cpu_us')
            drift.append((key, f'**{shift:.3f}×**' if abs(shift - 1) > DRIFT else f'{shift:.3f}×', anchor['date'][:10]))
        elif cached and not conf['smoke']:
            drift.append((key, f'**unknown**: no {"live" if anchor else "cached"} Kova via C run',
                          anchor['date'][:10] if anchor else '—'))
        for lane, samples in series.items():
            if lane in omitted:
                continue
            if lane in cached:
                dates.add(cached[lane]['date'][:10])
                label = f'{inputs.lane_name(lane)} (cached {cached[lane]["date"][:10]})'
                spreads = [max(spread(values(samples, e)) for e in EVENTS[:2])] if samples else []
                check, first = None, samples[0]
            else:
                label = inputs.lane_name(lane)
                spreads = [max(x.values()) for s in r.get('spread', []) if (x := s.get(lane))]
                check = r['checks'].get(lane)
                first = samples[0] if samples else check
            measurements = [v for metric, scale in zip(HEADLINE, (1000, 1, 1e9), strict=True)
                            for v in (cell(values(samples, metric), scale), relative(lane, metric))]
            head_rows.append((label, 'pass' if first else '—', len(samples),
                              (check or {}).get('peak_threads_observed', '—'), *measurements,
                              cell([s['work'] * 1e9 / s['wall_ns'] for s in samples])))
            if counted(conf):
                instrument.append((inputs.marked(key, pkg.get('source_changed')), label,
                                   *(cell(values(samples, e)) for e in EVENTS),
                                   relative(lane, 'cycles:u'), relative(lane, 'instructions:u'),
                                   ' → '.join(f'**{v:.1%}**' if v > limit else f'{v:.1%}' for v in spreads)))
            if action['kind'] in ('text', 'loc') and first:
                aux.append((key, label, first['work'], first.get('physical_lines', '—'),
                            cell([s['walk_ns_per_item'] for s in samples if 'walk_ns_per_item' in s])))
            if 'static' in (binary := pkg['lanes'].get(lane, {})):
                c = spills.Counts(**binary['static'])
                static.append((key, inputs.lane_name(lane), binary['compile'].get('instructions:u', '—'),
                               binary['bytes'], binary['code_bytes'],
                               *c.cells(), c.frame))
        headline.extend([f'### {key}', *filter(None, [pkg.get('source_changed')]),
                         table('Lane,Oracle,n,Threads seen,CPU ms,CPU ratio,Peak RSS KiB,RSS ratio,'
                               'Wall s,Wall ratio,Work/s', head_rows)])
        if key == frontend_row.ROW:
            headline.extend(frontend_row.phase_table({inputs.lane_name(k): v for k, v in series.items()}))
        if key in inputs.C_CPU_TARGETS and (c_cpu := median_of(series.get('c-handwritten'), 'cpu_us')):
            if kova_cpu := median_of(series.get('native'), 'cpu_us'):
                aim, maximum = inputs.C_CPU_TARGETS[key]
                multiple = kova_cpu / c_cpu
                status = 'meets target' if multiple <= aim else 'above maximum' if multiple > maximum else 'above target'
                headline.append(f'Kova / hand-written C (Clang `-O2`): **{multiple:.2f}×** CPU ({status}; '
                                f'target ≤ {aim:g}×, maximum {maximum:g}×).')
        headline.extend(build_tables.pop(action['package'], []))
        if r.get('paired_deltas') and 'harness' not in r['errors']:
            signs = ' '.join('+' if d > 0 else '−' if d < 0 else '=' for d in r['paired_deltas'])
            cpu = ' '.join(f'{d:+.6g}' for d in r['paired_cpu_deltas_us'])
            pairs.append((key, signs, cpu))
        differences.extend(diff(previous, data, key, pkg['lanes']))
    for name, pkg in prep['packages'].items():
        live.extend((name, 'runtime', inputs.lane_name(lane), reason) for lane, reason in pkg['live'].items())
    for name, row in prep['build_rows'].items():
        dates.update(entry['date'][:10] for entry in row['cached'].values())
        live.extend((name, 'build', inputs.lane_name(lane), reason) for lane, reason in row['live'].items())
    rounds = (f"{conf['reps']} rounds" + inputs.rounds_note(results, conf['reps'])
              + (f", repeated over {NOISY_FULL:.0%} spread" if conf['full'] else '')
              if results and not conf['smoke'] else '')
    builds = f"{conf['build_reps']} build round(s)" if data.get('build_results') and not conf['smoke'] else ''
    return '\n\n'.join([
        '# Kova benchmark report',
        f"Checkout `{prep['git']}` · mode `{data['mode']}` · {len(results)} runtime actions"
        + ''.join(f' · {x}' for x in (rounds, builds) if x) + f" · timing {data.get('timing_s', '—')} s."
        + (' Test jobs held during timing.' if conf.get('hold_tests') else ''),
        *inputs.port_summary(data),
        *(inputs.release_cpu_summary(cpu_pairs) if cpu_pairs and cpu_pairs.keys() == prep['rows'].keys() else []),
        *([f"Lanes marked cached are read from `bench/results/latest.json.gz` (measured {', '.join(sorted(dates))}); "
           'ratios set this run\'s native medians against them.'] if dates else []),
        *([] if conf['smoke'] else memory_report(list(chunks(data)), conf.get('bench_mode', 'auto'))),
        *(['## Host drift: Kova via C CPU, live / cached',
           f'Cached lanes were measured on the host as it was then. Beyond ±{DRIFT:.0%} (bold), read their ratios as '
           'off by about that factor, or rerun with `--full`.',
           table('Action,Drift,Cached', drift)] if drift else []),
        *(['## Reference lanes timed live',
           'The latest full receipt has no entry with a matching key for these lanes.',
           table('Package,Columns,Lane,Reason', live)] if live else []),
        *(['Build tables: medians [min, max], native / indicated lane. Group peak includes charged page cache. '
           'At K>1 CPU is summed, RSS is the largest process, and wall ends at the last completion. '
           'Smoke checks builds without timing.'] if data.get('build_results') else []),
        *(['Medians [min, max]. Ratios are native / the indicated lane. '
        'Zoo batch counters and times are per operation; peak RSS is per run. Raw totals are in the receipt. '
        'Threads are sampled during the untimed oracle run (`--full`, `--smoke`); short-lived threads can be missed.',
        *([f"Spread over {limit:.0%} (flagged): {', '.join(noisy)}."] if noisy else []),
        '## Headline: CPU time and peak RSS', *headline,
        *(['## Instruments', f'Spread is the larger of cycle and instruction spreads; over {limit:.0%} is bold.',
           table('Action,Lane,Cycles:u,Instructions:u,Branch misses:u,Cycle ratio,Instruction ratio,Spread',
                 instrument)] if counted(conf) else []),
        '## Native compile and code size',
        table(','.join(('Action', 'Lane', 'Compile instructions:u', 'ELF bytes', 'Executable segment bytes', *spills.COLUMNS,
                       'Frame memory ops in loops')), static),
        ] if results else []),
        *(['## Build cost: compile-only rows' if results else '## Build cost: CPU time and aggregate memory',
           *(line for section in build_tables.values() for line in section)] if build_tables else []),
        *build_notes,
        *([table('Action,Lane,Work,Physical lines,Walk-only ns/item', aux)] if aux else []),
        *(['## Paired deltas (candidate − base, round order)',
           table('Action,Cycle signs,CPU Δ µs (zoo batch per op)', pairs)] if pairs else []),
        *(['## Blocked or failed', table('Action,Lane,Reason', failures)] if failures else []),
        *(['## Not comparable', table('Action,Lane,Reason', excluded)] if excluded else []),
        *(['## Change from previous receipt', table('Action,Lane,CPU change,Peak RSS change,Cycle change', differences)]
          if previous and results else []),
    ]) + '\n'


def selections(only, runtime_only, full):
    if not only:
        return inputs.select(None, full), [] if runtime_only else list(build_cost.ONLY)
    extra = [key for key in build_cost.ONLY if key in only]
    if extra and runtime_only:
        raise ValueError('compile-only rows have no runtime lane')
    selectors = [key for key in only if key not in extra]
    return inputs.select(selectors, full) if selectors else [], extra


def mode(conf):
    return ('smoke' if conf['smoke'] else 'pair' if conf['pair'] else 'full' if conf['full'] else
            'headline' if conf.get('headline') else 'quiet' if conf['quiet'] else 'shared')


def counted(conf):
    """Whether timed runs take hardware counters (`perf stat`): on a shared host only. A plain machine reads CPU time
    and memory from wait4 alone, so it needs no perf, which a container or a distribution's default
    perf_event_paranoid often forbids. A receipt without `machine` comes from a shared host."""
    return conf.get('machine', 'shared') == 'shared'


def timing_cpu():
    """The CPU a plain machine times on: of the CPUs this process may use, the one with the highest maximum frequency
    (a performance core of a hybrid CPU), the highest-numbered among equals (CPU 0 takes most interrupts)."""
    def top(cpu):
        try:
            return int((CPU_SYSFS / f'cpu{cpu}/cpufreq/cpuinfo_max_freq').read_text())
        except (OSError, ValueError):
            return 0
    return max(os.sched_getaffinity(0), key=lambda cpu: (top(cpu), cpu))


def queued(token):
    """A step's command prefix: through heavy.sh's `token` on a shared host, directly on a plain machine."""
    return [HEAVY, token, '--'] if SHARED_HOST else []


def wait_for(argv, beside=None):
    """Run argv as a child, or wait for a child already started (a Popen), and return its exit status. A SIGINT,
    SIGTERM or SIGHUP sent to this process is passed on to it and to `beside`, a child running alongside, as it would
    reach a command that replaced this process. heavy.sh and targets.py end on any of them, so a terminal's, which
    reaches both, does no harm twice."""
    child = argv if isinstance(argv, sp.Popen) else sp.Popen(argv)
    children = [c for c in (child, beside) if c]
    handlers = {sig: signal.signal(sig, lambda sig, _: [c.send_signal(sig) for c in children if c.poll() is None])
                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}
    try:
        code = child.wait()
    finally:
        for sig, handler in handlers.items():
            signal.signal(sig, handler)
    return 128 - code if code < 0 else code


def kova_commit(kova):
    """The commit an installed kova was built from (`kova-runtime/commit` beside it); None
    when it has none or was built with uncommitted changes."""
    try:
        words = (Path(kova).resolve().parent / 'kova-runtime/commit').read_text().split()
    except OSError:
        return None
    return words[0] if len(words) == 1 and len(words[0]) == 40 else None


def start_arm64(out, args):
    """targets.py's timed tier on the Mac KOVA_REMOTE_HOST names, macOS then arm64 Linux, as a child beside this run:
    its results go to OUT/macos-arm64 and OUT/linux-arm64, its output to OUT/arm64.log. Both build Kova from the
    commit --kova was built from, else this checkout's HEAD. None without the variable."""
    if not (host := os.environ.get('KOVA_REMOTE_HOST')):
        print('arm64: not run: KOVA_REMOTE_HOST is not set (bench/README.md "Other targets")', flush=True)
        return None
    at = kova_commit(args.kova)
    if at is None or sp.run(['git', '-C', ROOT, 'cat-file', '-e', at + '^{commit}'], stderr=sp.DEVNULL).returncode:
        at = capture('git', '-C', ROOT, 'rev-parse', 'HEAD')
        print(f'arm64: {args.kova} names no clean commit of this checkout; the Mac builds HEAD, {at[:12]}', flush=True)
    print(f'arm64: timing macOS, then arm64 Linux, on {host} at {at[:12]} beside this run; output in '
          f'{out / "arm64.log"}', flush=True)
    argv = [*SCRIPT[:2], str(TARGETS), 'remote', '--full', '--at', at, str(out),
            *(['--only', *args.only] if args.only else []),
            *(['--runtime-only'] if args.runtime_only else []), *(['--build-only'] if args.build_only else []),
            *(['--reps', str(args.reps)] if args.reps else [])]
    with (out / 'arm64.log').open('w') as log:
        return sp.Popen(argv, stdout=log, stderr=sp.STDOUT, stdin=sp.DEVNULL)


def finish_arm64(out, child, code):
    """Wait for the arm64 run, compare its reports with this run's receipt, and return the worse exit status."""
    if child is None:
        print('arm64: not run (KOVA_REMOTE_HOST is not set)', flush=True)
        return code
    start = time.monotonic()
    arm64 = wait_for(child)
    print(f'arm64: {"done" if arm64 == 0 else f"exit {arm64}"}, {(time.monotonic() - start) / 60:.1f} min after x86-64; '
          f'output in {out / "arm64.log"}', flush=True)
    if code == 0 and (out / 'receipt.json').is_file():
        # Their reports were rendered against the published x86-64 receipt; this run's replaces it.
        sp.run([*SCRIPT[:2], str(TARGETS), 'report', str(out), '--x86', str(out / 'receipt.json')])
    return code or arm64


def run_step(out, conf, prep, step, args):
    """One row series (`_measure KEY SERIES`) or build round (`_build NAME TIER K REP`); results go to disk."""
    if step == '_measure':
        key, series = args
        measure(out, key, conf, prep, int(series))
        return
    name, tier, k, rep = args
    root = out / 'build-runs' / name / tier / f'k{k}' / str(rep)
    result = build_cost.measure(SCRIPT, out, conf, prep['build_rows'][name], name, tier, int(k), int(rep))
    root.mkdir(parents=True, exist_ok=True)
    save(root / 'result.json', result)


def timed(out, conf, prep, step, *args):
    """Quiet and smoke timing run inside main()'s one admission for the whole phase. Shared timing takes a
    `measure` admission per row series and build round: a shared scope expires after 10 min, and a whole
    --pair, --burst or --reps 9 phase can take longer."""
    args = [str(a) for a in args]
    if conf['smoke'] or conf['quiet']:
        return run_step(out, conf, prep, step, args)
    proc = sp.run([HEAVY, 'measure', '--', *SCRIPT, step, out, *args])
    if proc.returncode:
        raise ValueError(f'measure exited {proc.returncode}')


def run_timing(out, conf, previous):
    """The whole timing phase: in one quiet (or smoke) admission, or one shared admission per step (timed())."""
    start = time.monotonic()
    prep = read(out / 'prepare.json')
    results, builds = {}, {}
    data = dict(schema=3, date=datetime.now().astimezone().isoformat(timespec='seconds'), mode=mode(conf),
                config=conf, prepare=prep, results=results, build_results=builds, build_method=build_cost.METHOD)
    if conf.get('headline'):
        # At the start of timing: after bench mode's compaction, so a warning means it could not free the blocks.
        data['host'] = headline_summary.host_state()
        preflight(data['host'])

    def write_report():
        data['timing_s'] = round(time.monotonic() - start, 1)
        save(out / 'receipt.json', data)
        (out / 'REPORT.md').write_text(report(data, previous))
        if conf.get('headline'):
            (out / 'HEADLINE.md').write_text(headline_summary.render(data))

    def stop(label, chunk):
        """Whether a fragmented chunk stops timing; the report says so."""
        message = None if conf['smoke'] else refusal(label, chunk, conf.get('bench_mode', 'auto'))
        if message:
            print(f'bench: {message}', file=sys.stderr, flush=True)
            write_report()
        return bool(message)

    for key in prep['rows']:
        path = out / 'runs' / key / 'result.json'
        for series in range(2 if conf['full'] and not conf['smoke'] else 1):
            try:
                timed(out, conf, prep, '_measure', key, series)
                failure = None
            except (OSError, ValueError, sp.SubprocessError) as e:
                failure = str(e)
            r = results[key] = read(path) if path.is_file() else dict(samples=[], checks={}, errors={}, excluded={})
            if failure:
                r['errors']['harness'] = failure
            if r.get('series') and stop(chunk_label(key, r['series'][-1]), r['series'][-1]):
                return 1
            if r['errors'] or not flagged(r, NOISY_FULL):
                break
        write_report()
    runtime_blocked = sum(bool(r['errors'] or prep['packages'][prep['rows'][k]['package']]['errors'])
                          for k, r in results.items())
    build_passes = 0
    build_blocked = 0
    for name, row in prep['build_rows'].items():
        tiers = builds[name] = {}
        build_blocked += len(row['errors'])
        for tier in ('dev', 'release'):
            widths = tiers[tier] = {}
            for k in build_cost.WIDTHS if conf['burst'] else (1,):
                if not build_cost.lanes(row, tier, k):
                    continue
                rounds = widths[str(k)] = []
                for rep in range(conf['build_reps']):
                    try:
                        timed(out, conf, prep, '_build', name, tier, k, rep)
                        r = read(out / 'build-runs' / name / tier / f'k{k}' / str(rep) / 'result.json')
                    except (OSError, ValueError, sp.SubprocessError) as e:
                        r = dict(samples=[], error=f'round {rep}: {e}')
                    rounds.append(r)
                    errors = build_cost.errors(r)
                    failed = len(errors)
                    build_blocked += failed
                    build_passes += sum('error' not in s for s in r['samples'])
                    print(f'{build_label(name, tier, k, rep)}: {len(r["samples"])} batches, '
                          f'{failed} blocked or failed', flush=True)
                    for error in errors:
                        print(f'bench: {error}', file=sys.stderr, flush=True)
                    if stop(build_label(name, tier, k, rep), r):
                        return 1
        write_report()
    write_report()
    if conf.get('headline') and (warning := headline_summary.busy_warning(data)):
        print(f'bench: WARNING: {warning}', file=sys.stderr, flush=True)
    live = sum(len(pkg['live']) for pkg in prep['packages'].values()) + sum(
        len(row['live']) for row in prep['build_rows'].values())
    print(f'bench: {len(results) - runtime_blocked}/{len(results)} runtime actions passed; '
          f'{runtime_blocked} blocked or failed; {build_passes} build batches passed; {build_blocked} blocked or failed; '
          f'timing {data["timing_s"]} s')
    if live and not conf['full'] and not conf['smoke']:
        print(f'bench: {live} uncached reference lane(s) timed live')
    return int(bool(runtime_blocked or build_blocked))


def preflight(state):
    if warning := headline_summary.memory_warning(state):
        print(f'\n{"!" * 80}\nbench: WARNING: {warning}\n{"!" * 80}\n', file=sys.stderr, flush=True)


def main():
    if len(sys.argv) > 2 and sys.argv[1] == '_build_scope':
        build_cost.worker(Path(sys.argv[2]))
        return 0
    if len(sys.argv) > 2 and sys.argv[1] in ('_prepare', '_timing', '_measure', '_build'):
        out = Path(sys.argv[2])
        conf = read(out / 'config.json')
        if sys.argv[1] == '_prepare':
            save(out / 'prepare.json', prepare(out, conf))
            return 0
        if sys.argv[1] != '_timing':
            run_step(out, conf, read(out / 'prepare.json'), sys.argv[1], sys.argv[3:])
            return 0
        previous = out / 'previous.json'
        return run_timing(out, conf, read(previous) if previous.exists() else None)
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('output', nargs='?', type=Path, help='new results directory')
    p.add_argument('--kova', type=lambda s: measured(executable(s)), help='installed candidate compiler')
    p.add_argument('--render-results', action='store_true',
                   help='rewrite bench/RESULTS.md from bench/results/latest.json.gz and the other targets\' timed '
                   'receipts under bench/results/ without running benchmarks')
    p.add_argument('--render-headline', type=Path, metavar='RECEIPT',
                   help='print HEADLINE.md for a --headline receipt without running benchmarks')
    p.add_argument('--full', action='store_true', help='every row, every lane but matched C, timed live in one '
                   'exclusive session: 3 rounds with a repeat over 3%% spread, 2 for Lox full inputs, 1 for loc/200000 '
                   'and builds (--reps sets all)')
    p.add_argument('--headline-peers', type=Path, help='refresh Kova and C from a stored headline; rerun all on drift')
    p.add_argument('--headline', action='store_true', help='the headline workloads in all languages, '
                   'runtime only, timed live in one exclusive session, '
                   f'{headline_summary.REPS} rounds; writes HEADLINE.md')
    mode_ = p.add_mutually_exclusive_group()
    mode_.add_argument('--quiet', action='store_true', help='time in one exclusive measure-quiet session')
    mode_.add_argument('--smoke', action='store_true', help='check selected oracles and build paths without timing')
    mode_.add_argument('--pair', type=lambda s: measured(executable(s)), metavar='BASE_KOVA', help='compare two installed compilers')
    p.add_argument('--hold-tests', action='store_true',
                   help='with --full or --quiet, also hold test jobs during timing (10 min cap)')
    columns = p.add_mutually_exclusive_group()
    columns.add_argument('--build-only', action='store_true', help='measure only build costs')
    columns.add_argument('--runtime-only', action='store_true', help='measure only runtime')
    p.add_argument('--burst', action='store_true', help='also run K=4/8/12 concurrent native builds')
    p.add_argument('--only', nargs='+', action='extend', metavar='ROW', help='exact row, or a package\'s rows in '
                   'the mode\'s set; compile-only: ' + ', '.join(build_cost.ONLY))
    p.add_argument('--reps', type=int, help='rounds for runtime (3–9) and builds (1–9); default 3 runtime and 1 '
                   'build, 5 and 5 with --pair; with --full, every row\'s and build\'s')
    p.add_argument('--previous', type=Path, metavar='RECEIPT', help='diff against a previous receipt')
    args = p.parse_args()
    if args.render_results:
        if sys.argv[1:] != ['--render-results']:
            p.error('--render-results takes no other arguments')
        try:
            summary = results_summary.published()
            (ROOT / 'bench/RESULTS.md').write_text(summary)
        except (OSError, ValueError) as e:
            p.error(str(e))
        return 0
    if args.render_headline:
        if [a for a in sys.argv[1:] if a != str(args.render_headline) and not a.startswith('--render-headline')]:
            p.error('--render-headline takes no other arguments')
        try:
            sys.stdout.write(headline_summary.render(results_summary.read_receipt(args.render_headline)))
        except (OSError, ValueError, KeyError) as e:
            p.error(str(e))
        return 0
    if (platform.system(), platform.machine()) != ('Linux', 'x86_64'):
        p.error(f'it measures x86-64 Linux programs (every lane builds for baseline x86-64), and this machine is '
                f'{platform.system()} {platform.machine()}')
    if not SHARED_HOST and not (args.smoke or args.headline):
        p.error(f'{TIMING_ONLY}. A plain machine runs --smoke and --headline (bench/README.md "Run").')
    if not SHARED_HOST and args.hold_tests:
        p.error("--hold-tests holds a shared host's test jobs (tools/heavy.sh); this machine is plain and has none")
    if args.output is None or args.kova is None:
        p.error('output and --kova are required to run benchmarks')
    if args.full and args.pair:
        p.error('--full times the reference lanes; --pair has none')
    if args.headline and (args.full or args.quiet or args.pair or args.only or args.build_only or args.runtime_only
                          or args.burst):
        p.error('--headline measures a fixed set of rows and lanes; it takes only --smoke, --hold-tests, --reps '
                'and --previous')
    if args.headline and (missing := ', '.join(f'{tool} ({what})' for tool, what in headline_summary.TOOLS.items()
                                               if not shutil.which(tool))):
        p.error(f'--headline builds and runs every lane, and these are not on PATH: {missing}. Install them, or run '
                'in the image of bench/Containerfile (bench/README.md "The published toolchains")')
    if args.hold_tests and (args.smoke or not (args.quiet or args.full or args.headline)):
        p.error('--hold-tests requires --quiet or a timed --full or --headline run')
    if args.reps is not None and not (1 if args.build_only else 3) <= args.reps <= 9:
        p.error('rounds must be 3–9 with runtime or 1–9 with --build-only')
    if args.burst and args.runtime_only:
        p.error('--burst requires build columns')
    try:
        keys, extra = (list(headline_summary.ROWS), []) if args.headline else selections(
            args.only, args.runtime_only, args.full)
        previous = results_summary.read_receipt(args.previous) if args.previous else None
        if previous is not None and previous.get('schema') != 3:
            raise ValueError('unsupported previous receipt schema')
    except (OSError, ValueError) as e:
        p.error(str(e))
    if args.headline_peers and (not args.headline or args.smoke or args.reps not in (None, headline_summary.REPS)):
        p.error('--headline-peers requires a timed --headline with the standard round count')
    out = args.output.resolve()
    out.mkdir(parents=True)
    conf = dict(kova=str(args.kova), pair=str(args.pair) if args.pair else None, only=keys, compile_only=extra,
                smoke=args.smoke, full=args.full, quiet=args.quiet or (args.full and not args.smoke),
                cached=not (args.full or args.pair), reps=args.reps or (5 if args.pair else 3),
                build_reps=1 if args.smoke else args.reps or (5 if args.pair else 1), argv=sys.argv,
                build_only=args.build_only, runtime_only=args.runtime_only, burst=args.burst,
                bench_mode=os.environ.get('KOVA_BENCH_MODE', 'auto'), machine='shared' if SHARED_HOST else 'plain',
                timing_cpu=TIMING_CPU if SHARED_HOST else timing_cpu())
    if args.full:
        # The long rows at their own rounds unless --reps sets every row's.
        conf['long_rows'] = not args.reps
    if args.hold_tests:
        conf['hold_tests'] = True
    if args.headline:
        # Runtime only, every lane live, in one exclusive session like --full.
        conf.update(headline=True, runtime_only=True, quiet=not args.smoke, cached=False,
                    reps=args.reps or headline_summary.REPS, lanes=list(headline_summary.LANES))
    if args.headline_peers:
        import headline_peers as peers
        conf['fingerprint'] = peers.fingerprint(conf)
        base = results_summary.read_receipt(args.headline_peers)
        if base['config'].get('fingerprint') == conf['fingerprint'] and peers.complete(base, headline_summary.LANES):
            trial = out / 'control'
            trial.mkdir()
            if code := session(trial, dict(conf, lanes=conf['lanes'][:2]), args, previous):
                return code
            if peers.fingerprint(conf) != conf['fingerprint']:
                raise SystemExit('bench: headline inputs changed during the run')
            if data := peers.refresh(base, read(trial / 'receipt.json')):
                save(out / 'receipt.json', data)
                (out / 'HEADLINE.md').write_text(headline_summary.render(data))
                return 0
        print('No comparable headline; measuring all languages.', flush=True)
    code = session(out, conf, args, previous)
    if args.headline_peers and not code and peers.fingerprint(conf) != conf['fingerprint']:
        raise SystemExit('bench: headline inputs changed during the run')
    return code


def session(out, conf, args, previous):
    keys, extra = conf["only"], conf["compile_only"]
    save(out / 'config.json', conf)
    # A full run times arm64 on the Mac beside it, from the start: that side takes longer.
    arm64 = start_arm64(out, args) if args.full and not args.smoke else None
    print(f'Preparing {len(keys)} runtime/build action(s) and {len(extra)} compile-only row(s)'
          + (' in a test scope' if SHARED_HOST else ''), flush=True)
    preparation = [*queued('test'), *SCRIPT, '_prepare', out]
    if wait_for(preparation, arm64) if arm64 else sp.run(preparation).returncode:
        if arm64:
            arm64.terminate()
            arm64.wait()
        raise SystemExit('bench: preparation failed; no timing attempted\n')
    # Keep the validated comparison receipt across preparation and the queue wait.
    if previous is not None:
        save(out / 'previous.json', previous)
    if args.smoke:
        # The extra wide-integer ports have their own dependencies and no scoreboard weight.
        if 'wide_ints' in (args.only or []) and not (args.build_only or args.pair):
            peers = ROOT / 'bench/wide_ints/peers/run.py'
            if sp.run([*queued('test'), sys.executable, '-B', peers, out / 'wide-peers']).returncode:
                return 1
        # A child, not an exec: under an outer `heavy.sh test` this PID already owns a scope.
        print('Checking outputs' + (' in one test admission' if SHARED_HOST else ''), flush=True)
        return sp.run([*queued('test'), *SCRIPT, '_timing', out]).returncode
    if not SHARED_HOST:
        # Every timed program inherits this one CPU, as under `taskset`.
        print(f'Timing on CPU {conf["timing_cpu"]} of this plain machine', flush=True)
        allowed = os.sched_getaffinity(0)
        os.sched_setaffinity(0, {conf['timing_cpu']})
        try:
            return run_timing(out, conf, previous)
        finally:
            os.sched_setaffinity(0, allowed)
    if not conf['quiet']:
        print('Timing with one measure admission per row series and build round', flush=True)
        return run_timing(out, conf, previous)
    quiet_args = ['measure-quiet', *(['--hold-tests'] if args.hold_tests else [])]
    print(f'Timing in one {" ".join(quiet_args)} admission', flush=True)
    # A child, so that the arm64 run can go on beside the session.
    code = wait_for([HEAVY, *quiet_args, '--', *SCRIPT, '_timing', out], arm64)
    return finish_arm64(out, arm64, code) if args.full else code


if __name__ == '__main__':
    from no_core_dumps import no_core_dumps
    no_core_dumps()  # timed programs may crash: a core limit of 1 byte (0 still pipes to systemd-coredump)
    sys.exit(main())

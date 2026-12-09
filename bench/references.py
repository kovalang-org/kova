"""Key and select reusable reference samples from the latest full receipt."""

import hashlib
import json

from common import chosen
import build_cost

VERSION = 1  # Bump when what a cached number means changes (launcher, metrics, build scope).
RUNTIME_FIELDS = ('cpu_us', 'max_rss_kib', 'wall_ns', 'cycles:u', 'instructions:u', 'branch-misses:u',
                  'work', 'variable_work', 'walk_ns_per_item', 'physical_lines')  # the last two: text and LOC rows
BUILD_TOOL = {'clang': 'clang', 'go': 'go', 'rust': 'rustc'}


def cpu_model(tools):
    return next((line.split(':', 1)[1].strip() for line in tools['cpu'].splitlines()
                 if line.startswith('Model name:')), tools['cpu'])


def normal(value):
    return json.loads(json.dumps(value))


def runtime_key(lane, tools, manifest, info):
    """`info` holds what fixes the binary besides the frozen manifest: `source` hashes for C and the
    ports, compiler `flags` for C."""
    key = dict(version=VERSION, cpu=cpu_model(tools), manifest=manifest)
    if lane in ('clang', 'c-handwritten', 'rust'):  # dynamically linked: glibc's malloc and string functions
        key['glibc'] = tools.get('ldd')
    if lane == 'c-handwritten':
        key.update(cc=tools.get('clang'), flags=info['flags'], source=info['source'])
    elif lane in ('go', 'rust'):
        key.update(toolchain=tools.get('go' if lane == 'go' else 'rustc'), source=info['source'])
    return normal(key)


def build_key(lane, tools, spec):
    key = dict(version=VERSION, cpu=cpu_model(tools), method=build_cost.METHOD, toolchain=tools.get(BUILD_TOOL[lane]),
               hashes=spec['hashes'], edit=spec['edit'])
    if lane == 'rust':
        key['cargo'] = tools.get('cargo')
    elif lane == 'clang':
        # The replayed graph (commands, tools, environment) by digest: it is long and fixed by the manifest.
        variant = hashlib.sha256(json.dumps(spec['variant'], sort_keys=True).encode()).hexdigest()
        key.update(variant=variant, cold_sha=spec['cold_sha'])
    return normal(key)


def changed(old, new):
    fields = sorted(k for k in old.keys() | new.keys() if old.get(k) != new.get(k))
    return 'key changed: ' + ', '.join(fields)


def lookup_runtime(cache, package, lane, key, rows):
    """Cached rows for one package lane, or the reason the lane must be timed live."""
    entry = cache['runtime'].get(package, {}).get(lane)
    if entry is None:
        return None, 'not cached'
    if entry['key'] != key:
        return None, changed(entry['key'], key)
    if missing := [row for row in rows if row not in entry['rows']]:
        return None, f'not cached: {", ".join(missing)}'
    return {row: entry['rows'][row] for row in rows}, None


def lookup_build(cache, name, lane, key):
    entry = cache['build'].get(name, {}).get(lane)
    if entry is None:
        return None, 'not cached'
    if entry['key'] != key:
        return None, changed(entry['key'], key)
    return entry, None


def collect(data):
    """Reference entries a --full receipt measured with complete series."""
    conf, prep = data['config'], data['prepare']
    meta = dict(date=data['date'], git=prep['git'], mode=data['mode'])
    runtime = {}
    for row, result in data['results'].items():
        name = prep['rows'][row]['package']
        package = prep['packages'][name]
        for lane, key in package['keys'].items():
            if lane not in package['lanes'] or not (samples := chosen(result, lane, conf['reps'])):
                continue
            entry = runtime.setdefault(name, {}).setdefault(lane, dict(key=key, rows={}))
            entry['rows'][row] = dict(meta, samples=[{f: s[f] for f in RUNTIME_FIELDS if f in s} for s in samples])
    build = {}
    for name, tiers in data.get('build_results', {}).items():
        row = prep['build_rows'][name]
        for lane, key in row['keys'].items():
            if lane not in row['lanes']:
                continue
            results = {tier: {cache: [{m: s[m] for m in build_cost.METRICS} for s in samples]
                              for cache in ('cold', 'edit')
                              if (samples := build_cost.selected_samples(widths.get('1', []), lane, cache,
                                                                         conf['build_reps']))}
                       for tier, widths in tiers.items() if lane in build_cost.lanes(row, tier, 1)}
            if results and all(len(caches) == 2 for caches in results.values()):
                build.setdefault(name, {})[lane] = dict(meta, key=key, results=results)
    return dict(runtime=runtime, build=build)

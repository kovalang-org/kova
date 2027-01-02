#!/usr/bin/env python3
"""Pair a candidate compiler against a pinned baseline compiler on equivalent benchmark sources.

Measures compile CPU and RSS (cold and after a one-line edit) and runtime CPU and RSS, in the development and
release tiers, and reports each row's median paired change against the line: within +5% CPU and RSS per row,
and no increase in the median across rows.
"""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess as sp
import sys
import time
from tempfile import TemporaryDirectory

import build_cost
from build_job import failure
from common import ROOT, capture, counts, memory, memory_report, pair, perf, refusal, table, uptime
import paired_runs
import scoreboard_inputs as inputs

sys.path.insert(0, str(ROOT / 'tools'))
from no_core_dumps import no_core_dumps  # noqa: E402
from shared_host import SHARED_HOST, TIMING_ONLY  # noqa: E402

HEAVY = ROOT / 'tools/heavy.sh'
SCRIPT = [sys.executable, str(Path(__file__).resolve())]
BASE_REV = '4f6f273d74808e193c82cc5099c4e3fbc74d4a37'
# A release build from the bootstrap seed, or an earlier one by Zig, which kova_at.py no longer makes.
STAMP = re.compile(rb'([0-9a-fA-F]{4,40})\n(?:(release)\n(seed [0-9a-f]{64})'
                   rb'|(ReleaseFast)\n(zig [0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.+-]+)?))\n?')
LANES = ('base', 'new')
TIERS = ('dev', 'release')
OPT = 'KOVA_INTERNAL_OPT'
LINE, CLOSE = .05, .02
BUILD_ROWS = (*build_cost.SIZES, *build_cost.KOVA_EDITS)
# The baseline compiler predates n-body's declared operators and the ray tracer's geometry vectors.
BASE_PACKAGE_REVS = {
    'nbody': '016c0fc1390e46584fa295126315b71edaa46a30',
    'raytrace': 'fbcd8d9c44d207ec99e0e578240abf5b8ccff31b',
}
# A package the base revision lacks builds the candidate's source in both lanes (`present`). A package whose program
# needs more than an older compiler offers names the first revision that builds it; with an older base its rows are
# left unpaired, with the reason, rather than failed.
NEEDS = {
    'regex_logs': ('d733de9471684fa57315e1d33ed5d6dfacc5ca07', 'std::regex with groups by name'),
    'byte_hash': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`!E` returns and branch-initialized `let`'),
    'num_text': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`String.append`'),
    'shortest_paths': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`std::MinHeap` and wrapping conversions'),
    'alignment': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`!E` returns and wrapping conversions'),
    'string_keys': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', 'growable `String` and `sort_by`'),
    'output_volume': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`BufferedWriter` and formatting options'),
    'ownership_churn': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', 'growable `String`'),
    'concurrency': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`taskgroup`, `std::Cpu`, channels and mutexes'),
    'wide_ints': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', 'writable `List` iteration and wrapping conversions'),
    'unicode_text': ('aeb4b9747bc862d58872cf9985eaea7d417e0a02', '`std::unicode` with `case_fold`, graphemes and width'),
    'math_fns': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`!E` returns and slice `max`'),
    'startup_hello': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`!E` returns'),
    'startup_cli': ('f1f1e9f739564a78c92a8fa8ad0eb93b80d244a8', '`std::flags` and `FileReader.read_all`'),
    'frontend': ('8847a3f42b9d14556a4a38f3806af294e24426d5', 'the earliest compiler verified on the front-end port'),
}
# Compare spellings without rewriting the sources each compiler actually builds.
SPELLING = (
    (re.compile(r'->sort(?=\(\s*[^\s)])'), '->sort_by'),
    (re.compile(r'\bvoid!'), '!'),
    (re.compile(r'\(\?([\w:]+)\)!'), r'?\1!'),
    (re.compile(r'\bString\.from_bytes(?=\()'), 'String.from'),
    (re.compile(r'\bString\.view(?=\()'), 'String.over'),
    (re.compile(r'\.bytes\(\)(?=\.get\(|\[(?:(?!\.\.)[^\[\]\n])+\])'), ''),
    (re.compile(r'\bexpect_eq\b'), 'expect_equal'),
    (re.compile(r'\bexpect_equal\((.+), ([^,\n]+)\)$', re.M), r'expect(\1 == \2)'),
    (re.compile(r'\beq_ignore_case\b'), 'equal_ignore_case'),
    (re.compile(r'\bunicode::fold\b'), 'unicode::case_fold'),
)
# Equivalent source rewrites that are not a token substitution. The runtime rows compare output.
REWRITTEN_FILES = {
    # Declared equality, branch initialization, and formatted conditions.
    'lox': {'src/classes.kova', 'src/interpreter.kova', 'src/interpreter.test.kova',
            'src/number.kova', 'src/parser.kova', 'src/resolver.kova', 'src/scanner.kova', 'src/value.kova'},
    # The same spigot and hash with 64-bit limbs and u128 products.
    'wide_ints': {'src/main.kova'},
    'nbody': {'src/main.kova'},
    'raytrace': {'src/camera.kova', 'src/main.kova', 'src/scene.kova', 'src/vec.kova'},
    # The checksum printed rather than asserted inside the program.
    **{name: {'src/main.kova'} for name in ('lru', 'map', 'sieve', 'sort', 'trees')},
}
# (label, group kind, metric, unit divisor, unit)
STATS = (('compile CPU', 'build', 'cpu_us', 1e3, 'ms'), ('compile RSS', 'build', 'max_rss_kib', 1024, 'MiB'),
         ('runtime CPU', 'run', 'cpu_us', 1e3, 'ms'), ('runtime RSS', 'run', 'rss_kib', 1024, 'MiB'))
CACHES = {'build': ('cold', 'edit'), 'run': ('—',)}
EVENTS = ('instructions:u', 'cycles:u', 'branch-misses', 'cache-misses')


def save(path, data):
    tmp = path.with_suffix('.tmp')
    tmp.write_text(json.dumps(data, indent=2) + '\n')
    tmp.replace(path)


def read(path):
    return json.loads(path.read_text())


def install(prefix, rev):
    """The compiler and revision of an install made by the recipe below, or a ValueError naming the recipe."""
    kova, stamp = prefix / 'bin/kova', prefix / 'REVISION'
    if not kova.is_file():
        problem = f'no compiler at {kova}'
    elif not stamp.is_file():
        problem = f'no revision stamp file at {stamp}'
    else:
        try:
            text = stamp.read_bytes()
        except OSError as e:
            problem = f'cannot read {stamp}: {e.strerror}'
        else:
            if match := STAMP.fullmatch(text):
                actual, mode, builder = (field.decode('ascii') for field in match.groups() if field)
                if rev is None or actual == rev:
                    return dict(kova=str(kova), rev=actual, mode=mode, builder=builder, sha256=inputs.digest(kova))
                problem = f'{stamp} names {actual}, not {rev}'
            else:
                problem = f'{stamp}: expected a hex Git revision, release and seed MANIFEST on separate LF lines'
    rev = rev or capture('git', '-C', ROOT, 'rev-parse', 'HEAD')
    raise ValueError(f'{problem}; get a shared install of {rev} (prints its prefix; builds it once if missing):\n'
                     f'    tools/kova_at.py --release-exact {rev}')


def revision(name):
    try:
        return capture('git', '-C', ROOT, 'rev-parse', '--verify', '--quiet', f'{name}^{{commit}}')
    except sp.CalledProcessError:
        raise ValueError(f'--base-rev {name} names no commit in this repository') from None


def present(rev, paths):
    """Those of `paths` that revision `rev` has."""
    return set(capture('git', '-C', ROOT, 'ls-tree', '--name-only', rev, '--', *paths).splitlines()) if paths else set()


def predates(rev, since):
    """Whether `rev` lacks commit `since` in its history."""
    code = sp.run(['git', '-C', ROOT, 'merge-base', '--is-ancestor', since, rev], stderr=sp.DEVNULL).returncode
    if code not in (0, 1):
        # Not an older base: this checkout lacks `since` (a shallow clone, say), so it can't tell.
        raise ValueError(f'git merge-base --is-ancestor {since[:9]} {rev[:9]}: exit {code}')
    return code == 1


def unpaired(conf):
    """The selected packages the base compiler can't build, with the reason, and the rows and builds left."""
    base = conf['lanes']['base']['rev']
    package = {k: name for _, name, keys in inputs.packages() for k in keys}
    selected = {package.get(k) for k in conf['rows']} | set(conf['builds'])
    skipped = {name: f'base `{base[:9]}` predates {what} (`{since[:9]}`)' for name, (since, what) in NEEDS.items()
               if name in selected and predates(base, since)}
    return (skipped, [k for k in conf['rows'] if package.get(k) not in skipped],
            [k for k in conf['builds'] if k not in skipped])


def archive(dest, rev, paths):
    dest.mkdir(parents=True, exist_ok=True)
    git = sp.Popen(['git', '-C', ROOT, 'archive', rev, *paths], stdout=sp.PIPE)
    sp.run(['tar', '-x', '-C', dest], stdin=git.stdout, check=True)
    if git.wait():
        raise ValueError(f'git archive {rev} failed')


def generator(lane, path):
    spec = importlib.util.spec_from_file_location(f'build_scale_gen_{lane}', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.write_package


def respell(text):
    for pattern, replacement in SPELLING:
        text = pattern.sub(replacement, text)
    return text


def spelling_diff(base, new, name=None):
    """Files whose bytes differ between the two trees beyond the known spelling changes."""
    files = [{p.relative_to(root): p for p in root.rglob('*') if p.is_file()} for root in (base, new)]
    rewrites = REWRITTEN_FILES.get(name, ())
    return sorted(str(p) for p in files[0].keys() | files[1].keys()
                  if p not in files[0] or p not in files[1] or (str(p) not in rewrites and
                      respell(files[0][p].read_text()) != respell(files[1][p].read_text())))


def compile_runtime(work, kova, source, *, env, release):
    exes = paired_runs.compile_copy(work, kova, source, env=env, release=release)
    if len(exes) != 1:
        raise ValueError(f'{len(exes)} executables, not one: {work / "build.log"}')
    return str(exes[0])


def prepare(out, conf):
    lanes = conf['lanes']
    skipped, row_keys, build_names = unpaired(conf)
    conf = dict(conf, rows=row_keys, builds=build_names)
    rows = set(row_keys)
    packages = {name for _, name, keys in inputs.packages() if rows.intersection(keys)}
    packages.update(name for name in conf['builds'] if name not in build_cost.SIZES)
    # Another base revision builds its own sources of every package it has.
    pinned = BASE_PACKAGE_REVS if lanes['base']['rev'] == BASE_REV else {}
    paths = {p: f'bench/{inputs.package_dir(p)}/kova' for p in packages}
    own = present(lanes['base']['rev'], [paths[p] for p in sorted(packages - pinned.keys())])
    shared = {p for p in packages - pinned.keys() if paths[p] not in own}
    trees, write = {}, {}
    for lane in LANES:
        trees[lane] = out / 'src' / lane
        selected = packages if lane == 'new' else packages - shared - pinned.keys()
        archive(trees[lane], lanes[lane]['rev'], ['bench/build_scale/gen.py', *(paths[p] for p in sorted(selected))])
        write[lane] = generator(lane, trees[lane] / 'bench/build_scale/gen.py')
    for name in sorted(packages & pinned.keys()):
        archive(trees['base'], pinned[name], [paths[name]])
    for name in sorted(shared):
        path = paths[name]
        build_cost.stage(trees['new'] / path, trees['base'] / path, ('**/*.kova', 'kova.toml'))
    errors = {}

    # Never inherit an optimiser override into a compiler build.
    base_env = dict(os.environ)
    base_env.pop(OPT, None)

    # Runtime: build the staged source in each lane and selected tier.
    found = {lane: list(paired_runs.packages(out / 'runtime' / lane, conf['rows'], trees[lane] / 'bench', write[lane]))
             for lane in LANES}
    exes = {}
    for (base, name, keys), (new, _, _) in zip(found['base'], found['new'], strict=True):
        if diff := spelling_diff(base, new, name):
            errors.update((key, f'sources differ beyond spelling: {", ".join(diff)}') for key in keys)
            continue
        for lane, source in zip(LANES, (base, new)):
            for tier in TIERS:
                try:
                    exe = compile_runtime(out / 'runtime' / lane / tier / name, lanes[lane]['kova'], source,
                                          env=base_env, release=tier == 'release')
                except (OSError, ValueError, sp.SubprocessError) as e:
                    errors.update((key, f'{lane} {tier}: {e}') for key in keys)
                    exe = None
                for key in keys:
                    exes.setdefault(key, {}).setdefault(tier, []).append(exe)
        print(f'{name}: built {len(LANES) * len(TIERS)} executables', flush=True)
    rows = [key for key in conf['rows'] if key in exes and key not in errors]
    actions, launcher = paired_runs.plan_actions(out, rows)
    for key in rows:
        actions[key]['exes'] = exes[key]

    # Builds: build_cost's cold/edit plan, with each lane's own staged sources.
    builds = {}
    for name in conf['builds']:
        specs = {}
        for lane in LANES:
            dest = out / 'build-inputs' / lane / name
            if name in build_cost.SIZES:
                write[lane](dest, build_cost.SIZES[name], paired_runs.SCALE_SEED)
            else:
                build_cost.stage(trees[lane] / paths[name], dest, ('**/*.kova', 'kova.toml'))
            spec = build_cost.KOVA_EDITS.get(name, build_cost.SCALE_EDIT)
            if (dest / spec[0]).read_text().count(spec[1]) != 1:
                errors[name] = f'{lane}: expected exactly one edit anchor {spec[1]!r} in {spec[0]}'
            specs[lane] = dict(source=str(dest), hashes=inputs.file_hashes(dest), edit=spec,
                               binary=build_cost.manifest_name(dest, name))
        if diff := spelling_diff(*(Path(specs[lane]['source']) for lane in LANES), name=name):
            errors[name] = f'sources differ beyond spelling: {", ".join(diff)}'
        if name not in errors:
            # build_cost names the candidate lane `native` and the compared one `base`.
            builds[name] = dict(lanes={'base': specs['base'], 'native': specs['new']}, errors={}, excluded={})
    return dict(runtime=actions, builds=builds, errors=errors, skipped=skipped, launcher=launcher, tools=inputs.tools())


def groups(plan):
    return [*(f'build/{tier}/{name}' for name in plan['builds'] for tier in TIERS),
            *(f'run/{tier}/{row}' for row, item in plan['runtime'].items() for tier in item['exes'])]


def group_path(out, gid):
    return out / 'groups' / (gid.replace('/', '-') + '.json')


def read_groups(out, plan):
    return {gid: read(path) for gid in groups(plan) if (path := group_path(out, gid)).exists()}


def counter_dir(out, gid, rep, lane):
    return out / 'counter-runs' / gid / str(rep) / lane


def reading_path(raw, cache):
    return raw / ('run.json' if cache == '—' else f'{cache}.json')


def counter_stat(stat, cmd, *, cwd, env):
    try:
        ran = sp.run(perf(stat, EVENTS, cmd), cwd=cwd, env=env, stdin=sp.DEVNULL, capture_output=True, timeout=180)
    except sp.TimeoutExpired as e:
        stderr = (e.stderr or b'').decode(errors='replace').strip()
        raise ValueError(f'perf stat timed out after {e.timeout}s' + (f': {stderr}' if stderr else '')) from e
    stderr = ran.stderr.decode(errors='replace').strip()
    if ran.returncode:
        detail = stderr or (stat.read_text(errors='replace').strip() if stat.exists() else '')
        # perf stat exits with its command's status: a failed build is no reading.
        raise ValueError(failure(cmd, ran.returncode, detail))
    try:
        return counts(stat, EVENTS, user_fallback=True), ran.stdout
    except (OSError, ValueError) as e:
        raise ValueError(f'{stderr}\n{e}' if stderr else str(e)) from e


def observe_build(raw, bconf, spec, lane, name, tier):
    try:
        with TemporaryDirectory(dir=raw) as folder:
            work = Path(folder) / 'work'
            for cache in CACHES['build']:
                info = build_cost.plan(lane, tier, cache, name, spec, bconf, work)
                [step] = info['steps']
                events, _ = counter_stat(raw / f'{cache}.perf', step['argv'], cwd=info['cwd'], env=info['env'])
                save(reading_path(raw, cache), {'counts': events})
    except (OSError, ValueError, sp.SubprocessError) as e:
        # Never count an edit without its preceding cold build.
        for cache in CACHES['build']:
            path = reading_path(raw, cache)
            if not path.exists():
                save(path, {'unavailable': str(e)})


def observe(out, plan, gid, runs, bconf):
    """Independent perf pairs, in fresh build trees or with the same runtime seed and oracle."""
    kind, tier, name = gid.split('/', 2)
    if kind == 'run':
        item = plan['runtime'][name]
    score = None
    for rep in range(runs):
        for lane in pair(LANES, rep):
            raw = counter_dir(out, gid, rep, lane)
            raw.mkdir(parents=True)
            if kind == 'build':
                compiler = 'native' if lane == 'new' else 'base'
                spec = plan['builds'][name]['lanes'][compiler]
                observe_build(raw, bconf, spec, compiler, name, tier)
            else:
                try:
                    exe = Path(item['exes'][tier][LANES.index(lane)])
                    log = raw / 'run'
                    inputs.warm_fixture(item['action'])
                    cmd, env = paired_runs.runtime_command(item, plan['launcher'], exe, log)
                    events, stdout = counter_stat(log.with_suffix('.perf'), cmd, cwd=exe.parent, env=env)
                    score = paired_runs.check_output(item, lane, exe, log, stdout, score)
                    observation = {'counts': events}
                except (OSError, ValueError, sp.SubprocessError) as e:
                    observation = {'unavailable': str(e)}
                save(reading_path(raw, '—'), observation)


def run_counters(out):
    conf, plan = read(out / 'config.json'), read(out / 'plan.json')
    lanes = conf['lanes']
    bconf = dict(kova=lanes['new']['kova'], pair=lanes['base']['kova'])
    for gid, result in read_groups(out, plan).items():
        if 'error' not in result:
            observe(out, plan, gid, conf['counter_runs'], bconf)


def read_counters(out, results, runs, missing):
    def sample(gid, cache, rep, lane):
        try:
            return read(reading_path(counter_dir(out, gid, rep, lane), cache))
        except FileNotFoundError:
            return {'unavailable': missing}
        except (OSError, ValueError) as e:
            return {'unavailable': f'could not read counter observation: {e}'}

    return {gid: {cache: [[sample(gid, cache, rep, lane) for lane in LANES] for rep in range(runs)]
                  for cache in CACHES[gid.split('/', 1)[0]]}
            for gid, result in results.items() if 'error' not in result}


def measure(out, conf, plan, gid, smoke):
    """One timing chunk: every pair of one row in one tier, base and new alternating which goes first."""
    kind, tier, name = gid.split('/', 2)
    pairs = 1 if smoke else conf['pairs']
    result = dict(load_start=uptime(), memory_start=memory())
    lanes = conf['lanes']
    bconf = dict(kova=lanes['new']['kova'], pair=lanes['base']['kova'], smoke=smoke, instrument=False)
    try:
        if kind == 'run':
            item = dict(plan['runtime'][name])
            item['exes'] = item['exes'][tier]
            result['samples'] = paired_runs.run_pairs(f'{name}-{tier}', item, plan['launcher'], pairs, LANES)
        else:
            result['samples'] = []
            for rep in range(pairs):
                r = build_cost.measure(SCRIPT, out, bconf, plan['builds'][name], name, tier, 1, rep)
                for s in r['samples']:
                    keep = {k: s[k] for k in ('cache', 'round', *build_cost.METRICS, 'user_us', 'sys_us', 'error')
                            if k in s}
                    result['samples'].append(dict(keep, lane='new' if s['lane'] == 'native' else 'base'))
            if failed := [s['error'] for s in result['samples'] if 'error' in s]:
                raise ValueError(failed[0])
    except (OSError, ValueError, sp.SubprocessError) as e:
        result['error'] = str(e)
    result['load_end'] = uptime()
    result['memory_end'] = memory()
    path = group_path(out, gid)
    path.parent.mkdir(exist_ok=True)
    save(path, result)
    return result


def run_all(out, smoke):
    """Every chunk in one admission; 1 if a fragmented host stopped timing."""
    no_core_dumps()
    conf, plan = read(out / 'config.json'), read(out / 'plan.json')
    for gid in groups(plan):
        if not group_path(out, gid).exists():
            r = measure(out, conf, plan, gid, smoke)
            print(f'{gid}: {r.get("error", "ok")}', flush=True)
            if not smoke and stopped(gid, r, conf):
                return 1
    return 0


def stopped(gid, result, conf):
    message = refusal(gid, result, conf.get('bench_mode', 'auto'))
    if message:
        print(f'baseline_pair: {message}', file=sys.stderr, flush=True)
    return bool(message)


def load(text):
    return float(text.rsplit('load average:', 1)[1].split(',')[0])


def lines(results):
    """(stat, metric, tier, cache, row, [(base sample, new sample)]) for each measured row."""
    for stat, kind, metric, _, _ in STATS:
        for tier in TIERS:
            for cache in CACHES[kind]:
                for gid, r in results.items():
                    k, t, name = gid.split('/', 2)
                    if (k, t) != (kind, tier) or 'error' in r:
                        continue
                    if kind == 'run':
                        pairs = r['samples']
                    else:
                        by = {(s['lane'], s['round']): s for s in r['samples'] if s['cache'] == cache}
                        pairs = [(by['base', i], by['new', i]) for i in sorted({i for _, i in by})]
                    yield stat, metric, tier, cache, name, pairs


def counter_cell(samples, event):
    """Base → new medians and paired Δ, never mixing kernel+user and user-only counts."""
    keys = (event,) if event.endswith(':u') else (event, event + ':u')
    for key in keys:
        if all(key in s.get('counts', {}) for pair in samples for s in pair):
            pairs = [(b['counts'][key], n['counts'][key]) for b, n in samples]
            base, new = (median(p[i] for p in pairs) for i in (0, 1))
            delta = f' ({median(n / b - 1 for b, n in pairs):+.1%})' if all(b for b, _ in pairs) else ''
            scope = ' [u]' if key != event else ''
            return f'{base:,.0f} → {new:,.0f}{delta}{scope}'
    return '—'


def counter_rows(counters):
    for gid, observations in counters.items():
        kind, tier, name = gid.split('/', 2)
        for cache, pairs in observations.items():
            reasons = [f'{lane} run {i}: {sample["unavailable"]}' for i, samples in enumerate(pairs, 1)
                       for lane, sample in zip(LANES, samples) if 'unavailable' in sample]
            status = 'unavailable — ' + '; '.join(reasons) if reasons else 'ok'
            yield (kind, tier, cache, name, len(pairs), *(counter_cell(pairs, e) for e in EVENTS), status)


def verdict(delta):
    """`ok` up to the line, `over` above it; `close` added within two points of it on either side."""
    side = 'over' if delta > LINE else 'ok'
    return f'{side}, close' if abs(delta - LINE) <= CLOSE + 1e-12 else side


def scrub(value, swaps):
    if isinstance(value, str):
        for before, after in swaps:
            value = value.replace(before, after)
        return value
    if isinstance(value, list):
        return [scrub(v, swaps) for v in value]
    if isinstance(value, dict):
        return {k: scrub(v, swaps) for k, v in value.items()}
    return value


def report(out, counter_failure=None):
    conf, plan = read(out / 'config.json'), read(out / 'plan.json')
    results = read_groups(out, plan)
    runs = conf['counter_runs']
    counters = read_counters(out, results, runs, counter_failure or 'counter phase produced no reading') if runs else {}
    units = {stat: (unit, unit_name) for stat, _, _, unit, unit_name in STATS}
    table_rows, summary, receipt_rows, by_stat = [], [], [], {}
    cpu_pairs = {}
    for stat, metric, tier, cache, name, samples in lines(results):
        if stat == 'runtime CPU' and tier == 'release':
            cpu_pairs[name] = samples
        pairs = [(b[metric], n[metric]) for b, n in samples]
        unit, unit_name = units[stat]
        deltas = [n / b - 1 for b, n in pairs]
        mid = median(deltas)
        by_stat.setdefault((stat, tier, cache), []).append(mid)
        base, new = (median(p[i] for p in pairs) / unit for i in (0, 1))
        table_rows.append((stat, tier, cache, name, len(pairs), f'{base:,.1f} {unit_name}', f'{new:,.1f} {unit_name}',
                           f'{mid:+.1%}', f'{min(deltas):+.1%} … {max(deltas):+.1%}', verdict(mid)))
        receipt_rows.append(dict(stat=stat, tier=tier, cache=cache, row=name, pairs=pairs, median_delta=mid))
    for (stat, tier, cache), mids in by_stat.items():
        over = sum(d > LINE for d in mids)
        close = sum(verdict(d).endswith('close') for d in mids)
        met = 'met' if max(mids) <= LINE and median(mids) <= 0 else 'not met'
        summary.append(dict(stat=stat, tier=tier, cache=cache, rows=len(mids), over=over, close=close,
                            median_delta=median(mids), bar=met))
    failures = [(name, msg) for name, msg in plan['errors'].items()]
    failures += [(gid, r['error']) for gid, r in results.items() if 'error' in r]
    failures += [(gid, 'not measured') for gid in groups(plan) if gid not in results]
    starts = [r['load_start'] for r in results.values()]
    ends = [r['load_end'] for r in results.values()]
    loads = [load(x) for x in starts + ends]
    lanes = conf['lanes']
    text = '\n\n'.join([
        '# Baseline pair',
        f'{conf["date"]}. Base `{lanes["base"]["rev"][:9]}` ({lanes["base"]["mode"]}, {lanes["base"]["builder"]}) and '
        f'new `{lanes["new"]["rev"][:9]}` ({lanes["new"]["mode"]}, {lanes["new"]["builder"]}), each building its own '
        f'revision\'s sources. {conf["pairs"]} pairs per row on CPU 5, '
        f'{"one measure-quiet session" if conf["quiet"] else "one measure call per row and tier"}; '
        f'the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS '
        f'the program\'s peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 '
        f'points of +5% on either side. Bar: no row over +5% and no median increase across rows.',
        f'Both compilers build as shipped: `{OPT}` is unset for every build.',
        f'Load average (1 min): {load(starts[0]) if starts else "—"} at start, {load(ends[-1]) if ends else "—"} at '
        f'end, {min(loads, default=0):.1f}–{max(loads, default=0):.1f} across chunks.',
        *memory_report(list(results.items()), conf.get('bench_mode', 'auto')),
        '## Summary',
        *([] if failures else inputs.release_cpu_summary(cpu_pairs)),
        table('Stat,Tier,Cache,Rows,Over,Close,Median Δ across rows,Bar',
              [(s['stat'], s['tier'], s['cache'], s['rows'], s['over'], s['close'], f'{s["median_delta"]:+.1%}', s['bar'])
               for s in summary]),
        '## Rows',
        table('Stat,Tier,Cache,Row,Pairs,Base median,New median,Median Δ,Δ range,Verdict', table_rows),
        *(['## Counters (separate runs)',
           'Base → new medians and paired Δ from separate perf runs, not part of the verdict. '
           '[u] marks user-space fallback; different event scopes are not compared.',
           table('Kind,Tier,Cache,Row,Pairs,' + ','.join(EVENTS) + ',Status', counter_rows(counters))] if counters else []),
        *(['## Failures', table('Row or chunk,Reason', failures)] if failures else []),
        *(['## Not paired', 'The base compiler predates what these packages need; their rows are left out, not failed.',
           table('Package,Reason', plan.get('skipped', {}).items())] if plan.get('skipped') else []),
    ]) + '\n'
    home = str(Path.home())
    swaps = [(str(out), '.'), *((str(Path(lanes[lane]['kova']).parents[1]), f'<{lane} install>') for lane in LANES),
             (str(ROOT), '<checkout>'), (home, '~')]
    (out / 'REPORT.md').write_text(scrub(text, swaps))
    receipt = dict(schema=3, config=conf, plan=plan, groups=results, rows=receipt_rows, summary=summary, counters=counters)
    save(out / 'receipt.json', scrub(receipt, swaps))
    for s in summary:
        print(f'{s["stat"]} {s["tier"]}{" " + s["cache"] if s["cache"] != "—" else ""}: median {s["median_delta"]:+.1%}, {s["over"]}/{s["rows"]} over, '
              f'{s["close"]} close: {s["bar"]}')
    print(f'baseline_pair: {len(failures)} failure(s); {out / "REPORT.md"}')
    return int(bool(failures))


def selection(only):
    if not only:
        # The scoreboard's default rows: Lox's short inputs and the 5,000-file LOC tree.
        return inputs.select(None, False) + list(paired_runs.SCALE), list(BUILD_ROWS)
    rows, builds = set(), set()
    for name in only:
        size = name.removeprefix('build_scale/')
        build = size if size in build_cost.SIZES else name if name in build_cost.KOVA_EDITS else None
        builds.update([build] if build else [])
        if f'build_scale/{size}' in paired_runs.SCALE:
            rows.add(f'build_scale/{size}')
            continue
        try:
            # A package selects all its rows but the 200,000-file LOC tree, which needs its exact name.
            rows.update(k for k in inputs.select([name], True) if k != 'loc/200000' or k == name)
        except ValueError:
            if not build:
                raise ValueError(f'unknown row {name!r}; build rows: {", ".join(BUILD_ROWS)}') from None
    return [k for k in [*inputs.select(None, True), *paired_runs.SCALE] if k in rows], [k for k in BUILD_ROWS if k in builds]


def counter_phase(out):
    # Always use a new shared lease with a 10 min wall cap, even after --quiet.
    print('Collecting counters in a separate measure lease (10-minute wall cap)', flush=True)
    try:
        ran = sp.run([HEAVY, 'measure', '--', *SCRIPT, '_counters', out], stderr=sp.PIPE, text=True, errors='replace')
    except OSError as e:
        return f'could not start counter phase: {e}'
    if ran.stderr:
        print(ran.stderr, end='', file=sys.stderr)
    if ran.returncode:
        reason = 'counter phase exceeded its wall cap' if ran.returncode == 124 else 'counter phase failed'
        detail = ran.stderr.strip()
        return f'{reason} (measure exit {ran.returncode})' + (f': {detail}' if detail else '')
    return None


def main():
    if len(sys.argv) > 2 and sys.argv[1] == '_build_scope':
        build_cost.worker(Path(sys.argv[2]))
        return 0
    if len(sys.argv) > 2 and sys.argv[1] in ('_prepare', '_measure', '_timing', '_smoke', '_counters'):
        out = Path(sys.argv[2])
        if sys.argv[1] == '_prepare':
            save(out / 'plan.json', prepare(out, read(out / 'config.json')))
        elif sys.argv[1] == '_measure':
            no_core_dumps()
            measure(out, read(out / 'config.json'), read(out / 'plan.json'), sys.argv[3], False)
        elif sys.argv[1] == '_counters':
            no_core_dumps()
            run_counters(out)
        else:
            return run_all(out, sys.argv[1] == '_smoke')
        return 0
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('output', type=Path, help='new results directory')
    p.add_argument('--new', type=Path, required=True, metavar='PREFIX', help='candidate install (bin/kova, REVISION)')
    p.add_argument('--base', type=Path, required=True, metavar='PREFIX', help='baseline install of --base-rev')
    p.add_argument('--base-rev', default=BASE_REV, metavar='SHA',
                   help=f'baseline revision (default {BASE_REV[:9]}); another revision builds its own sources of every '
                   'package it has')
    p.add_argument('--only', nargs='+', action='extend', metavar='ROW',
                   help='runtime rows or packages (scoreboard names, build_scale/10k, build_scale/100k) and build rows ('
                   + ', '.join(BUILD_ROWS) + '); a package name selects both')
    p.add_argument('--pairs', type=int, default=3)
    p.add_argument('--counter-runs', type=int, default=1, metavar='N',
                   help='separate perf runs per lane and row (default: 1; 0 to skip)')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--smoke', action='store_true', help='build every lane and check every output once, untimed')
    mode.add_argument('--quiet', action='store_true', help='time in one exclusive measure-quiet session')
    p.add_argument('--hold-tests', action='store_true', help='with --quiet, also hold test jobs (10 min cap)')
    args = p.parse_args()
    if not SHARED_HOST:
        p.error(TIMING_ONLY)
    if args.pairs < 1:
        p.error('--pairs must be positive')
    if args.counter_runs < 0:
        p.error('--counter-runs must be nonnegative')
    if args.hold_tests and not args.quiet:
        p.error('--hold-tests requires --quiet')
    try:
        base_rev = revision(args.base_rev)
        lanes = dict(base=install(args.base.resolve(), base_rev), new=install(args.new.resolve(), None))
        rows, builds = selection(args.only)
    except (OSError, ValueError) as e:
        p.exit(2, f'baseline_pair: {e}\n')
    out = args.output.resolve()
    out.mkdir(parents=True)
    conf = dict(lanes=lanes, rows=rows, builds=builds, pairs=args.pairs, smoke=args.smoke,
                counter_runs=args.counter_runs, quiet=args.quiet,
                bench_mode=os.environ.get('KOVA_BENCH_MODE', 'auto'), date=time.strftime('%Y-%m-%d %H:%M %z'),
                checkout=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'), argv=sys.argv[1:])
    save(out / 'config.json', conf)
    print(f'Preparing {len(rows)} runtime row(s) and {len(builds)} build row(s) in a test scope', flush=True)
    if sp.run([HEAVY, 'test', '--', *SCRIPT, '_prepare', out]).returncode:
        p.exit(1, 'baseline_pair: preparation failed; nothing timed\n')
    plan = read(out / 'plan.json')
    for name, msg in plan['errors'].items():
        print(f'{name}: {msg}', flush=True)
    for name, msg in plan.get('skipped', {}).items():
        print(f'{name}: not paired: {msg}', flush=True)
    if args.smoke:
        code = sp.run([HEAVY, 'test', '--', *SCRIPT, '_smoke', out]).returncode
        results = [read(path) for gid in groups(plan) if (path := group_path(out, gid)).exists()]
        failed = len(plan['errors']) + sum('error' in r for r in results) + len(groups(plan)) - len(results)
        print(f'baseline_pair: smoke {len(results) - sum("error" in r for r in results)}/{len(groups(plan))} chunks '
              f'passed; {failed} failure(s)')
        return int(bool(code or failed))
    timing_failed = False
    if args.quiet:
        timing_failed = sp.run([HEAVY, 'measure-quiet', *(['--hold-tests'] if args.hold_tests else []),
                                '--', *SCRIPT, '_timing', out]).returncode != 0
    else:
        for gid in groups(plan):
            code = sp.run([HEAVY, 'measure', '--', *SCRIPT, '_measure', out, gid]).returncode
            timing_failed = code != 0
            r = read(path) if (path := group_path(out, gid)).exists() else {'error': 'measure call failed'}
            print(f'{gid}: {r.get("error", "ok" if not code else f"measure exited {code}")} '
                  f'({r.get("load_start", "").strip()})', flush=True)
            if code:
                break  # A failed lease or teardown can leave host settings unrestored.
            if stopped(gid, r, conf):
                timing_failed = True
                break
    counter_failure = None
    if args.counter_runs:
        if timing_failed:
            counter_failure = 'counter phase skipped after verdict timing failed'
        elif groups(plan):
            counter_failure = counter_phase(out)
    # A receipt may already have been written when verdict lease teardown fails.
    return int(bool(report(out, counter_failure) or timing_failed))


if __name__ == '__main__':
    sys.exit(main())

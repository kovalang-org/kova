#!/usr/bin/env python3
"""Exact counts of two compilers' release programs, per scoreboard row, across code layouts, with the regression bar.

  bench/row_counts.py --base REF|KOVA --head REF|KOVA --rows ROW... [--layouts N] [--rounds N]
                      [--selfhost DIR] [--mac] [--out DIR]

Each compiler is a commit (an optimised install from tools/kova_at.py, built once per commit) or a kova binary.
Each builds each row's program once per layout: layout 0 as `kova build --release` writes it, layout k with
KOVA_INTERNAL_LAYOUT_SEED=k, which puts a seeded pad of under 64 bytes before each Kova body (in steps of its
alignment on x86-64, of one instruction on arm64), so the code lands elsewhere with the same instructions. Then,
per row and round, a chunk under `tools/heavy.sh measure` runs each layout's two programs in turn (which goes first
alternates), each under `setarch -R` and `perf stat -e instructions:u,cycles:u` on the timing core, every output
checked by the scoreboard's oracle and hash seeds pinned as baseline_pair.py pins them. A shared host only
(tools/shared_host.py).

--mac builds the programs here for macos-arm64 and runs them on the Mac (KOVA_REMOTE_HOST) through
tools/remote_run.py, at this checkout's HEAD commit, which must hold this file: macOS's per-process instructions and
cycles (bench/rusage_launch.c), no pinning or pinned hash seeds. The programs go to ~/kova-work/row-counts-* there,
deleted at the end.

--selfhost DIR adds the self-hosted front end's row: DIR's tools/kova-bench over its upstream/kova corpus (x86-64).

The bar: a row regressed when its instructions rose by +0.5% or more, or its cycles by +2% or more, by both the min
and the median over its rounds, in every one of at least 4 layouts; `too close` when at least half the layouts reach
+2% but that isn't reproduced; else `ok`. A row whose layouts gave identical programs counts as one layout.
"""

import argparse
import json
import os
import secrets
from pathlib import Path
import shlex
import shutil
from statistics import mean, median
import subprocess as sp
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

from common import ROOT, counts, measured, pair, perf, table, values
import paired_runs
import scoreboard_inputs as inputs

HEAVY = ROOT / 'tools/heavy.sh'
REMOTE = ROOT / 'tools/remote_run.py'
SCRIPT = [sys.executable, str(Path(__file__).resolve())]
LANES = ('base', 'head')
EVENTS = ('instructions:u', 'cycles:u')
SEED_ENV = 'KOVA_INTERNAL_LAYOUT_SEED'
INSTRUCTIONS_BAR, CYCLES_BAR, MIN_LAYOUTS = .005, .02, 4
SELFHOST = 'selfhost'
RUN_TIMEOUT = 300
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15']


def say(message):
    print('row_counts: ' + message, file=sys.stderr, flush=True)


def read(path):
    return json.loads(Path(path).read_text())


def save(path, data):
    Path(path).write_text(json.dumps(data, indent=1) + '\n')


def safe(row):
    return row.replace('/', '-')


# The verdict.

def verdict(instructions, cycles, distinct):
    """The bar's verdict from the instructions' change (head / base - 1), each layout's change in cycles (the lesser
    of the changes in min and median: a row's runs can fall into two modes a few percent apart, and the min of a few
    rounds then tells which program happened to catch the fast one), and how many layouts gave distinct programs."""
    if instructions >= INSTRUCTIONS_BAR:
        return 'regressed'
    over = sum(d >= CYCLES_BAR for d in cycles)
    if over == len(cycles) and distinct >= MIN_LAYOUTS:
        return 'regressed'
    # One layout in four over the bar is what two identical programs show under load.
    return 'too close' if 2 * over >= len(cycles) else 'ok'


def summarize(layouts, distinct):
    """One row's figures from its samples per layout (each a list of {lane, instructions, cycles, work, ...})."""
    def lane(samples, name, metric):
        return values([s for s in samples if s['lane'] == name], metric)

    instr = {name: median(v for samples in layouts for v in lane(samples, name, 'instructions')) for name in LANES}
    per = []
    for samples in layouts:
        base, head = (lane(samples, name, 'cycles') for name in LANES)
        per.append(dict(base_min=min(base), head_min=min(head), min=min(head) / min(base) - 1,
                        median=median(head) / median(base) - 1))
    d_instr = instr['head'] / instr['base'] - 1
    spread = {name: (max(p[f'{name}_min'] for p in per) / min(p[f'{name}_min'] for p in per) - 1) for name in LANES}
    return dict(instructions=instr, instructions_delta=d_instr, layouts=per, spread=spread, distinct=distinct,
                verdict=verdict(d_instr, [min(p['min'], p['median']) for p in per], distinct))


def pct(x, places=2):
    return f'{x * 100:+.{places}f}%'


def render(receipt):
    rows = []
    for row, r in receipt['rows'].items():
        if 'error' in r:
            rows.append((f'`{row}`', '', '', '', '', '', '', f'failed: {r["error"][:200]}'))
            continue
        per = r['layouts']
        notes = ([f'{r["distinct"]} distinct layouts' if r['distinct'] > 1 else 'layouts identical']
                 if r['distinct'] < len(per) else [])
        notes += ['same bytes'] * r.get('same_bytes', False)
        rows.append((f'`{row}`', f'{r["instructions"]["base"]:,.0f}', pct(r['instructions_delta'], 3),
                     ' '.join(pct(p['min']) for p in per),
                     f'{pct(mean(p["min"] for p in per))} [{pct(min(p["min"] for p in per))}, '
                     f'{pct(max(p["min"] for p in per))}]', pct(mean(p['median'] for p in per)),
                     f'{r["spread"]["base"] * 100:.2f}% / {r["spread"]["head"] * 100:.2f}%',
                     r['verdict'] + (f' ({", ".join(notes)})' if notes else '')))
    load = receipt.get('load', {})
    return '\n'.join([
        f'# Row counts: {receipt["base"]} → {receipt["head"]} ({receipt["target"]})', '',
        f'{receipt["layouts"]} layouts × {receipt["rounds"]} alternating rounds per lane; '
        f'1-minute load while timing {load.get("min", 0):.1f}–{load.get("max", 0):.1f}.',
        *(f'- {line}' for line in receipt.get('uptime', [])), '',
        table('Row,Instructions (base),Δ instructions,Δ cycles (min) per layout,Δ cycles (min) mean [range],'
              'Δ cycles (median) mean,Layout spread base / head,Verdict', rows), '',
        f'Bar: regressed at Δ instructions ≥ +{INSTRUCTIONS_BAR:.1%} or Δ cycles ≥ +{CYCLES_BAR:.0%} in each of '
        f'≥ {MIN_LAYOUTS} layouts. Layout spread: max / min − 1 of a lane\'s min cycles over the layouts.', ''])


# Building.

def compiler(spec):
    """A kova binary: SPEC itself if it is a file, else the optimised install of the commit SPEC names."""
    if Path(spec).is_file():
        return dict(kova=str(measured(spec).resolve()), name=spec)
    import kova_at
    sha = kova_at.resolve(spec)
    return dict(kova=str(kova_at.install(sha) / 'bin/kova'), name=f'{spec} ({sha[:9]})')


def selection(names, mac):
    """The scoreboard rows names select (as baseline_pair.py --only does), and whether the self-host row is one."""
    import baseline_pair
    rest = [n for n in names if n != SELFHOST]
    rows = baseline_pair.selection(rest)[0] if rest else []
    if mac and (bad := [r for r in rows if r in paired_runs.SCALE] + [SELFHOST] * (SELFHOST in names)):
        raise ValueError(f'--mac runs the scoreboard\'s rows alone: not {", ".join(bad)}')
    return rows, SELFHOST in names


def selfhost_source(out, checkout):
    """A copy of the self-host package and its benchmark (not the corpus), and the benchmark's manifest."""
    checkout = Path(checkout).resolve()
    root = out / 'inputs' / SELFHOST
    for part in ('kova.toml', 'src', 'tools/kova-bench'):
        source, dest = checkout / part, root / part
        dest.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir():
            shutil.copytree(source, dest, ignore=shutil.ignore_patterns('kova-out'))
        else:
            shutil.copyfile(source, dest)
    corpus = checkout / 'upstream/kova'
    manifest = out / 'inputs' / 'selfhost.manifest'
    manifest.write_bytes(sp.run(['git', '-C', str(corpus), 'ls-files', '-z', '--', 'lib/std/*.kova',
                                 'tests/cases/*.kova'], check=True, capture_output=True).stdout)
    return root, str(corpus), str(manifest)


def build_one(work, kova, source, package, seed, target):
    env = {k: v for k, v in os.environ.items() if k != SEED_ENV}
    if seed:
        env[SEED_ENV] = str(seed)
    extra = (f'--target={target}',) if target else ()
    exes = paired_runs.compile_copy(work, kova, source, env=env, release=True, extra=extra, package=package)
    if len(exes) != 1:
        raise ValueError(f'{len(exes)} executables, not one: {work / "build.log"}')
    return str(exes[0])


def build(out):
    """Every row's program per lane and layout (out/config.json); the plan's rows with their programs."""
    conf = read(out / 'config.json')
    seeds = range(conf['layouts'])
    jobs, found = {}, {}
    sources = [(s, '.', n, k) for s, n, k in paired_runs.packages(out, conf['rows'])]
    if conf['selfhost']:
        root, corpus, manifest = selfhost_source(out, conf['selfhost'])
        sources.append((root, 'tools/kova-bench', SELFHOST, [SELFHOST]))
        found[SELFHOST] = dict(action=dict(kind=SELFHOST, argv=[corpus], stdin=manifest), seed={})
    with ThreadPoolExecutor(max_workers=4) as pool:
        for source, package, name, keys in sources:
            for lane in LANES:
                for seed in seeds:
                    work = out / 'build' / lane / f's{seed}' / name
                    jobs[name, lane, seed] = (keys, pool.submit(build_one, work, conf['lanes'][lane]['kova'], source,
                                                                package, seed, conf['target']))
    rows, errors = {}, {}
    for (name, lane, seed), (keys, job) in jobs.items():
        for key in keys:
            try:
                rows.setdefault(key, {}).setdefault(lane, []).append(job.result())
            except (OSError, ValueError, sp.SubprocessError) as e:
                errors[key] = f'{lane} layout {seed}: {e}'
    if conf['target']:
        plan = {key: {} for key in rows if key not in errors}
        launcher = None
    else:
        plan, launcher = paired_runs.plan_actions(out, [k for k in rows if k not in errors and k != SELFHOST])
        plan.update({k: v for k, v in found.items() if k not in errors})
        if launcher is None and plan:
            launcher = inputs.build_launcher(out)['exe']
    for key, item in plan.items():
        item['exes'] = rows[key]
        digests = {lane: [inputs.digest(p) for p in rows[key][lane]] for lane in LANES}
        item['distinct'] = min(len(set(d)) for d in digests.values())
        item['same_bytes'] = digests['base'] == digests['head']
    say(f'built {sum(len(e) for r in rows.values() for e in r.values())} programs' +
        ''.join(f'; {k}: {e}' for k, e in errors.items()))
    return dict(rows=plan, errors=errors, launcher=launcher)


# Timing here (x86-64, a shared host).

def chunk(out, row, round_):
    """One round of a row inside `heavy.sh measure`: each layout's two programs in turn, the first of each pair
    alternating, so that the host's drift over a run falls on every layout alike: out/counts/ROW-rROUND.json."""
    plan = read(out / 'plan.json')
    item = plan['rows'][row]
    action = item['action']
    samples, score = [], None
    load = [os.getloadavg()[0]]
    for layout in range(len(item['exes']['base'])):
        for lane in pair(list(LANES), round_ + layout):
            exe = Path(item['exes'][lane][layout])
            raw = out / 'runs' / safe(row) / f's{layout}' / f'{lane}-{round_}'
            raw.parent.mkdir(parents=True, exist_ok=True)
            inputs.warm_fixture(action)
            cmd, env = paired_runs.runtime_command(item, plan['launcher'], exe, raw)
            stat = raw.with_suffix('.perf')
            with open(action.get('stdin', os.devnull), 'rb') as stdin:
                ran = sp.run(['setarch', '-R', *perf(str(stat), EVENTS, cmd)], cwd=exe.parent, env=env, stdin=stdin,
                             capture_output=True, timeout=RUN_TIMEOUT)
            if ran.returncode or ran.stderr:
                raise ValueError(f'{exe}: exit {ran.returncode}: {ran.stderr.decode(errors="replace")[:400]}')
            sample = dict(lane=lane, layout=layout, round=round_,
                          **dict(zip(('instructions', 'cycles'), counts(stat, EVENTS, user_fallback=True).values())))
            if action['kind'] == SELFHOST:
                first = ran.stdout.split(b'\n', 1)[0]
                if score not in (None, first) or not first.startswith(b'files='):
                    raise ValueError(f'{exe}: output {first[:200]!r} differs from {score!r}')
                score = first
            elif action['kind'] == 'scale':
                score = paired_runs.check_output(item, lane, exe, raw, ran.stdout, score)
            else:
                # Both lanes are today's mains built by a native compiler: json's and set's check their checksum
                # inside and print nothing, which the oracle takes from a native lane alone.
                work = paired_runs.check_output(item, 'native', exe, raw, ran.stdout, score)
                if action.get('benchmark') == 'zoo_batch':
                    sample.update(work=work, variable_work=True)
            samples.append(sample)
    load.append(os.getloadavg()[0])
    save(out / 'counts' / f'{safe(row)}-r{round_}.json', dict(samples=samples, load=load))


def by_layout(rounds, layouts):
    """Each layout's samples and the load readings, from the readings of each round."""
    return [dict(samples=[s for r in rounds for s in r['samples'] if s['layout'] == k],
                 load=[x for r in rounds for x in r['load']]) for k in range(layouts)]


def time_here(out, conf, plan):
    (out / 'counts').mkdir(exist_ok=True)
    found = {}
    for row in plan['rows']:
        rounds = []
        for round_ in range(conf['rounds']):
            ran = sp.run([HEAVY, 'measure', '--', *SCRIPT, '_chunk', str(out), row, str(round_)],
                         stderr=sp.PIPE, text=True, errors='replace')
            if ran.returncode:
                why = ran.stderr.strip().splitlines()[-1:] or ['no output']
                found[row] = dict(error=f'round {round_}: measure exit {ran.returncode}: {why[0][:300]}')
                break
            rounds.append(read(out / 'counts' / f'{safe(row)}-r{round_}.json'))
        else:
            found[row] = by_layout(rounds, conf['layouts'])
        say(f'{row}: timed' if 'error' not in found[row] else f'{row}: {found[row]["error"]}')
    return found


# Timing on the Mac.

def mac_measure(remote_dir):
    """On the Mac, in a checkout: time the plan under remote_dir; print each row's layouts as JSON."""
    import targets
    remote_dir = Path(remote_dir)
    conf = read(remote_dir / 'plan.json')
    work = remote_dir / 'work'
    work.mkdir()
    targets.build_launcher(work)
    found = {}
    for row, exes in conf['rows'].items():
        try:
            action = targets.row_action(row, work)
            env = dict(targets.ENV, PATH=os.environ['PATH'], **action.get('env', {}))
            inputs.warm_fixture(action)
            rounds = []
            for round_ in range(-1, conf['rounds']):  # round -1: untimed, as a fresh program's first run is cold
                samples, load = [], [os.getloadavg()[0]]
                for layout in range(conf['layouts']):
                    for lane in pair(list(LANES), max(round_, 0) + layout):
                        exe = remote_dir / exes[lane][layout]
                        r = targets.run(inputs.runtime_argv(action, str(exe)), exe.parent, env)
                        if r['status'] or r['stderr']:
                            raise ValueError(f'{lane} layout {layout}: exit {r["status"]}, '
                                             f'stderr {r["stderr"][:200]!r}')
                        work_done = inputs.oracle(action, 'native', r['stdout'])
                        samples.append(dict(lane=lane, layout=layout, round=round_, instructions=r['instructions'],
                                            cycles=r['cycles'], work=work_done,
                                            variable_work=action.get('benchmark') == 'zoo_batch'))
                load.append(os.getloadavg()[0])
                if round_ >= 0:
                    rounds.append(dict(samples=samples, load=load))
            found[row] = by_layout(rounds, conf['layouts'])
        except (OSError, ValueError, sp.SubprocessError, KeyError) as e:
            found[row] = dict(error=str(e))
        say(f'{row}: {found[row]["error"]}' if isinstance(found[row], dict) else f'{row}: timed')
    json.dump(dict(rows=found, uptime=sp.check_output(['uptime'], text=True).strip()), sys.stdout)
    print()
    return 0


def time_mac(out, conf, plan):
    dest = os.environ.get('KOVA_REMOTE_HOST')
    if not dest:
        raise SystemExit('row_counts: --mac needs KOVA_REMOTE_HOST, the Mac\'s ssh destination')
    sha = sp.run(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], check=True, capture_output=True,
                 text=True).stdout.strip()
    stage = out / 'mac'
    rows = {}
    for row, item in plan['rows'].items():
        rows[row] = {}
        for lane in LANES:
            rows[row][lane] = []
            for layout, exe in enumerate(item['exes'][lane]):
                rel = Path(lane) / f's{layout}' / safe(row) / Path(exe).name
                (stage / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(exe, stage / rel)
                rows[row][lane].append(str(rel))
    save(stage / 'plan.json', dict(rows=rows, layouts=conf['layouts'], rounds=conf['rounds']))
    home = sp.run([*SSH, dest, 'echo $HOME'], check=True, capture_output=True, text=True).stdout.strip()
    remote_dir = f'{home}/kova-work/row-counts-{secrets.token_hex(4)}'
    quoted = shlex.quote(remote_dir)
    uptime = [sp.run([*SSH, dest, 'uptime'], capture_output=True, text=True).stdout.strip()]
    tar = sp.Popen(['tar', '-C', str(stage), '-cf', '-', '.'], stdout=sp.PIPE)
    try:
        sp.run([*SSH, dest, f'mkdir -p {quoted} && touch {quoted}/.metadata_never_index && tar -C {quoted} -xf -'],
               stdin=tar.stdout, check=True)
        tar.wait()
        ran = sp.run([sys.executable, str(REMOTE), '--host', 'macos', '--at', sha, '--no-build', '--',
                      'python3', 'bench/row_counts.py', '_mac', remote_dir], cwd=ROOT, stdout=sp.PIPE, text=True)
        if ran.returncode:
            raise SystemExit(f'row_counts: the Mac run exited {ran.returncode}')
        result = json.loads(ran.stdout)
    finally:
        sp.run([*SSH, dest, f'rm -rf {quoted}'])
    return result['rows'], uptime + [result['uptime']]


# The run.

def run(args):
    rows, selfhost = selection(args.rows, args.mac)
    if args.selfhost is None and selfhost:
        raise SystemExit('row_counts: the selfhost row needs --selfhost DIR (a kova-selfhost checkout)')
    rows += [SELFHOST] * bool(args.selfhost)
    if not args.mac:
        from shared_host import SHARED_HOST, TIMING_ONLY
        if not SHARED_HOST:
            raise SystemExit(f'row_counts: {TIMING_ONLY}; --mac times on the Mac')
    lanes = {'base': compiler(args.base), 'head': compiler(args.head)}
    for lane in lanes.values() if args.mac else ():
        runtime = Path(lane['kova']).resolve().with_name('kova-runtime')
        if not (runtime / 'aarch64-macos').is_dir():
            raise SystemExit(f'row_counts: {lane["name"]} does not link for macOS: its install in {runtime.parents[1]} was '
                             'made without the macOS archives; remove it and run this again to rebuild it')
    out = Path(args.out).resolve() if args.out else Path(tempfile.mkdtemp(prefix='row-counts.', dir='/var/tmp'))
    if args.out:
        out.mkdir(parents=True, exist_ok=False)
    try:
        conf = dict(lanes=lanes, rows=[r for r in rows if r != SELFHOST], selfhost=args.selfhost,
                    layouts=args.layouts, rounds=args.rounds, target='macos-arm64' if args.mac else None)
        save(out / 'config.json', conf)
        say(f'building {len(rows)} rows × {args.layouts} layouts × 2 compilers in {out}')
        if sp.run([HEAVY, 'test', '--', *SCRIPT, '_build', str(out)]).returncode:
            raise SystemExit('row_counts: the build failed')
        plan = read(out / 'plan.json')
        uptime = [sp.check_output(['uptime'], text=True).strip()]
        if args.mac:
            timed, uptime = time_mac(out, conf, plan)
        else:
            timed = time_here(out, conf, plan)
            uptime.append(sp.check_output(['uptime'], text=True).strip())
        results = {row: dict(error=e) for row, e in plan['errors'].items()}
        loads = []
        for row, found in timed.items():
            if isinstance(found, dict):
                results[row] = found
                continue
            loads += [x for layout in found for x in layout['load']]
            item = plan['rows'][row]
            results[row] = dict(summarize([layout['samples'] for layout in found], item['distinct']),
                                same_bytes=item['same_bytes'])
        receipt = dict(base=lanes['base']['name'], head=lanes['head']['name'], target=conf['target'] or 'linux-x86_64',
                       layouts=args.layouts, rounds=args.rounds, uptime=uptime,
                       load=dict(min=min(loads), max=max(loads)) if loads else {},
                       rows={row: results[row] for row in rows if row in results}, raw=timed)
        text = render(receipt)
        save(out / 'receipt.json', receipt)
        (out / 'REPORT.md').write_text(text)
        print(text)
        return int(any(r.get('verdict') != 'ok' for r in receipt['rows'].values()))
    finally:
        if not args.out:
            shutil.rmtree(out)


def parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--base', required=True, metavar='REF|KOVA', help='the compiler compared against')
    p.add_argument('--head', required=True, metavar='REF|KOVA', help='the compiler judged')
    p.add_argument('--rows', nargs='+', required=True, metavar='ROW',
                   help=f'scoreboard rows or packages (as baseline_pair.py --only), or {SELFHOST}')
    p.add_argument('--layouts', type=int, default=MIN_LAYOUTS, choices=range(1, 17), metavar='N',
                   help=f'layouts per program, 1–16 (default {MIN_LAYOUTS}): 0 as shipped, then seeds 1..N-1')
    p.add_argument('--rounds', type=int, default=5, choices=range(1, 21), metavar='N',
                   help='alternating rounds per layout and lane, 1–20 (default 5)')
    p.add_argument('--selfhost', metavar='DIR', help='a kova-selfhost checkout: adds its front-end row')
    p.add_argument('--mac', action='store_true', help='time on the Mac (KOVA_REMOTE_HOST) instead')
    p.add_argument('--out', metavar='DIR', help='keep the programs, counts, receipt.json and REPORT.md in DIR (new)')
    return p


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ['_build']:
        out = Path(argv[1])
        save(out / 'plan.json', build(out))
        return 0
    if argv[:1] == ['_chunk']:
        chunk(Path(argv[1]), argv[2], int(argv[3]))
        return 0
    if argv[:1] == ['_mac']:
        return mac_measure(argv[1])
    args = parser().parse_args(argv)
    try:
        return run(args)
    except ValueError as e:
        raise SystemExit(f'row_counts: {e}') from None


if __name__ == '__main__':
    sys.exit(main())

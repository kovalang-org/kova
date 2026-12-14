"""Paired runtime runs: build copies of the benchmark packages, plan each row's
runtime action, oracle and pinned hash seed, and run executables in alternating
pairs (`baseline_pair.py`)."""

import os
import re
from pathlib import Path
import shutil
import subprocess as sp

from build_job import logged_failure
import scoreboard_inputs as inputs
from kova_output import build_output_flags
from build_scale.gen import write_package

SCALE = {'build_scale/10k': 10_000, 'build_scale/100k': 100_000}
SCALE_SEED = 964


def compile_copy(work, kova, source, *, env, release, extra=(), package='.'):
    """Build a copy of source in work (its `package` directory, with `extra` arguments); return the executables written
    there. A failed build raises with its log's end."""
    work.mkdir(parents=True, exist_ok=True)
    # Dev builds may rewrite sources. Start from independent copies of the same bytes.
    copy = work / 'input'
    shutil.copytree(source, copy)
    env = dict(env, LC_ALL='C', XDG_CACHE_HOME=str(work / 'cache'))
    argv = [kova, 'build', *(['--release'] if release else []), *build_output_flags(kova), *extra, copy / package]
    log = work / 'build.log'
    with log.open('wb') as out:
        code = sp.run(argv, cwd=work, env=env, stdout=out, stderr=out, timeout=180).returncode
    if code:
        raise ValueError(logged_failure(argv, code, log))
    return [path for path in work.iterdir() if path.is_file() and os.access(path, os.X_OK)]


def packages(out, rows, bench=inputs.BENCH, write=None):
    """(source, name, selected rows) per package with a selected row; scale packages are generated under out."""
    for source, name, keys in inputs.packages():
        if selected := [key for key in keys if key in rows]:
            yield bench / source.relative_to(inputs.BENCH), name, selected
    for row, lines in SCALE.items():
        if row in rows:
            source = out / 'inputs' / row
            (write or write_package)(source, lines, SCALE_SEED)
            yield source, row, [row]


def plan_actions(out, rows):
    """Runtime action, oracle and pinned hash seed per row; the seed launcher, if any row needs one."""
    frozen = set(inputs.oracle_rows())
    external = [key for key in rows if key in frozen and not key.endswith('-main')]
    # Hash-table rows must see the same hash seed, not merely the same keys.
    hashed = {'map-main', 'lru-main', 'set-main'} & set(rows)
    fixtures = [*external, *sorted(hashed)]
    manifest = inputs.open_frozen(out, fixtures, ()) if fixtures else None
    launcher = inputs.build_launcher(out)['exe'] if rows else None
    actions = {}
    for row in rows:
        if row in SCALE:
            action = {'kind': 'scale', 'argv': []}
        elif row in frozen and row.endswith('-main'):
            # The frozen Kova mains assert the checksum inside the program.
            action = {'kind': 'quiet', 'argv': [], 'graph': row}
        else:
            action = inputs.action(out, manifest, row)
        seed = {}
        if row in SCALE:
            seed = {'seed': SCALE_SEED.to_bytes(8, 'little').hex(), 'entropy': 'getrandom8'}
        elif manifest is not None and row in fixtures:
            graph = manifest['actions'][inputs.action_key(row)]['graph']
            if manifest['graphs'][graph]['clang']['hash_return_address'] is not None:
                seed = {'seed': manifest['hash_entropy']['bytes'], 'entropy': 'getrandom8'}
        actions[row] = {'action': action, 'seed': seed}
    return actions, launcher


def runtime_command(item, launcher, exe, log, **evidence):
    env = dict(os.environ, LC_ALL='C', **item['action'].get('env', {}))
    env.update(evidence)
    return inputs.launch(launcher, str(exe), item['action']['argv'], item['seed'], log, env)


def check_output(item, label, exe, log, stdout, score):
    """Return the scale score to match on later runs, or the work verified by the scoreboard oracle."""
    action = item['action']
    if action['kind'] == 'scale':
        if not re.fullmatch(rb'\d+\n', stdout) or score not in (None, stdout):
            raise ValueError(f'{exe}: scale score {stdout!r} differs from {score!r}')
        score = stdout
    else:
        score = inputs.oracle(action, label, stdout)
    inputs.verify_seed(item['seed'], log)
    return score


def run_pairs(name, item, launcher, pairs, labels):
    """Run item's executables in pairs, alternating which goes first; check each output; return per-pair usage."""
    action = item['action']
    samples = []
    score = None
    for pair in range(pairs):
        times = [None] * len(labels)
        for i in (range(len(labels)) if pair % 2 == 0 else reversed(range(len(labels)))):
            exe = Path(item['exes'][i])
            inputs.warm_fixture(action)
            log = exe.parent / (name.replace('/', '-') + f'-{pair}')
            evidence = log.with_suffix('.usage')
            cmd, env = runtime_command(item, launcher, exe, log, SCORE_USAGE_LOG=str(evidence))
            ran = sp.run(cmd, cwd=exe.parent, env=env, stdin=sp.DEVNULL, capture_output=True, timeout=180)
            if ran.returncode or ran.stderr:
                raise ValueError(f'{exe}: exit {ran.returncode}: {ran.stderr.decode(errors="replace")}')
            score = check_output(item, labels[i], exe, log, ran.stdout, score)
            _, user, sys_cpu, rss = map(int, evidence.read_text().split())
            if user + sys_cpu <= 0 or rss <= 0:
                raise ValueError(f'invalid resource usage in {evidence}')
            times[i] = {'cpu_us': user + sys_cpu, 'rss_kib': rss}
            if action.get('benchmark') == 'zoo_batch':
                times[i].update(variable_work=True, work=score)
        samples.append(times)
    return samples

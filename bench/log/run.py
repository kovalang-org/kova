"""Build, audit and measure the logging programs on Linux."""

import json
import os
from contextlib import contextmanager, redirect_stdout
from datetime import datetime
from pathlib import Path
import re
from shutil import which
import subprocess as sp
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
OUT = HERE.parent / 'out/log'
TOOLS = HERE.parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
from shared_host import SHARED_HOST  # noqa: E402
MEASURE = OUT / 'measure'
LANES = {
    'kova': OUT / 'log_kova',
    **{name: OUT / 'go' for name in ('phuslu', 'zerolog', 'zap', 'slog')},
    **{name: OUT / 'rust/release/log-peer' for name in ('tracing', 'microjson')},
    **{name: OUT / 'cpp' for name in ('spdlog', 'quill', 'async')},
}
WARM = {
    'pino': [OUT / 'bench.js'],
    'log4j': [which('java'), '-Dlog4j2.clock=SystemMillisClock', '-cp', f'{OUT}:{OUT}/*', 'Bench'],
    'nlog': [OUT / 'dotnet', OUT / 'nlog/bin/Bench/release/Bench.dll'],
    'python': [sys.executable, HERE / 'python_log.py'],
}
SINKS = ('null', 'tmpfs', 'pipe')
IDLE_READER = ['chrt', '-i', '0', 'cat']


def cases():
    # A version manager may fork Node. The process CPU clock must track Node itself.
    node = sp.check_output(['node', '-p', 'process.execPath'], text=True).strip()
    yield 'kova', 'guard', [LANES['kova'], 'kova', 'guard']
    yield 'write', 'raw', [MEASURE, 'write']
    for row in ('json', 'shared', 'text', 'skip', 'many'):
        for lane, exe in LANES.items():
            if lane == 'microjson' and row == 'text':
                continue
            yield lane, row, [exe, lane, row]
        if row in ('json', 'skip'):
            yield 'logrus', row, [OUT / 'go', 'logrus', row]
            for lane, cmd in WARM.items():
                if lane == 'pino':
                    cmd = [node, *cmd]
                yield lane, row, [*cmd, lane, row]


@contextmanager
def destination(sink, path, checking, reader_cmd=IDLE_READER):
    with open(path if sink == 'tmpfs' or (checking and sink == 'pipe') else os.devnull, 'wb') as f:
        if sink != 'pipe':
            yield f
        else:
            with sp.Popen(reader_cmd, stdin=sp.PIPE, stdout=f) as reader:
                yield reader.stdin
            if reader.returncode:
                raise RuntimeError('pipe reader failed')


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError('duplicate field')
    return result


def text(line):
    # Console encoders use key=value, except zap's JSON tail.
    prefix, brace, tail = line.partition('{')
    words = prefix.replace('time=', '').replace('level=', '').replace('msg=', '').split()
    stamp, level, *rest = words
    if rest[0] == '>':
        rest.pop(0)
    message, *fields = rest
    data = json.loads(brace + tail, object_pairs_hook=unique) if brace else unique(
        [item.split('=', 1) for item in fields])
    data.update(id=int(data['id']), ms=float(data['ms']), path=data['path'].strip('"'))
    return dict(time=stamp, level=level, message=message, **data)


def verify(path, lane, row, n, start, end):
    lines = path.read_text().splitlines(keepends=True)
    if len(lines) != n:
        raise ValueError(f'{len(lines)} records')
    if row == 'raw':
        return
    ids = []
    for line in lines:
        if not line.endswith('\n'):
            raise ValueError('partial record')
        data = text(line) if row == 'text' else json.loads(line, object_pairs_hook=unique)
        stamp = data.pop('timestamp' if lane in ('tracing', 'microjson') and row != 'text' else 'time')
        if not re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z', stamp):
            raise ValueError(stamp)
        if not start - .001 <= datetime.fromisoformat(stamp).timestamp() <= end:
            raise ValueError(f'clock outside run: {stamp}')
        fields = data.pop('fields', {})
        data = unique([*data.items(), *fields.items()])
        if 'msg' in data:
            data['message'] = data.pop('msg')
        if data.pop('level').lower() not in ('info', 'inf'):
            raise ValueError(line)
        i = data['id']
        ids.append(i)
        expected = dict(message='served', path='/items', id=i, ms=i + .25)
        if row == 'shared':
            shared = dict(service='api', shard=7)
            if lane in ('tracing', 'microjson'):
                expected['span'] = dict(name='request', **shared)
                if lane == 'microjson':
                    expected['spans'] = [expected['span']]
            else:
                expected.update(shared)
        if type(i) is not int or data != expected:
            raise ValueError(line)
    if row == 'many':
        ids.sort()
    if ids != list(range(len(lines))):
        raise ValueError('missing, repeated or disordered IDs')


def unhex(value):
    return bytes.fromhex(value.replace('\\x', ''))


def trace_writes(tmp, dest, lane, label):
    errors = polls = 0
    records = []
    # Keep syscall entry order across threads. A blocked call can resume
    # after another thread has entered (or finished) its own call.
    calls = []
    pending = {}
    for entry in (tmp / 'trace').read_text().splitlines():
        tid, stamp, line = entry.split(None, 2)
        if line.endswith('<unfinished ...>'):
            pending[tid] = len(calls)
            calls.append(line.removesuffix('<unfinished ...>'))
        elif line.startswith('<... '):
            calls[pending.pop(tid)] += line.split(' resumed>', 1)[1]
        else:
            calls.append(line)
    if pending:
        raise ValueError(f'{label}: incomplete trace')
    for line in calls:
        if line.startswith(('poll(', 'ppoll(')):
            polls += 1
            continue
        call = re.match(r'(?:pwritev2|writev?)\(\d+<([^>]+)>', line)
        if not call or unhex(call[1]) != dest:
            continue
        size = int(line.rsplit(' = ', 1)[1].split()[0])
        if size < 0:
            errors += 1
            continue
        data = b''.join(map(unhex, re.findall(r'"([^"]*)"', line)))[:size]
        if len(data) != size:
            raise ValueError(f'{label}: truncated syscall trace')
        if lane != 'async' and (data.count(b'\n') != 1 or not data.endswith(b'\n')):
            raise ValueError(f'{label}: not one complete line per write')
        records.append(data)
    return records, errors, polls


def audit(tmp):
    summary = OUT / 'syscalls.txt'
    with summary.open('w') as report:
        for lane, row, cmd in cases():
            for sink in SINKS:
                label = f'{lane} {row} {sink}'
                n = 256
                path = tmp / 'sample'
                start = time.time()
                # Follow the destination, not fd 2: Kova retries NOWAIT on a duplicate.
                with destination(sink, path, True) as fd:
                    dest = os.readlink(f'/proc/self/fd/{fd.fileno()}'.encode())
                    sp.run(['strace', '-f', '-ttt', '-qq', '-y', '-xx', '-s', '65536',
                            '-o', tmp / 'trace', '-e', 'trace=write,writev,pwritev2,poll,ppoll',
                            *cmd, str(n)], stderr=fd, check=True)
                end = time.time()
                records, errors, polls = trace_writes(tmp, dest, lane, label)
                writes = len(records)
                print(label, 'successful', writes, 'failed', errors, 'polls', polls, file=report)
                target = 0 if row in ('skip', 'guard') else n
                if lane == 'async' and target:
                    if not 0 < writes < target:
                        raise ValueError(f'{label}: expected buffered writes, got {writes}')
                elif writes != target:
                    raise ValueError(f'{label}: {writes} writes, expected {target}')
                if sink == 'null':
                    path.write_bytes(b''.join(records))
                try:
                    verify(path, lane, row, target, start, end)
                except (ValueError, KeyError, TypeError, IndexError) as error:
                    raise ValueError(f'{label}: {error}') from error
    print(f'Output and syscall checks passed: {summary}', flush=True)


def reading(tmp, lane, row, cmd, sink, reader):
    n = 10_000_000 if row in ('skip', 'guard') else 1024 if lane == 'quill' else 200_000
    if row == 'skip' and lane in ('python', 'logrus', 'log4j'):
        n = 1_000_000
    if lane in WARM:
        # Give the tiered JITs time to optimize even the very short skip loop.
        warm = 100_000
        if lane == 'log4j':
            warm = 5_000_000 if row == 'skip' else 1_000_000
        elif lane == 'nlog':
            warm = 100_000_000 if row == 'skip' else 3_000_000
        cmd = ['warm', *cmd, str(n), str(warm)]
    else:
        cmd = [*cmd, str(n)]
    with destination('pipe' if sink == 'pipe-normal' else sink, tmp / 'file', False, reader) as fd:
        result = sp.check_output([MEASURE, *cmd], stderr=fd)
    cpu, wall, rss, cycles, instructions, switches, *startup = map(int, result.split())
    if not cpu or not wall:
        raise ValueError(f'{lane} {row} {sink}: empty timing interval')
    print(lane, row, sink, n, cpu*1000/n, wall/n, rss, cycles/n, instructions/n, switches, *startup, flush=True)


def measure(tmp):
    cpus = sorted(os.sched_getaffinity(0))
    os.sched_setaffinity(0, {cpus[-1]})
    # Do not broaden the CPU set granted to this run. With one CPU, let the
    # writer fill the pipe rather than preempting it on every reader wakeup.
    reader = (['taskset', '-c', str(cpus[0]), 'cat'] if len(cpus) > 1
              else IDLE_READER)
    print('writer CPU:', cpus[-1], 'pipe reader:', *reader)
    print('load averages:', *os.getloadavg(), flush=True)
    print('lane row sink lines cpu wall KiB cycles instructions involuntary-switches [warmup-cpu-us warmup-wall-ns]')
    groups = {}
    for lane, row, cmd in cases():
        groups.setdefault(row, []).append((lane, cmd))
    for row, lanes in groups.items():
        for sink in SINKS:
            for repeat in range(3):
                for lane, cmd in lanes:
                    reading(tmp, lane, row, cmd, sink, reader)
                    if (repeat == 0 and sink == 'pipe' and row not in ('skip', 'guard')
                            and lane in ('kova', 'phuslu', 'spdlog')):
                        reading(tmp, lane, row, cmd, 'pipe-normal', ['cat'])
    print('load averages:', *os.getloadavg())


if __name__ == '__main__':
    os.environ['TZ'] = 'UTC'
    with tempfile.TemporaryDirectory(dir='/dev/shm') as directory:
        if sys.argv[1:] != ['measure']:
            build = [TOOLS / 'heavy.sh', 'build', '--'] if SHARED_HOST else []
            sp.run([*build, 'bash', HERE / 'build.sh'], check=True)
            audit(Path(directory))
            if SHARED_HOST:
                sp.run([TOOLS / 'heavy.sh', 'measure-quiet', '--', sys.executable, __file__, 'measure'],
                       check=True)
                sys.exit(0)
        results = OUT / 'results.txt'
        with results.open('w') as report, redirect_stdout(report):
            measure(Path(directory))
        print(results.read_text(), end='')

"""Count calls on the log file, including duplicates, not loader or startup I/O."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import time

log = Path('records').resolve()
trace = Path('trace')


def run(mode, out=None, error='EOPNOTSUPP'):
    # Force the first refusal even on filesystems that implement NOWAIT.
    inject = f'inject=pwritev2:error={error}'
    if mode != 'count':
        inject += ':when=1'
    with log.open('wb') as dest:
        subprocess.run(['strace', '-fqy', '-o', trace, '-e', inject, './log_file', mode],
                       stderr=dest, stdout=out, check=True, timeout=10)
    return log.read_bytes()


def check_records(data):
    first, *rest = map(json.loads, data.splitlines())
    assert first['message'] == 'first'
    assert [row['fields']['id'] for row in rest] == list(range(1, 1000))


# Allow one classification per monotonic second, including a boundary crossing.
start = int(time.monotonic())
check_records(run('count'))
seconds = int(time.monotonic()) - start + 1
calls = [line for line in trace.read_text().splitlines() if f'<{log}>' in line]
assert 1000 <= len(calls) <= 1000 + 5 * seconds, len(calls)

# dup2 must direct the next write to the new file at its own offset or EOF.
other = Path('other')
for mode in ('r+b', 'ab'):
    other.write_bytes(b'prefix')
    with other.open(mode) as out:
        out.seek(0)
        first = run('file', out)
    data = other.read_bytes()
    if mode == 'ab':
        assert data.startswith(b'prefix')
        data = data[6:]
    assert len(first.splitlines()) == 1
    check_records(first + data)

for error in ('ENOSYS', 'EPERM'):
    check_records(run('count', error=error))

# After the second expires, a full blocking pipe must not pin the writer.
read, write = os.pipe()
try:
    size = fcntl.fcntl(write, fcntl.F_GETPIPE_SZ)
    assert os.write(write, b'x' * size) == size
    assert json.loads(run('pipe', write))['message'] == 'first'
    assert 'pwritev2(2<pipe:' in trace.read_text()
finally:
    os.close(read)
    os.close(write)

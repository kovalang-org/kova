"""KOVA_INTERNAL_RUNNER for Android. One adb stream per launch, including its files and input."""

import base64
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tarfile

from windows_relay import taken


def result(out, err):
    # The footer is last, even when the program writes NULs. Never accept a prefix of a status.
    data, _, footer = err.rpartition(b'\0')
    match = re.fullmatch(rb'(\d+) (\d+) (\d+) (\d+) end', footer)
    if not match:
        raise RuntimeError(f'missing Android result: {err[-200:]!r}')
    status, stdout, stderr, panic = map(int, match.groups())
    if len(out) != stdout or len(data) != stderr + panic:
        raise RuntimeError('incomplete Android output')
    if status in (125, 126, 127, 137) or status > 255 or data.startswith(b'CANNOT LINK EXECUTABLE'):
        raise RuntimeError(f'Android launch failed or was killed ({status}): {data[:200]!r}')
    return status, data[:stderr], data[stderr:]


def main(folder, before, program, *args):
    before_env = json.loads(Path(before).read_text())
    run, note = taken(program, args, before_env)
    cwd = Path.cwd()
    # Runs of a case share their temporary files, not their executable or test data.
    host = os.environ['TMPDIR']
    tmp = folder + '/' + hashlib.sha256(host.encode()).hexdigest()[:16]
    work = f'{tmp}/run-{os.getpid()}'
    name = Path(program).name
    arguments = run['arguments']
    if note:
        arguments[2] = f'{work}/panic'
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode='w', format=tarfile.GNU_FORMAT) as tar:
        tar.add(program, 'bin/' + name)
        for path in Path().iterdir():
            if path.name != 'kova-out':
                tar.add(path, f'cwd/{cwd.name}/{path.name}')
        data = base64.b64decode(run['stdin'] or '')
        stdin = tarfile.TarInfo('stdin')
        stdin.size = len(data)
        tar.addfile(stdin, io.BytesIO(data))
    env = [f'{key}={value}' for key, value in run['environment'].items()]
    pwd = os.environ.get('PWD', '')
    links = ''
    if pwd.startswith(host + '/') and Path(pwd).is_symlink() and Path(pwd).resolve() == cwd:
        links = f'ln -sf "$PWD" {shlex.quote(pwd.replace(host, tmp))} || exit 125'
    if pwd != before_env.get('PWD'):
        env.append(f'PWD={pwd.replace(host, tmp)}')
    command = shlex.join(['env', *env, f'TMPDIR={tmp}', name, *arguments]).replace('$TMPDIR', tmp)
    redirects = json.loads(os.environ.get('KOVA_INTERNAL_REDIRECTS', '{}'))
    source = redirects.get('input_file')
    redirect = shlex.quote(f'{tmp}/{source}') if source else '../../stdin'
    pipe = f' | head -n {int(redirects["head"])}' if 'head' in redirects else ''
    # Search by name for argv[0]. Keep shell diagnostics (notably "Aborted") off the program's
    # stderr. Android's mksh reports the producer's status even when head closes the pipe.
    script = f'''mkdir -p {work}/cwd && cd {work} && tar xf - && cd cwd/{shlex.quote(cwd.name)} || exit 125
{links}
{{ PATH={work}/bin:$PATH timeout -s KILL 60 {command} <{redirect} 2>../../err{pipe} >../../out; status=${{PIPESTATUS[0]}}; }} 2>/dev/null
cd ../.. || exit 125
touch panic && sizes=$(stat -c %s out err panic) || exit 125
cat out && cat err panic >&2 || exit 125
cd / && rm -rf {work} && printf '\\0%s %s %s %s end' "$status" $sizes >&2'''
    # A failed transport must fail the lane even for a case with a known failure.
    ran = subprocess.run(['adb', 'shell', '-T', script], input=archive.getvalue(), capture_output=True,
                         env=before_env, timeout=90, check=True)
    status, err, panic = result(ran.stdout, ran.stderr)
    if note and panic:
        Path(note).write_bytes(panic)
    for stream, text in [(sys.stdout, ran.stdout), (sys.stderr, err)]:
        stream.buffer.write(text.replace(tmp.encode(), host.encode()))
        stream.buffer.flush()
    # Concurrent tests append a byte each, only after delivery. Silence is not proof of exit 0.
    with (Path(host).parent / 'device-exits').open('ab') as exits:
        exits.write(bytes([status]))
    return status


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:]))

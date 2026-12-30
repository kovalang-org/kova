"""Pass the case runner's own descriptors to a simulator process, not through simctl."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile


def result(receipt, code, output):
    if (receipt == b'startdone' and 0 <= code < 125 and not output or
            receipt == b'start' and code == 134 and output == b'Child process terminated with signal 6: Abort trap\n'):
        return code
    raise RuntimeError(f'incomplete simulator launch: {receipt!r}, status {code}, {output[:500]!r}')


def main(device, before, program, *args):
    env = json.loads(Path(before).read_text())
    changes = {k: v for k, v in os.environ.items() if env.get(k) != v}
    with tempfile.TemporaryDirectory(dir='/tmp') as tmp, socket.socket(socket.AF_UNIX) as server:
        path = tmp + '/stdio'
        server.bind(path)
        server.listen(1)
        server.settimeout(15)
        changes.update(KOVA_SOCKET=path, KOVA_CWD=os.getcwd(),
                       DYLD_INSERT_LIBRARIES=str(Path(before).with_name('stdio.dylib')))
        env.update({'SIMCTL_CHILD_' + k: v for k, v in changes.items()})
        with subprocess.Popen(['xcrun', 'simctl', 'spawn', device, os.path.abspath(program), *args],
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env) as child:
            try:
                with server.accept()[0] as conn:
                    socket.send_fds(conn, [b'!'], [0, 1, 2])
                    output, _ = child.communicate(timeout=90)
                    conn.settimeout(2)
                    receipt = conn.makefile('rb').read(10)
            except BaseException:
                child.kill()
                raise
            code = result(receipt, child.returncode, output)
    with (Path(os.environ['TMPDIR']).parent / 'device-exits').open('ab') as exits:
        exits.write(bytes([code]))
    return code


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:]))

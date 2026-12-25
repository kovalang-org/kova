#!/usr/bin/env python3
"""Files from the network pinned by their SHA-256: the one download the tools, suites and hosted jobs share.

    python3 tools/pinned.py <<<"SHA256 URL PATH"     # a file a line, each left at its PATH

A file already at PATH with that SHA-256 is kept, without the network. Else curl downloads it, trying again after a
refused or broken connection or a passing error such as 503, with a wait that doubles from 1 s. Another error answer,
such as 404, or a file of another SHA-256 fails at once; a wrong file is never put at PATH.
"""

import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

RETRIES = 5  # after the first try: 31 s of waits
# -q: whatever the user's ~/.curlrc says. A try that can't connect in 30 s, gets nothing for 60 s or isn't done in ten
# minutes has failed, and none starts later than five minutes after the first, whatever a server's `Retry-After` asks.
# No `-f`: with it, --retry-all-errors would try a 404 again too. The status is checked here instead.
CURL = ['curl', '-q', '-sSL', '--connect-timeout', '30', '--speed-limit', '1', '--speed-time', '60', '--max-time', '600',
        '--retry-all-errors', '--retry-max-time', '300', '-w', '%{http_code}']


class Failed(OSError):
    """The file could not be downloaded, or was not the pinned one."""


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def fetch(url, sha256, path, *, retries=None):
    """`path`, holding the file at `url` whose SHA-256 is `sha256`. Its folder is made; one of another run that
    fetches the same file at once never sees a part of it."""
    path = Path(path)
    if path.is_file() and digest(path) == sha256:
        return path
    print(f'fetch {url}', file=sys.stderr, flush=True)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as scratch:
        got = Path(scratch) / 'file'
        tries = ['--retry', str(RETRIES if retries is None else retries)]
        ran = subprocess.run([*CURL, *tries, '-o', got, url], stdout=subprocess.PIPE, text=True)
        if ran.returncode or int(ran.stdout) >= 400:  # 000 for a file:// URL
            raise Failed(f'{url} did not download (curl: {ran.returncode}, HTTP status {ran.stdout})')
        if (found := digest(got)) != sha256:
            raise Failed(f'{url}: SHA-256 is {found}, not the pinned {sha256}')
        got.replace(path)
    return path


def main():
    try:
        for line in sys.stdin:
            if line.strip():
                sha256, url, path = line.rstrip('\n').split(maxsplit=2)
                fetch(url, sha256, path)
    except Failed as error:
        print(f'pinned.py: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())

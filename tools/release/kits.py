"""Cross archives travel with their commit; their SHA-256 travels separately."""
from contextlib import contextmanager
import hashlib
import io
from pathlib import Path
import tarfile
import tempfile

import build_runtime

INSTALL = {'libkova-std.a', *(f'libkova-runtime-{mode}-threads-library.a' for mode in build_runtime.MODES)}


def check_mobile(root, targets, platform):
    for target in targets:
        directory = root / target
        if not directory.is_dir() or {p.name for p in directory.iterdir()} != INSTALL:
            raise ValueError(f'unexpected {platform} archives: {directory}')
        for name in INSTALL:
            with (directory / name).open('rb') as archive:
                if archive.read(8) != b'!<arch>\n' or not archive.read(1):
                    raise ValueError(f'invalid {platform} archive: {directory / name}')


def pack(root, commit, output):
    with tarfile.open(output, 'x:gz') as tar:
        tar.add(root, arcname=commit)
    print(build_runtime.digest(output))


@contextmanager
def unpack(dest, commit, archive, expected, platform):
    # Unpack the bytes we checked, not a second read of the transfer path.
    data = archive.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f'wrong {platform} kit SHA-256')
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        with tarfile.open(fileobj=io.BytesIO(data)) as tar:
            for member in tar:
                if member.name.split('/', 1)[0] != commit:
                    raise ValueError(f'wrong {platform} kit commit')
                if not (member.isdir() or member.isfile()):
                    raise ValueError(f'unexpected {platform} kit member: {member.name}')
            tar.extractall(tmp, filter='data')
        yield Path(tmp) / commit

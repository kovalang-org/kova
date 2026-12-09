#!/usr/bin/env python3
"""Probe the installed Linux helper's rejection and exit-status protocol."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import tempfile

kova = Path(sys.argv[1]).resolve()
flag = '--internal-native-helper'
seal = fcntl.F_SEAL_SEAL | fcntl.F_SEAL_SHRINK
report_seals = seal | fcntl.F_SEAL_GROW
image_seals = report_seals | fcntl.F_SEAL_WRITE


def check_invalid(payload, *, size=None, seals=image_seals):
    image = os.memfd_create('probe-image', os.MFD_ALLOW_SEALING)
    report = os.memfd_create('probe-status', os.MFD_ALLOW_SEALING)
    try:
        os.write(image, payload)
        if size is not None:
            os.ftruncate(image, size)
        fcntl.fcntl(image, fcntl.F_ADD_SEALS, seals)
        os.ftruncate(report, 1)
        fcntl.fcntl(report, fcntl.F_ADD_SEALS, report_seals)
        fds = ('0', str(image), str(report))
        result = subprocess.run([kova, flag, *fds], pass_fds=(image, report), timeout=5)
        assert result.returncode == 125 and os.pread(report, 1, 0) == b'\x00'
        result = subprocess.run(['kova:exec-helper', flag, *fds], executable=kova,
                                pass_fds=(image, report), timeout=5)
        assert result.returncode == 125 and os.pread(report, 1, 0) == b'\x02'
    finally:
        os.close(image)
        os.close(report)


check_invalid(b'not a request')
wire_magic = b'KOVALA\x0a\x00'
check_invalid(wire_magic, size=64 * 1024 * 1024 + 1)
check_invalid(wire_magic)
check_invalid(wire_magic, seals=0)
check_invalid(wire_magic + bytes([0, 2]))  # non-boolean checked-heap byte

with tempfile.TemporaryDirectory(prefix='helper-protocol-') as tmp:
    source = Path(tmp) / 'main.kova'
    env = dict(os.environ, CC='/dev/null', TMPDIR='/dev/null', XDG_CACHE_HOME='/dev/null')
    for status in (0, 42, 125, 255):
        source.write_text(f'fn main() u8 {{\n    return {status}\n}}\n')
        result = subprocess.run([kova, 'run', source], env=env,
                                capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (status, b'', b''), result

print('helper protocol: malformed requests refused; exits 0, 42, 125, 255 preserved')

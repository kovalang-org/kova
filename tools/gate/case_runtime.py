"""Runtime choices for the test and run passes."""

from pathlib import Path
import sys

from case_files import HOST
from case_program import plain

HEAP = '--internal-checked-heap'
SANITIZE = '--sanitize'


def lacks_full(kind, args):
    """Whether the action writes to /dev/full, which macOS lacks."""
    return (sys.platform == 'darwin' and kind == 'run' and [plain(word) for word in args[-2:]] == ['>', '/dev/full']
            and not Path('/dev/full').exists())


def leaves(mode, kind, flags, args=()):
    """Only the heap census repeats actions that explicitly choose its runtime."""
    if lacks_full(kind, args):
        return True
    if mode == 'ordinary':
        return False
    if kind in ('build', 'check'):
        return True
    if HEAP in flags:
        return mode != 'checked-heap'
    return any(flag.startswith(SANITIZE) for flag in flags)


def injected(mode, flags):
    if mode == 'checked-heap' and HEAP not in flags:
        return [HEAP]
    if mode == 'sanitized-runtime':
        # A foreign or invalid target still runs, with its ordinary diagnostics.
        if not any(f.startswith('--target=') and f != '--target=' + HOST for f in flags):
            return [SANITIZE]
    return []

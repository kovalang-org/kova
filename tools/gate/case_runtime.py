"""Runtime choices for the Linux x86-64 test and run passes."""

from case_files import HOST

HEAP = '--internal-checked-heap'
SANITIZE = '--sanitize'


def leaves(mode, kind, flags):
    """Only the heap census repeats actions that explicitly choose its runtime."""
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

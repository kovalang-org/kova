"""Branch samples of the compiler's own code, by address.

`perf record -j any,u` notes the last 16 branches that a processor took each time it has run a number of cycles. Code
between the target of one and the source of the next ran in a line, so a sample is about a hundred instructions of
the path, not one address. It needs no other build of the compiler and slows it by a few percent.
"""
import collections
import re
import subprocess

# No faster than the kernel lets a processor be sampled (perf_event_max_sample_rate goes down to 20,000 a second).
# Odd, so that no loop runs in step with it.
PERIOD = 300_007
BRANCH = re.compile(r'0x([0-9a-f]+)/0x([0-9a-f]+)/')
# With its addresses not random (setarch -R), the kernel maps a position-independent executable here.
BASE = 0x555555554000


def record(data, period):
    """The command that a run is wrapped in, to leave its samples in DATA."""
    return ['perf', 'record', '-q', '-B', '-N', '-e', 'cycles:u', '-j', 'any,u', '-c', str(period), '-o', str(data), '--']


def why_not():
    """Why this machine can't record branches, or None."""
    done = subprocess.run([*record('/dev/null', PERIOD), 'true'], capture_output=True, text=True)
    return None if done.returncode == 0 else (
        done.stderr.strip() + '\nBranch samples need Linux on a processor that records branches (Intel; AMD from Zen 4) '
        'and /proc/sys/kernel/perf_event_paranoid at 2 or less; most virtual machines have none.')


class Samples:
    """How often each line of code ran, (first address, last branch's address), and each branch, (from, to)."""

    def __init__(self):
        self.count, self.lines, self.branches = 0, collections.Counter(), collections.Counter()

    def read(self, data, size, comm='kova'):
        """Adds DATA's samples of the threads that run the compiler, whose code ends at address SIZE."""
        out = subprocess.run(['perf', 'script', '-i', data, '-F', 'comm,brstack'], check=True, capture_output=True,
                             text=True).stdout
        for text in out.splitlines():
            if not text.lstrip().startswith(comm):
                continue
            taken = [(int(a, 16) - BASE, int(b, 16) - BASE) for a, b in BRANCH.findall(text)]
            if not any(0 <= a < size for a, _ in taken):
                continue
            self.count += 1
            self.branches.update((a, b) for a, b in taken if 0 <= a < size and 0 <= b < size)
            # The newest is first.
            self.lines.update((start, end) for (end, _), (_, start) in zip(taken, taken[1:]) if 0 <= start <= end < size)

    def scaled(self, total):
        """The same as weights that a total of TOTAL samples would have."""
        by = total / self.count
        return {k: n * by for k, n in self.lines.items()}, {k: n * by for k, n in self.branches.items()}

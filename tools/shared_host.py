"""Whether this machine is a shared development host, whose heavy commands queue through tools/heavy.sh.

Every other machine (a CI runner, a Mac, anyone's Linux) is plain, the default: the tools run their commands
directly, on Linux each in a delegated cgroup scope where the case runner needs one for its per-case limits. A
shared host opts in with a file only it has, MARKER (`~/.config/kova/shared-host`, empty or a note): a file in
the user's home rather than an environment variable, so that login shells and scrubbed environments (`env -i`,
where Python finds the home in the password database) agree. Its commands then take heavy.sh's tokens: its CPU
split, capped slice and timing core are made for a host many callers share at once.
"""

from pathlib import Path

MARKER = Path.home() / '.config/kova/shared-host'
SHARED_HOST = MARKER.is_file()
# heavy.sh's timing core, kept free of its other work.
TIMING_CPU = 5
# Why a shared host's timing mode refuses another machine: its numbers come from heavy.sh's timing core. bench/bench.py's
# --smoke and --headline run on any x86-64 Linux machine; its other timed modes, bench/baseline_pair.py and
# bench/core_llvm.py only here.
TIMING_ONLY = (f"this mode times on a shared host's timing core (tools/heavy.sh measure, CPU {TIMING_CPU}), and this "
               f'machine is none: {MARKER} is missing (tools/shared_host.py)')

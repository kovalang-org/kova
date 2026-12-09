"""kova compiles on a stack of its own under a small inherited stack limit, and the
programs and tests it starts keep the limit it inherited."""
import os
from pathlib import Path
import resource
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import test_report  # noqa: E402

kova, work = map(Path, sys.argv[1:])
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_TEST_FRESH='1')
_, hard = resource.getrlimit(resource.RLIMIT_STACK)
small, large = 256 << 10, 8 << 20


def start(*args, stack=small, space=None):
    def limit():
        resource.setrlimit(resource.RLIMIT_STACK, (stack, hard))
        if space is not None:
            resource.setrlimit(resource.RLIMIT_AS, (space, resource.getrlimit(resource.RLIMIT_AS)[1]))

    return subprocess.run([kova, *args], cwd=work, capture_output=True, env=env, text=True,
                          timeout=120, preexec_fn=limit)


def run(*args, stack=small, status=0):
    result = start(*args, stack=stack)
    # A compiler that overflows its stack dies by SIGSEGV (status -11 here).
    assert result.returncode == status, (args, stack, result)
    return result


def verdicts(result, **tests):
    report = test_report(result.stdout)
    assert report is not None, result
    assert {row.name: row.status for row in report[1]} == tests, result


recurse = '''fn recurse(n: u32) u32 {
    if n == 0 {
        return 0
    }
    return 1 + recurse(n - 1)
}
'''
# 70 000 frames of `recurse`, 80 bytes each on x86-64 and 48 on arm64, overflow 256 KiB and 2 MiB, not 8 MiB.
for d in ('program', 'tests'):
    (work / d).mkdir()
(work / 'program/deep.kova').write_text(recurse + '''
fn main() {
    if recurse(70_000) != 70_000 {
        panic("wrong result")
    }
}
''')
(work / 'tests/deep.test.kova').write_text(recurse + '''
test "shallow" {
    if recurse(100) != 100 {
        panic("wrong result")
    }
}

test "deep" panics "stack overflow" {
    if recurse(70_000) != 70_000 {
        panic("wrong result")
    }
}
''')

# The compiler: each phase, in both modes, under the small limit.
run('check', 'program/deep.kova')
run('build', 'program/deep.kova')
run('build', '--release', 'program/deep.kova')
# How deep a release image recurses is the optimiser's: only the compiler is checked here.
verdicts(run('test', '--release', '--name=shallow', 'tests/deep.test.kova'), shallow='pass')

# A dev test child keeps the inherited limit: the deep test overflows at 256 KiB and 2 MiB.
for stack in (small, 2 << 20):
    verdicts(run('test', 'tests/deep.test.kova', stack=stack), shallow='pass', deep='pass')
if hard == resource.RLIM_INFINITY or hard >= large:
    verdicts(run('test', 'tests/deep.test.kova', stack=large, status=1), shallow='pass', deep='FAIL')

# An address-space limit with no room for a stack of its own: the command runs on the one
# it has, as it did before it had one, rather than stopping at the start.
spaces = [space << 20 for space in range(32, 513, 16)]
results = [start('version', stack=large, space=space) for space in spaces]
assert not [r for r in results if 'could not start a thread' in r.stderr], results
assert results[-1].returncode == 0, results[-1]

# So does a program `kova run` starts; its panic aborts it.

overflow = run('run', 'program/deep.kova', status=134)
assert 'stack overflow' in overflow.stderr, overflow
if hard == resource.RLIM_INFINITY or hard >= large:
    run('run', 'program/deep.kova', stack=large)

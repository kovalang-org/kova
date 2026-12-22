"""`kova run` and `kova test` load pure Kova in memory. The process that runs the code is `kova`'s helper, not a
written file, and has the descriptors a written program has: the standard streams and those `kova` was started with.
Nothing is left in the temporary directory."""
import os
from pathlib import Path
import subprocess
import sys

kova, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2])
tmp = work / 'tmp'
tmp.mkdir()
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), TMPDIR=str(tmp))
env.pop('KOVA_TEST_FRESH', None)
(work / 'open.kova').write_text('''import std
import std::fs
import std::stdout

fn main(io: std::Io) !std::IoError {
    var names = List<String>.new()
    for entry in (try fs::readdir("/dev/fd", io)) ?? List<fs::DirEntry>.new() {
        names->push(entry.name.clone())
    }
    names->sort()
    try stdout::print("${names}\\n", io)
}
''')


def run(*args, **options):
    return subprocess.run(args, cwd=work, env=env, capture_output=True, text=True, timeout=120, **options)


subprocess.run([kova, 'build', '--out-dir=out', 'open.kova'], cwd=work, env=env, check=True, capture_output=True)
passed = os.open(work / 'passed', os.O_RDWR | os.O_CREAT)
kept = os.dup2(passed, 77, inheritable=True)
written = run(work / 'out/open', pass_fds=[kept])
assert written.returncode == 0 and '77' in written.stdout, written
loaded = run(kova, 'run', 'open.kova', pass_fds=[kept])
assert (loaded.returncode, loaded.stdout) == (0, written.stdout), (written, loaded)

# A program waiting for its input's end runs in `kova`'s one child, the helper.
(work / 'wait.kova').write_text('''import std
import std::fs
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("ready\\n", io)
    var input = fs::FileReader.stdin(io)
    let rest: String = try input->read_all(1024, io)
    try stdout::print(rest, io)
}
''')
with subprocess.Popen([kova, 'run', 'wait.kova'], cwd=work, env=env, text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE) as p:
    assert p.stdout.readline() == 'ready\n'
    rows = subprocess.run(['ps', '-A', '-o', 'ppid=,args='], capture_output=True, text=True, check=True).stdout
    children = [row.split(None, 1)[1] for row in rows.splitlines() if row.split(None, 1)[0] == str(p.pid)]
    assert len(children) == 1 and children[0].startswith('kova:exec-helper '), children
    out, _ = p.communicate('done')
    assert (p.returncode, out) == (0, 'done'), (p.returncode, out)

count = written.stdout.count(',')  # of the names listed all but 77, which no test is given
# Tests of one run start at once, each with two pipes of its own: none may hold another's.
(work / 'each.test.kova').write_text('''import std
import std::fs
''' + ''.join(f'''
test "descriptors {i}" (io: std::Io) {{
    let open: List<fs::DirEntry> = (try fs::readdir("/dev/fd", io)) ?? List<fs::DirEntry>.new()
    if open.len() > {count} {{
        panic("${{open.len()}} descriptors open")
    }}
}}
''' for i in range(16)))
# Forked from one helper; then, under the checking heap, each in a helper of its own.
for args in ((), ('--internal-checked-heap',)):
    tests = run(kova, 'test', *args, 'each.test.kova')
    assert tests.returncode == 0 and '16 tests: 16 passed' in tests.stdout, (args, tests)
assert not list(tmp.iterdir()), list(tmp.iterdir())
print('launch in memory: helper process, descriptors of a written program, no file left')

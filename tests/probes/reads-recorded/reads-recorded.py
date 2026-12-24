"""Checks programs one after another in one process. Each is compared with what was recorded of the one before.
The compiler stops where a unit read a type that no answer told it of (src/checker/untold_types.kova)."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.path[:0] = [str(Path(__file__).resolve().parents[3] / 'tools' / 'incremental')]
import reuse  # noqa: E402

LEFT_OUT = 0.01  # the most of a program's bodies and instances that may not be stored


# The functions of a module are looked up in one table for all its files, made for the first one checked. When that
# file goes, what the others didn't find must still be asked again.
MANIFEST = {'kova.toml': 'name = "calls"\nversion = "0.1.0"\n'}
CALLS = MANIFEST | {'src/b.test.kova': """import std::testing

fn same(x: i64) i64 {
    return x
}

fn apply(f: fn(i64) i64) i64 {
    return f(1)
}

test "apply" {
    testing::expect(apply(same) == 1)
}
"""}
NAMES = reuse.Program('names', CALLS | {'src/a.test.kova': 'fn one() i64 {\n    return 1\n}\n'}, [
    reuse.Edit('the first file goes and a function of a parameter\'s name comes',
               CALLS | {'src/c.test.kova': 'fn f(x: i64) i64 {\n    return x\n}\n'})])

# `wrong` has an error that nothing reaches, so the check passes, but no other body is asked for the types it lacks.
# Once `wrong` is mended, `size` gets one written into its file.
LACKING = MANIFEST | {'src/a/a.kova': """pub fn plain() List<i64> {
    return List<i64>.new()
}

pub fn wrong() i64 {
    return ""
}
""", 'src/b/b.kova': """import calls::a

pub fn size() usize {
    let x = a::plain()
    return x.len()
}
"""}

# The only error is the size of a type that a body makes, found after the bodies.
HUGE = MANIFEST | {'src/a/a.kova': 'pub struct Item {\n    pub bytes: [1048576]u64,\n}\n', 'src/b/b.test.kova': """import calls::a

test "huge" {
    let items = List<[1099511627776]a::Item>.new()
    if items.len() != 0 {
        panic("not empty")
    }
}
"""}

# A body whose closing brace is missing ends past the end of its file.
UNCLOSED = MANIFEST | {'src/a.test.kova': 'test "unclosed" {\n    let x: i64 = 1\n    if x == 1 {\n    }'}


def reports(kova, folder, programs, permits=None):
    """What a check says of each program: whether it has an error, the report's lines, and whether instances have no end."""
    folders = []
    for i, program in enumerate(programs):
        root = folder / str(i)
        root.mkdir(parents=True)
        reuse.put(root, program.files)
        folders.append(str(root / program.cwd))
    env = os.environ | {'KOVA_INTERNAL_REUSE_REPORT': '1', 'KOVA_INTERNAL_RECORD_READS': '1', 'KOVA_INTERNAL_RECORD_TYPES': '1',
                        'XDG_CACHE_HOME': str(folder / 'cache')}
    ran = subprocess.run([kova, 'check', '--internal-check-batch', *folders], input=permits or '\n' * len(folders), env=env,
                         capture_output=True, text=True, timeout=600)
    results = [json.loads(line) for line in ran.stdout.splitlines()]
    # One that nothing reaches is shown as a warning, and nothing is recorded behind it either.
    codes = [int(result['status'] != 0 or 'so this error is a warning' in result['output']) for result in results]
    parts = iter([part.splitlines()[1:] for part in ('\n' + ran.stderr).split('\nreuse: program ')[1:]])
    said = []
    for result in results:
        # A check that writes a type into the source checks again, and reports both.
        if re.search('^typed  ', result['output'], re.M):
            next(parts)
        said.append(next(parts))
    assert ran.returncode == 0 and len(codes) == len(folders) and not list(parts), (ran.returncode, ran.stdout, ran.stderr)
    return [(code, [line.removeprefix('reuse: ') for line in lines], 'endless-instance' in result['codes'])
            for code, lines, result in zip(codes, said, results)]


def one(lines, pattern):
    found = [match for line in lines if (match := re.fullmatch(pattern, line))]
    assert len(found) == 1, (pattern, lines)
    return found[0]


def record(report):
    return one(report[1], 'record (.*)')[1]


def main(kova):
    programs = [program for program in reuse.written(kova) if program.edits] + [NAMES]
    with tempfile.TemporaryDirectory() as top:
        top = Path(top)
        kit, other = programs[0], programs[1]
        first, again, _, last = reports(kova, top / 'same', [kit, kit, other, kit])
        # A check for macOS in between. The library's own source is read there, which its installed form leaves out of a
        # record, so the records differ, but no answer does.
        for report in reports(kova, top / 'targets', [kit, kit, kit], '\nm\n')[1:]:
            assert one(report[1], r'(\d+) of \d+ stale')[1] == '0', report
        assert record(first) == record(again) == record(last), 'one program has two records'
        assert one(again[1], r'(\d+) of \d+ stale')[1] == '0', again
        units = int(one(first[1], r'(\d+) units .*')[1])
        lost = sum(int(m[1]) + int(m[2]) for line in first[1]
                   if (m := re.match(r'(\d+) left out, and (\d+) that need them', line)))
        assert lost <= LEFT_OUT * units, first
        for name, code, files in (('lacking', 1, LACKING), ('huge', 1, HUGE), ('unclosed', 1, UNCLOSED)):
            twice = reports(kova, top / name, [reuse.Program(name, files, [])] * 2)
            assert [report[0] for report in twice] == [code] * 2, (name, twice)
            assert not [line for line in twice[1][1] if line.endswith(' stale')], (name, 'was recorded', twice)
        compared = 0
        pairs = [[each for edit in program.edits for each in (program, edit)] for program in programs]
        with ThreadPoolExecutor(4) as pool:
            reported = list(pool.map(lambda i: reports(kova, top / str(i), pairs[i]), range(len(programs))))
        for program, said in zip(programs, reported):
            for edit, (before, first, _), (code, lines, endless) in zip(program.edits, said[::2], said[1::2]):
                stale = [m for line in lines if (m := re.fullmatch(r'(\d+) of (\d+) stale', line))]
                # With errors in the declarations, or if nothing was recorded before, every body is checked.
                none = any(line.startswith('0 units ') for line in first)
                assert stale or code or before or none, (program.name, edit.name, first, lines)
                # Such an error stops the walk, so what comes after it isn't recorded. `kova check` then checks every
                # body again; the lane of tools/incremental/reuse.py compares that with a clean check.
                wrong = [line for line in lines if line.startswith('differs: ') and not endless]
                assert not wrong, (program.name, edit.name, wrong)
                compared += bool(stale) and int(stale[0][1]) < int(stale[0][2])
        assert compared >= 20, f'only {compared} edits kept a result'


main(sys.argv[1])

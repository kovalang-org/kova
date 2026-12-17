#!/usr/bin/env python3
"""Write the rows the hosted load receipt runs, and build the preloaded library that redirects a helper's start.

  generate.py OUT

On Linux, `OUT/redirect.so` is `redirect.c` built with the host's C compiler. Each row is a directory `OUT/rows/<row>/` (run in
name order) holding `args`, the `kova` command line a line each, and the sources it runs in `zig/work` and `port/work`,
one copy for each helper, as a development build rewrites a source it types. Besides, where they apply:

- `edit`: `unresolved BASE` or `mapping BASE`, a control: the request BASE's row sent, changed so that a name it imports
  binds nowhere, or so that its mapping is too large to make, is sent in place of the row's own;
- `mask`: `frames`, the count of a repeated frame in a stack overflow's trace is not compared: it is how many frames
  fit below the helper's own, and the helpers' frames above the entry differ;
- `skip`: why the row is counted and not run.
"""

import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent

STATUS = '''import std
import std::stdout
import std::stderr

fn main(args: []String, io: std::Io) u8!std::IoError {
    try stdout::print("hello from ${args.len()} args\\n", io)
    for a in args[1..] {
        try stdout::print("[${a}]\\n", io)
    }
    stderr::print("to stderr\\n", io)
    return 3
}
'''

VOID = '''import std
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("no status\\n", io)
}
'''

PANIC = '''fn main() {
    let xs: List<u8> = List<u8>.new()
    let i: usize = 3
    if xs[i] == 0 {
        panic("never")
    }
}
'''

# A map reads the hash seed: the runtime's start sets it.
HASHING = '''import std
import std::stdout

fn main(io: std::Io) !std::IoError {
    var m = Map<String, u32>.new()
    m->put("a", 1)
    m->put("b", 2)
    try stdout::print("${m.get("a") ?? 0} ${m.len()}\\n", io)
}
'''

# A function of std's C, in its own shared library.
STD_C = '''import std
import std::stdout
import std::checksum

fn main(io: std::Io) !std::IoError {
    try stdout::print("${checksum::crc32("hello")}\\n", io)
}
'''

DEEP = '''fn down(n: u64) u64 {
    if n == 0 {
        return 0
    }
    return down(n - 1) + 1
}

fn main() u8 {
    return u8.wrap(down(100000000))
}
'''

# A pass, a failure, a simulated world, real I/O in the module's directory, a map.
TESTS = '''import std
import std::fs
import std::stdout
import std::testing

test "passes" {
    let a: u32 = 1 + 1
    testing::expect(a == 2)
}

test "fails" {
    let a: u32 = 1 + 1
    testing::expect(a == 3)
}

test "simulated" (sim: testing::World) {
    let io: std::Io = sim.io()
    testing::expect(fs::mkdir("made", io).error == null)
    testing::expect(sim.stdout() == "")
}

test "real" (io: std::Io) {
    let here: String!std::IoError = fs::cwd(io)
    testing::expect(here.error == null)
    if stdout::print("real\\n", io).error != null {}
}

test "hashes" {
    var m = Map<u64, u64>.new()
    m->put(1, 2)
    testing::expect(m.len() == 1)
}
'''

SERVER_SKIP = ("a forked run's test server isn't ported: the port's helper refuses its request, and the launcher "
               "starts each test's own helper, so the placement receipts differ by design\n")

ROWS = {
    '01-program-status': ({'main.kova': STATUS}, ['run', 'main.kova', '--', 'a', 'b c', '']),
    '02-program-void': ({'main.kova': VOID}, ['run', 'main.kova']),
    '03-program-panic': ({'main.kova': PANIC}, ['run', 'main.kova']),
    '04-program-hash-seed': ({'main.kova': HASHING}, ['run', 'main.kova']),
    '05-program-std-c': ({'main.kova': STD_C}, ['run', 'main.kova']),
    '06-program-stack-overflow': ({'main.kova': DEEP}, ['run', 'main.kova'], {'mask': 'frames\n'}),
    '07-program-release': ({'main.kova': STATUS}, ['run', '--release', 'main.kova', '--', 'x']),
    '08-program-checked-heap': ({'main.kova': STATUS}, ['run', '--internal-checked-heap', 'main.kova']),
    '09-tests-helpers': ({'t.test.kova': TESTS}, ['test', '--internal-test-timeout=30', 't.test.kova']),
    '10-tests-release': ({'t.test.kova': TESTS}, ['test', '--release', '--internal-test-timeout=30', 't.test.kova']),
    '11-tests-checked-heap': ({'t.test.kova': TESTS},
                              ['test', '--internal-checked-heap', '--internal-test-timeout=30', 't.test.kova']),
    '12-tests-server': ({'t.test.kova': TESTS}, ['test', 't.test.kova'], {'skip': SERVER_SKIP}),
    '20-control-unresolved': ({'main.kova': STATUS}, ['run', 'main.kova', '--', 'a', 'b c', ''],
                              {'edit': 'unresolved 01-program-status\n'}),
    '21-control-mapping': ({'main.kova': STATUS}, ['run', 'main.kova', '--', 'a', 'b c', ''],
                           {'edit': 'mapping 01-program-status\n'}),
}


def main():
    out = Path(sys.argv[1])
    out.mkdir(parents=True)
    linux = sys.platform == 'linux'
    if linux:
        cc = os.environ.get('CC', 'cc').split()[0]
        subprocess.run([cc, '-shared', '-fPIC', '-O2', '-o', out / 'redirect.so', HERE / 'redirect.c', '-ldl'], check=True)
    for name, row in ROWS.items():
        sources, args, extra = (*row, {})[:3]
        at = out / 'rows' / name
        if not linux:
            at.mkdir(parents=True)
            (at / 'skip').write_text('the hosted spawn interposer requires Linux\n')
            continue
        for leg in ('zig', 'port'):
            work = at / leg / 'work'
            work.mkdir(parents=True)
            for file, text in sources.items():
                (work / file).write_text(text)
        (at / 'args').write_text(''.join(a + '\n' for a in args))
        for file, text in extra.items():
            (at / file).write_text(text)


if __name__ == '__main__':
    main()

"""SIGPIPE at launch is what a program's children get, in both tiers: the default, which ends
`yes | head`'s `yes` as under a shell, whether `std::process` or C starts the child; or ignored,
where whoever started the program ignored it, as `nohup`'s kin do. Either way a program whose
stdout reader goes away ends by SIGPIPE."""
import os
from pathlib import Path
import signal
import subprocess
import sys

kova, work = map(Path, sys.argv[1:])
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'))
pkg = work / 'pipes'
(pkg / 'src').mkdir(parents=True)
(pkg / 'kova.toml').write_text('name = "pipes"\nversion = "0.1.0"\n')
(pkg / 'c.h').write_text('''#include <stdlib.h>
#include <sys/wait.h>

// A shell that sends itself SIGPIPE: 128 + 13 if that ends it, else its exit code.
static inline int pipes_system(void) {
    const int status = system("kill -PIPE $$; exit 3");
    return WIFSIGNALED(status) ? 128 + WTERMSIG(status) : WEXITSTATUS(status);
}
''')
(pkg / 'src/main.kova').write_text('''import c
import std
import std::process
import std::stdout

#c(blocks)
fn by_system() i32 {
    return c::pipes_system()
}

// How two children that send themselves SIGPIPE end, then lines until the reader goes.
fn main(io: std::Io) !std::IoError {
    let shell = process::Command.new("sh", ["-c", "kill -PIPE $$; exit 3"])
    let out: process::Output = try shell.run(process::Stdin.Empty, io)
    try stdout::print("system: ${by_system()}\\nprocess: ${out.exit}\\n", io)
    for {
        try stdout::print("more\\n", io)
    }
}
''')

wanted = {
    signal.SIG_DFL: [b'system: 141\n', b'process: killed by SIGPIPE\n'],
    signal.SIG_IGN: [b'system: 3\n', b'process: exit code 3\n'],
}
for mode in ([], ['--release']):
    for action, lines in wanted.items():
        p = subprocess.Popen([kova, 'run', *mode, '.'], cwd=pkg, env=env, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, restore_signals=False,
                             preexec_fn=lambda: signal.signal(signal.SIGPIPE, action))
        got = [p.stdout.readline(), p.stdout.readline()]
        p.stdout.close()
        err = p.stderr.read()
        status = p.wait(timeout=120)
        what = (mode, action, got, status, err)
        assert got == lines, what
        # The program's own end, by SIGPIPE at the closed reader, ignored at launch or not.
        assert status in (-signal.SIGPIPE, 128 + signal.SIGPIPE) and not err, what

print('launch state: children get SIGPIPE as the program got it at launch, default or ignored, '
      'through std::process and C; a closed stdout ends the program by SIGPIPE either way')

import platform
import subprocess
import tempfile
import unittest
from pathlib import Path


HOST = Path(__file__).resolve().parents[1] / 'compiler/src/host'

# Exercise the real stopped launcher. Check the mode in the observer itself:
# comparing two full traces after an installation failure proves nothing.
PROBE = r'''
#include "include_trace.c"
#include <assert.h>

int main(int argc, char **argv) {
    if (!strcmp(argv[1], "survive")) {
        pid_t parent = getpid();
        pid_t child = fork();
        assert(child >= 0);
        if (child == 0) {
            while (getppid() == parent) usleep(1000);
            assert(open("unit.c", O_RDONLY) >= 0);
            puts("survived");
        }
        return 0;
    }
    int mode = atoi(argv[1]);
    if (mode == 2) kova_host_core_limit_filter();
    int32_t pid, report;
    uint8_t words[4096];
    size_t len = 0;
    for (int i = 2; i < argc; i++) {
        size_t n = strlen(argv[i]) + 1;
        assert(len + n <= sizeof words);
        memcpy(words + len, argv[i], n);
        len += n;
    }
    assert(kova_host_spawn(words, len, argc - 2, NULL, 0, -1, NULL, 0,
                           NULL, 0, NULL, 0, false, NULL, 0, true, &pid, &report) == 0);
    struct trace *t = kova_host_trace_start(pid, mode != 0);
    assert(t && kova_host_exec_error(report) == 0);
    size_t count = kova_host_trace_join(t);
    int status;
    assert(waitpid(pid, &status, 0) == pid && status == 0);
    assert(t->filtered == (mode == 1 || mode == 3));
    assert(mode == 3 ? count == 0 && !t->complete : count != 0);
    for (size_t i = 0; i < count; i++) {
        struct event *e = &t->events[i];
        printf("%lld %s", (long long)e->words[0], e->path);
        for (int j = 1; j < 8; j++) printf(" %lld", (long long)e->words[j]);
        puts("");
    }
    kova_host_trace_free(t);
}
'''


@unittest.skipUnless(platform.system() == 'Linux' and platform.machine() in ('x86_64', 'aarch64')
                     and Path('/usr/bin/gcc').exists(), 'Linux GCC observation')
class IncludeTrace(unittest.TestCase):
    def test_compile_and_link(self):
        if 'Seccomp:\t0\n' not in Path('/proc/self/status').read_text():
            self.skipTest('inherited sandbox requires full stepping')
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        env = {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C', 'TMPDIR': str(root)}
        subprocess.run(['gcc', '-pthread', '-ffunction-sections', '-Wl,--gc-sections', '-I', HOST,
                        '-x', 'c', '-', HOST / 'host.c', '-o', 'probe'],
                       cwd=root, env=env, input=PROBE, text=True, check=True)
        (root / 'unit.c').write_text('#if __has_include("missing.h")\n#error unexpected\n#endif\nint x;\n')
        (root / 'libchoice.a').write_bytes(b'!<arch>\n')

        def trace(mode, args, outputs):
            for name in outputs:
                (root / name).unlink(missing_ok=True)
            lines = subprocess.check_output(['./probe', mode, '/usr/bin/gcc', '-save-temps=obj', *args],
                                            cwd=root, env=env, text=True, timeout=30).splitlines()
            # Only freshly generated files change inode and timestamps between runs.
            generated = {str(root / name) for name in outputs}
            events = []
            for line in lines:
                event, *stamp = line.rsplit(' ', 7)
                if event.partition(' ')[2] in generated:
                    stamp = []
                events.append((event, stamp))
            return events

        for args, outputs, miss in [
            (['-c', 'unit.c', '-o', 'unit.o'], ['unit.i', 'unit.s', 'unit.o'], 'missing.h'),
            (['-r', 'unit.o', '-Lmissing', '-L.', '-lchoice', '-o', 'joined.o'], ['joined.o'], 'missing/libchoice.a'),
        ]:
            full = trace('0', args, outputs)
            self.assertTrue(any(event.startswith(('0 ', '4 ')) and event.endswith(miss) for event, _ in full))
            self.assertEqual(full, trace('1', args, outputs))
            self.assertEqual(full, trace('2', args, outputs))

        # A filtered helper outliving the driver still needs a tracer for open.
        self.assertEqual(subprocess.check_output(['./probe', '3', './probe', 'survive'],
                                                 cwd=root, env=env, text=True, timeout=30), 'survived\n')

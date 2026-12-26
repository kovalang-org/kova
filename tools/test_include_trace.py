import platform
import subprocess
import tempfile
import unittest
from pathlib import Path


HOST = Path(__file__).resolve().parents[1] / 'src/host'

# Exercise the real stopped launcher. Check the mode in the observer itself:
# comparing two full traces after an installation failure proves nothing.
PROBE = r'''
#include "host.c"
#include <assert.h>

static atomic_uint steps;
int __real_waitid(idtype_t, id_t, siginfo_t *, int);
int __wrap_waitid(idtype_t type, id_t id, siginfo_t *info, int options) {
    int rc = __real_waitid(type, id, info, options);
    if (!rc && !(options & WNOWAIT) && info->si_code == CLD_TRAPPED && info->si_status == (SIGTRAP | 0x80))
        steps++;
    return rc;
}

// Exercise death while memory is still shared, not just after exec.
int __real_execve(const char *, char *const [], char *const []);
int __wrap_execve(const char *path, char *const argv[], char *const envp[]) {
    if (!strcmp(path, "./before-exec")) {
        // glibc installs a private set-ID handler when threads start.
        // Its sigaction wrapper cannot query or clear that disposition.
        unsigned long action[4];
        if (syscall(SYS_rt_sigaction, 33, NULL, action, 8) || action[0] > 1) _exit(97);
        kill(getpid(), SIGUSR1);
        _exit(99);
    }
    return __real_execve(path, argv, envp);
}

static void caught(int sig) { _exit(98); }

static void *launches(void *arg) {
    const char *tools[] = {"./missing", "./before-exec", "./probe", "/bin/true"};
    for (int i = 0; i < 8; i++) {
        const char *tool = tools[i % 4];
        int32_t pid, error, streams[] = {-3, -3, -3};
        struct trace *t = kovac_host_trace_start(0, i >= 4 ? KOVAC_TRACE_FILTER : KOVAC_TRACE_ALL);
        assert(t);
        assert(!kovac_host_spawn((const uint8_t *)tool, strlen(tool) + 1, 1, NULL, 0, -1, NULL, 0,
                                 streams, 3, NULL, 0, NULL, 0, t, false, &pid, &error));
        size_t count = kovac_host_trace_join(t);
        int status;
        assert(waitpid(pid, &status, 0) == pid);
        assert(error == (i % 4 == 0 ? ENOENT : 0));
        switch (i % 4) {
            case 0: assert(!count && WIFEXITED(status) && WEXITSTATUS(status) == 127); break;
            case 1: assert(!count && WIFSIGNALED(status) && WTERMSIG(status) == SIGUSR1); break;
            case 2: assert(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL); break;
            case 3: assert(count && status == 0); break;
        }
        kovac_host_trace_free(t);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc == 1) kill(getpid(), SIGKILL);
    if (!strcmp(argv[1], "parallel")) {
        signal(SIGUSR1, caught);
        pthread_t threads[8];
        for (int i = 0; i < 8; i++) assert(!pthread_create(&threads[i], NULL, launches, NULL));
        for (int i = 0; i < 8; i++) assert(!pthread_join(threads[i], NULL));
        assert(signal(SIGUSR1, SIG_DFL) == caught);
        assert(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
        return 0;
    }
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
    if (mode == 2) kovac_host_core_limit_filter();
    int32_t pid, report;
    uint8_t words[4096];
    size_t len = 0;
    for (int i = 2; i < argc; i++) {
        size_t n = strlen(argv[i]) + 1;
        assert(len + n <= sizeof words);
        memcpy(words + len, argv[i], n);
        len += n;
    }
    int kind = mode == 4 ? KOVAC_TRACE_LINK : mode ? KOVAC_TRACE_FILTER : KOVAC_TRACE_ALL;
    struct trace *t = kovac_host_trace_start(0, kind);
    assert(t);
    assert(kovac_host_spawn(words, len, argc - 2, NULL, 0, -1, NULL, 0,
                            NULL, 0, NULL, 0, NULL, 0, t, false, &pid, &report) == 0);
    assert(report == 0);
    size_t count = kovac_host_trace_join(t);
    int status;
    assert(waitpid(pid, &status, 0) == pid && status == 0);
    assert(t->filtered == (mode == 1 || mode == 3 || mode == 4));
    // After the launcher, only lookups need a syscall exit stop.
    if (mode == 4) assert(count != SIZE_MAX && steps <= count + 16);
    assert(mode == 3 ? count == 0 && !t->complete : count != 0);
    for (size_t i = 0; i < count; i++) {
        struct event *e = &t->events[i];
        printf("%lld %s", (long long)e->words[0], e->path);
        for (int j = 1; j < 8; j++) printf(" %lld", (long long)e->words[j]);
        puts("");
    }
    kovac_host_trace_free(t);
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
        subprocess.run(['gcc', '-pthread', '-Wl,--wrap=execve,--wrap=waitid', '-ffunction-sections', '-Wl,--gc-sections', '-I', HOST,
                        '-x', 'c', '-', '-o', 'probe'],
                       cwd=root, env=env, input=PROBE, text=True, check=True)
        subprocess.run(['./probe', 'parallel'], cwd=root, env=env, check=True, timeout=30)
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
            if '-r' in args:
                self.assertEqual(full, trace('4', args, outputs))

        # A filtered helper outliving the driver still needs a tracer for open.
        self.assertEqual(subprocess.check_output(['./probe', '3', './probe', 'survive'],
                                                 cwd=root, env=env, text=True, timeout=30), 'survived\n')

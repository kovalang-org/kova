"""Each rule of runtime_layout.py, broken once, and the runtime as it is."""

import io
from contextlib import redirect_stdout
from pathlib import Path
import shutil
import tempfile
import unittest

import runtime_layout as layout


def messages(rel, text):
    return [message for _, message in layout.check(rel, text)]


class RuntimeLayoutTest(unittest.TestCase):
    def test_core_includes_only_standard_headers(self):
        self.assertEqual(messages('core/a.h', '#include <stdint.h>\n#include <sanitizer/tsan_interface.h>\n'), [])
        self.assertEqual(len(messages('core/a.h', '#include <pthread.h>\n')), 1)
        self.assertEqual(messages('os/posix/a.h', '#include <pthread.h>\n'), [])

    def test_linux_headers_stay_in_os_linux(self):
        for header in ('linux/futex.h', 'sys/epoll.h', 'malloc.h', 'asm/prctl.h', 'sys/statfs.h', 'pty.h'):
            self.assertEqual(len(messages('os/posix/a.h', f'#include <{header}>\n')), 1, header)
            self.assertEqual(messages('os/linux/a.h', f'#include <{header}>\n'), [], header)

    def test_os_names_stay_in_their_directory(self):
        self.assertEqual(len(messages('core/a.h', '#ifdef __linux__\n#endif\n')), 1)
        self.assertEqual(len(messages('os/posix/a.h', '#if defined(__APPLE__)\n#endif\n')), 1)
        self.assertEqual(len(messages('os/linux/a.h', '#ifdef _WIN32\n#endif\n')), 1)
        self.assertEqual(messages('os/linux/a.h', '#ifdef __linux__\n#endif\n'), [])
        self.assertEqual(messages('os/darwin/a.h', '#ifdef __APPLE__\n#endif\n'), [])
        self.assertEqual(messages('prelude.h', '#if defined(__linux__)\n#elif defined(__APPLE__)\n#endif\n'), [])
        self.assertEqual(len(messages('object.c', '#ifdef __APPLE__\n#endif\n')), 1)

    def test_macos_headers_stay_in_os_darwin(self):
        for header in ('mach-o/dyld.h', 'malloc/malloc.h', 'sys/event.h', 'crt_externs.h', 'os/os_sync_wait_on_address.h'):
            self.assertEqual(len(messages('os/posix/a.h', f'#include <{header}>\n')), 1, header)
            self.assertEqual(len(messages('os/linux/a.h', f'#include <{header}>\n')), 1, header)
            self.assertEqual(messages('os/darwin/a.h', f'#include <{header}>\n'), [], header)

    def test_system_calls_stay_in_os_linux(self):
        call = 'long r = syscall(SYS_gettid);\n'
        self.assertEqual(len(messages('core/a.h', call)), 1)
        self.assertEqual(len(messages('os/posix/a.h', call)), 1)
        self.assertEqual(messages('os/linux/a.h', call), [])

    def test_linux_paths_stay_in_os_linux(self):
        for line in ('open("/proc/self/exe", O_RDONLY);', 'const char *s = "/sys";'):
            self.assertEqual(len(messages('os/posix/a.h', line + '\n')), 1, line)
            self.assertEqual(len(messages('core/a.h', line + '\n')), 1, line)
            self.assertEqual(messages('os/linux/a.h', line + '\n'), [], line)
        self.assertEqual(messages('os/posix/a.h', '// through /proc\nopen("/processes", 0);\n'), [])

    def test_assembly_and_intrinsics_stay_in_arch(self):
        for line in ('__asm__ volatile("pause");', 'asm("nop");', '__builtin_ia32_pause();',
                     '__m128i x = _mm_set1_epi8(1);', '#include <emmintrin.h>', '#include <arm_neon.h>'):
            self.assertTrue(messages('core/a.h', line + '\n'), line)
            self.assertTrue(messages('os/linux/a.h', line + '\n'), line)
            self.assertEqual(messages('arch/x86_64/a.h', line + '\n'), [], line)

    def test_only_the_root_files_include_runtime_files(self):
        self.assertEqual(messages('prelude.h', '#include "core/core.h"\n'), [])
        self.assertEqual(len(messages('core/a.h', '#include "b.h"\n')), 1)
        self.assertEqual(messages('arch/x86_64/a_test.c', '#include "a.h"\n#include <unistd.h>\n'), [])

    def test_comments_and_strings_are_not_code(self):
        text = '// syscall(SYS_futex) on __linux__\n/* __asm__ */\nconst char *s = "syscall(";\n'
        self.assertEqual(messages('core/a.h', text), [])

    @unittest.skipUnless(shutil.which('clang'), 'needs clang')
    def test_a_posix_name_in_core_does_not_compile_elsewhere(self):
        read = (layout.ROOT / layout.PORTABLE).read_text()
        with tempfile.TemporaryDirectory() as tmp:
            broken = Path(tmp) / 'portable.c'
            for line in ('struct sigaction kova_old;\n', 'KOVA_FN int kova_a(void) { return sigaltstack(NULL, NULL); }\n'):
                broken.write_text(read + line)
                found = layout.portable(tmp, broken)
                self.assertEqual(len(found), 8, found)
            # Where a size has 32 bits, a 64-bit count is cut only by a cast.
            broken.write_text(read + 'KOVA_FN size_t kova_a(uint64_t n) { return n; }\n')
            found = layout.portable(tmp, broken)
            self.assertEqual(len(found), 2, found)
            self.assertTrue(found[0].startswith('wasm32'), found)

    def test_the_runtime_keeps_its_layout(self):
        with redirect_stdout(io.StringIO()) as out:
            status = layout.main()
        self.assertEqual(status, 0, out.getvalue())


if __name__ == '__main__':
    unittest.main()

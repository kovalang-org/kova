"""Each rule of runtime_layout.py, broken once, and the runtime as it is."""

import io
from contextlib import redirect_stdout
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest import mock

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

    def test_how_tasks_wait_stays_in_os(self):
        for rel in ('core/a.h', 'object.c', 'arch/arm64/a.h'):
            for line in ('#ifdef KOVA_INTERNAL_IO_EPOLL', 'int n = kova_lookup_epoll();'):
                self.assertEqual(len(messages(rel, line + '\n')), 1, (rel, line))
            self.assertEqual(messages(rel, '#ifdef KOVA_TASKS_SUSPEND // epoll\n'), [], rel)
        self.assertEqual(messages('os/posix/a.h', '#ifdef KOVA_INTERNAL_IO_EPOLL\n'), [])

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

    def test_an_absent_subject_answers_every_entry(self):
        entry = 'KOVA_RT uint8_t kova_os_a(int32_t fd,\n                          const char *at) {\n    return 0;\n}\n'
        real = 'KOVA_SYS void kova_real_b(void) {\n}\n'
        answers = 'KOVA_RT uint8_t kova_os_a(int32_t fd, const char *at) { return 4; }\nKOVA_SYS void kova_real_b(void) {}\n'

        def said(system, absent):
            return layout.absent({'os/posix/a.h': system, 'os/absent/a.h': absent, 'core/a.h': 'KOVA_RT void kova_c(void) {\n}\n'})

        self.assertEqual(said(entry + real, answers), [])
        self.assertEqual(said(entry, ''), ['os/posix/a.h: a system without its subject needs an answer from kova_os_a: '
                                           'define it in os/absent/a.h too'])
        for changed in (entry.replace('int32_t', 'int64_t'), entry.replace('uint8_t', 'bool'), entry.replace('fd,', 'fd, bool b,')):
            (found,) = said(changed + real, answers)
            self.assertIn('os/absent/a.h: kova_os_a must have the parameters it has in os/posix/a.h: ', found)
        self.assertEqual(said(entry, answers), ['os/absent/a.h: no system defines kova_real_b: delete it'])
        files = {'os/posix/b.h': real, 'os/posix/a.h': entry, 'os/absent/a.h': answers}
        self.assertEqual(layout.absent(files), ['os/absent/a.h: os/posix/b.h defines kova_real_b, so its answer belongs in os/absent/b.h'])

    def test_a_systems_numbers_are_not_the_c_standards(self):
        self.assertEqual(len(messages('core/a.h', '#include <errno.h>\n#include <signal.h>\n')), 2)
        self.assertEqual(messages('os/posix/a.h', '#include <errno.h>\n'), [])

    @unittest.skipUnless(shutil.which('clang'), 'needs clang')
    def test_core_names_nothing_of_a_system(self):
        read = (layout.ROOT / layout.PORTABLE).read_text()
        with tempfile.TemporaryDirectory() as tmp:
            # The mutations are independent of the heap and tracing. The clean
            # layout test below still checks every configuration.
            self.enterContext(mock.patch.object(layout, 'READINGS', layout.READINGS[:1]))
            commands = layout.portable_commands(tmp)
            self.enterContext(mock.patch.object(layout, 'portable_commands', return_value=commands))
            broken = Path(tmp) / 'portable.c'

            def said(text):
                broken.write_text(text)
                return layout.portable(tmp, broken)

            for name, line in (('struct sigaction', 'struct sigaction kova_old;\n'),
                               ('sigaltstack', 'KOVA_FN int kova_a(void) { return sigaltstack(NULL, NULL); }\n')):
                found = said(read + line)
                self.assertEqual(len(found), 2, found)
                self.assertIn(name, found[0])
                for system in ('x86_64-pc-windows', 'aarch64-pc-windows', 'wasm32', 'wasm64'):
                    self.assertIn(system, found[0])
                self.assertIn('from os/sys.h', found[1])
            # Nor may the file that reads it give it such a name.
            for name, line in (('munmap', '#define munmap portable_munmap\n'), ('EROFS', '  # define EROFS 30\n'),
                               ('sysconf', 'long sysconf(int);\n'), ('pid_t', 'typedef int pid_t;\n')):
                found = said(read + line)
                self.assertEqual(len(found), 1, found)
                self.assertIn(f'the name `{name}`', found[0])
            # The entries are the compiler's table's, and one of generated code's pointers has its convention.
            source = (layout.RUNTIME / 'object.c').read_text()
            for right, wrong, name, systems in (
                    ('size_t tag) {', 'uint64_t tag) {', 'kova_native_group_failed', 'wasm32-unknown-unknown, wasm64-unknown-unknown'),
                    ('int kova_native_swap_lit_hex', 'unsigned kova_native_swap_lit_hex', 'kova_native_swap_lit_hex', 'x86_64-pc-windows-msvc, aarch64'),
                    ('KOVA_RT void kova_native_group_close', 'KOVA_EXPORT void kova_native_group_close', "'sysv_abi'", 'x86_64-pc-windows-msvc'),
                    ('(KOVA_ABI *kova_native_publish)', '(*kova_native_publish)', 'kova_native_task_enqueue', 'x86_64-pc-windows-msvc'),
                    ('(KOVA_ABI *plain)', '(*plain)', 'plain points to generated code', 'x86_64-pc-windows-msvc')):
                self.assertEqual(source.count(right), 1, right)
                (Path(tmp) / 'broken.c').write_text(source.replace(right, wrong))
                found = said(read.replace('#include "object.c"', '#include "broken.c"'))
                self.assertEqual(len(found), 2, found)
                self.assertTrue(found[0].startswith('runtime_entries.h:'), found)
                self.assertIn(name, found[0])
                self.assertIn(f'({systems}', found[0])
                self.assertIn('src/core/runtime.kova', found[1])
            # What `core/` leaves to the system is declared in the interface.
            found = said(read + 'static void kova_a(void);\nKOVA_FN void kova_b(void) { kova_a(); }\nvoid kova_c(void) { kova_b(); }\n')
            self.assertEqual(len(found), 2, found)
            self.assertIn("'kova_a' has internal linkage but is not defined", found[0])
            # Every file of `core/` and `os/absent/` is read.
            found = said(read.replace('#include "os/absent/net.h"\n', ''))
            self.assertEqual(found, [f'os/absent/net.h: no reading includes it, so {broken} should'])
            # A file that cuts no count leaves the list of those that may.
            with mock.patch.object(layout, 'WIDE_SIZES', layout.WIDE_SIZES | {'wait.h'}):
                self.assertEqual(said(read), ['core/wait.h no longer cuts a 64-bit count: take it out of WIDE_SIZES'])
            # Where a size has 32 bits, a 64-bit count is cut only by a cast.
            found = said(read + 'KOVA_FN size_t kova_a(uint64_t n) { return n; }\n')
            self.assertEqual(len(found), 2, found)
            self.assertIn('(wasm32-unknown-unknown)', found[0])
            self.assertIn('or cast one', found[1])

    def test_a_plain_entry_runs_no_generated_code(self):
        def said(rows):
            names = (layout.ROOT / layout.runtime_entries.NAMES).read_text(encoding='utf-8')
            return layout.plain_entries(names.replace('return k <= 83 ||', f'return k <= {rows} ||'))

        self.assertIn('kova_os_next_id', said(83))
        self.assertNotIn('kova_os_stopped', said(83))
        self.assertIn('kova_os_stopped', said(84))
        with self.assertRaises(SystemExit):
            layout.plain_entries('pub fn is_plain_c(k: u32) bool {\n    return true\n}')
        ir = ('define void @kova_a(ptr %0) #0 {\n  call void @kova_b(ptr %0)\n}\n'
              'define internal void @kova_b(ptr %0) {\n  %2 = load ptr, ptr %0\n  call void %2(ptr %0)\n}\n'
              'define void @kova_c() {\n  store ptr @kova_wait, ptr @table\n}\n'
              'define void @kova_wait() {\n  call void @kova_fiber_swap_raw(ptr null, ptr null)\n}\n'
              'define void @kova_d() {\n  call void @kova_panic_line()\n}\n'
              'define void @kova_panic_line() {\n  %1 = load ptr, ptr @first\n  call void %1()\n}\n')
        found, _ = layout.runs_code({'kova_a', 'kova_c', 'kova_d'}, ir)
        self.assertEqual(found, {'kova_b': ('kova_a', 'kova_b'),
                                 'kova_fiber_swap_raw': ('kova_c', 'kova_wait', 'kova_fiber_swap_raw')})

    def test_the_compilers_c_keeps_its_layout(self):
        def said(rel, text):
            return [message for _, message in layout.check(rel, text, 'host.c')]
        self.assertEqual(said('core/a.h', '#include <errno.h>\n#include <string.h>\n'), [])
        self.assertEqual(len(said('core/a.h', '#include <unistd.h>\n')), 1)
        for line in ('#ifdef __linux__', '#if defined(__APPLE__)', '#ifdef _WIN32'):
            for rel in ('core/a.h', 'host.h', 'os/posix/a.h', 'os/sys.h'):
                self.assertEqual(len(said(rel, line + '\n')), 1, (rel, line))
            self.assertEqual(said('host.c', line + '\n'), [])
        self.assertEqual(said('host.c', '#include "host.h"\n'), [])
        self.assertEqual(len(said('core/a.h', '#include "host.h"\n')), 1)
        self.assertEqual(said('os/darwin/a.h', '__asm__("nop");\n'), [])
        self.assertEqual(len(said('core/a.h', '__asm__("nop");\n')), 1)

    def test_a_file_of_the_compilers_c_is_listed(self):
        sources = {'host.c': '#include "core/a.h"\n', 'core/a.h': '', 'core/b.h': '', 'os/linux/c.h': '', 'host.h': ''}
        self.assertEqual(layout.unlisted(sources, 'host.c'), ['core/b.h', 'os/linux/c.h'])

    @unittest.skipUnless(shutil.which('clang'), 'needs clang')
    def test_the_compilers_core_is_read_for_windows(self):
        with tempfile.TemporaryDirectory() as scratch, tempfile.TemporaryDirectory() as copy:
            directory = Path(copy) / 'src/host'
            shutil.copytree(layout.ROOT / 'src/host', directory)
            (Path(copy) / 'lib').symlink_to(layout.ROOT / 'lib')
            self.assertEqual(layout.compiler_portable(scratch, directory, 'host.c'), [])
            for file in ('core/crash.h', 'os/absent/guard.h'):
                path = directory / file
                before = path.read_text()
                path.write_text(before + 'int32_t kovac_host_a(void) { return fork(); }\n')
                found = layout.compiler_portable(scratch, directory, 'host.c')
                self.assertEqual(len(found), 2, found)
                self.assertIn('fork', found[0])
                self.assertIn('(x86_64-pc-windows-msvc, aarch64-pc-windows-msvc)', found[0])
                path.write_text(before)
            path = directory / 'host.h'
            path.write_text(path.read_text() + 'int32_t kovac_host_a(int32_t fd);\n')
            self.assertRegex(layout.compiler_portable(scratch, directory, 'host.c')[0], 'os/windows/ lacks `kovac_host_a`')
            path = directory / 'core/crash.h'
            path.write_text(path.read_text() + 'static void a(void);\nvoid b(void);\nvoid b(void) { a(); }\n')
            self.assertIn("'a' has internal linkage but is not defined", layout.compiler_portable(scratch, directory, 'host.c')[0])

    def test_the_runtime_keeps_its_layout(self):
        with redirect_stdout(io.StringIO()) as out:
            status = layout.main()
        self.assertEqual(status, 0, out.getvalue())


if __name__ == '__main__':
    unittest.main()

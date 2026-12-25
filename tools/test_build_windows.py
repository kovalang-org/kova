"""What tools/build_windows.py must see in a wrong build; run with python3 -B tools/test_build_windows.py."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import build_windows as w

HEAP = '''
#pragma comment(linker, "/INCLUDE:_tls_used")
#pragma comment(linker, "/INCLUDE:kova___mi_tls_callback_pre")
#pragma comment(linker, "/INCLUDE:kova___mi_tls_callback_post")
__declspec(dllimport) void __stdcall Sleep(unsigned);
static void mi_win_main_attach(void) { Sleep(1); Sleep(2); }
static void mi_win_main_detach(void) { Sleep(3); Sleep(4); }
#pragma const_seg(".CRT$XLB")
extern void (*const kova___mi_tls_callback_pre[])(void);
void (*const kova___mi_tls_callback_pre[])(void) = {mi_win_main_attach};
#pragma const_seg(".CRT$XLY")
extern void (*const kova___mi_tls_callback_post[])(void);
void (*const kova___mi_tls_callback_post[])(void) = {mi_win_main_detach};
#pragma const_seg()
'''
FINE = HEAP + 'void kova_entry(void) { Sleep(5); Sleep(6); }'
TLS = '''
unsigned _tls_index;
extern void (*const first)(void), (*const last)(void);
__attribute__((section(".CRT$XLA"))) void (*const first)(void) = 0;
__attribute__((section(".CRT$XLZ"))) void (*const last)(void) = 0;
struct { const void *start, *end, *index, *callbacks; unsigned zero, flags; } const _tls_used = {0, 0, &_tls_index, &first + 1, 0, 0};
'''


class Table(unittest.TestCase):
    def test_the_linkers_table_of_dlls(self):
        row = 'Dll{{\n name: "{}",\n functions: List<String>.from([{}]),\n }},'
        text = row.format('one.dll', '\n"first",\n"_second",\n') + row.format('api-ms-win-x-l1-2-0.dll', '"third"')
        self.assertEqual(w.read_dlls(text), {'one.dll': ['first', '_second'], 'api-ms-win-x-l1-2-0.dll': ['third']})
        for wrong in ('', row.format('one.dll', ''), text + 'Dll{ name: "two.dll", functions: names }', text + text):
            with self.subTest(wrong), self.assertRaises(SystemExit):
                w.read_dlls(wrong)


class Objects(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(TemporaryDirectory()))

    def object(self, source, *flags, target=w.X64, name='heap.o'):
        path = self.tmp / name
        command = [str(a) for a in w.cc(self.tmp, target)]
        subprocess.run([*command, '-O2', '-w', '-c', '-x', 'c', '-', '-o', path, *flags], input=source, text=True, check=True)
        return w.Coff(name, path.read_bytes())


class WrongObjects(Objects):
    def wrong(self, source, *flags, **options):
        return '\n'.join(w.check_archives({'libkova-heap.a': [self.object(source, *flags, **options)]}))

    def test_a_right_object_of_each_processor_passes(self):
        for target in w.TRIPLES:
            self.assertEqual(self.wrong(FINE, target=target), '')

    def test_a_function_without_an_unwind_table(self):
        for target in w.TRIPLES:
            self.assertIn('kova_entry has no unwind table', self.wrong(FINE, '-fno-asynchronous-unwind-tables', target=target))

    def test_tables_a_link_would_drop(self):
        self.assertIn('a link may drop the unwind table of .text', self.wrong(FINE, '--target=x86_64-w64-windows-gnu'))

    def test_callbacks_the_compiler_ignored_or_swapped(self):
        self.assertIn('thread callbacks {}', self.wrong(FINE.replace('#pragma const_seg', '#pragma ignored')))
        swapped = FINE.replace('XLB', '?').replace('XLY', 'XLB').replace('?', 'XLY')
        self.assertIn('thread callbacks', self.wrong(swapped))
        self.assertIn('tells the linker to keep', self.wrong(FINE.replace('/INCLUDE:kova___mi_tls_callback_post', '/INCLUDE:other')))

    def test_names_that_are_not_ours(self):
        self.assertIn("not Kova's own: mi_malloc", self.wrong(FINE + 'int mi_malloc = 1;'))
        self.assertIn("not Kova's own: _mi_common", self.wrong(FINE + 'int _mi_common;', '-fcommon'))
        self.assertIn('.default.kova___mi_tls_callback_pre mi_weak', self.wrong(FINE + '__attribute__((weak)) int mi_weak(void) { return 1; }'))

    def test_calls_nothing_answers(self):
        source = FINE + 'int kova_f(char *); int kova_g(void) { char b[64]; return kova_f(b); }'
        found = self.wrong(source, '-fstack-protector-strong')
        self.assertIn('__security_cookie', found)
        self.assertIn('kova_f', found)

    def test_an_entry_that_saves_sse_registers(self):
        source = '__attribute__((sysv_abi)) void kova_other(void); {} void kova_entry(void) {{ kova_other(); kova_other(); }}'
        for convention, found in (('', True), ('__attribute__((sysv_abi))', False)):
            runtime = self.object(source.format(convention), name='runtime-dev.o')
            wrong = '\n'.join(w.check_archives({'libkova-heap.a': [self.object(FINE)], 'libkova-runtime-dev.a': [runtime]}))
            self.assertEqual('kova_entry is an entry and saves SSE registers' in wrong, found, wrong)

    def test_a_library_asked_for_and_the_time(self):
        self.assertIn('asks for a library', self.wrong(FINE + '\n#pragma comment(lib, "libcmt")\n'))
        self.assertIn('holds the time', self.wrong(FINE, '-mincremental-linker-compatible'))


class WrongImages(Objects):
    """A link of the objects above, whole and then damaged."""

    def link(self, tls=TLS):
        fine = self.object(FINE + ''.join(f'void kova_{i}(void) {{ Sleep({i}); Sleep(1); }}' for i in range(100)))
        self.object(tls, name='tls.o')
        for dll, names in w.IMPORTS.items():
            used = dll == 'kernel32.dll'
            (self.tmp / f'{dll}.def').write_text(f'LIBRARY {dll}\nEXPORTS\n' + ('Sleep\n' if used else ''))
            w.lld_link('/lib', '/machine:x64', f'/def:{dll}.def', f'/out:{dll}.lib', cwd=self.tmp)
        w.lld_link('/nologo', '/nodefaultlib', '/entry:kova_entry', '/subsystem:console', '/opt:noref', '/opt:noicf',
                   '/out:a.exe', '/map:a.map', 'heap.o', 'tls.o', 'kernel32.dll.lib', cwd=self.tmp)
        return (self.tmp / 'a.exe').read_bytes(), (self.tmp / 'a.map').read_text(), {'libkova-heap.a': [fine]}

    def found(self, change=lambda image: None, **options):
        data, text, archives = self.link(**options)
        image = w.Image(data)
        self.assertEqual(image.dlls, {'kernel32.dll'})
        image.dlls = set(w.IMPORTS)
        change(image)
        return '\n'.join(w.check_image(image, text, archives))

    def test_images(self):
        self.assertEqual(self.found(), '')
        self.assertIn('dropped the unwind table', self.found(lambda image: image.unwound.pop()))
        self.assertIn('for each thread', self.found(lambda image: image.callbacks.reverse()))
        self.assertIn('for each thread', self.found(tls=TLS.replace('&first + 1', '&first')))
        self.assertIn('vcruntime140.dll', self.found(lambda image: image.dlls.add('vcruntime140.dll')))


class Refusals(Objects):
    def test_a_missing_tool(self):
        found = subprocess.run([sys.executable, '-B', w.__file__, '--check'], env=os.environ | {'PATH': str(self.tmp)},
                               capture_output=True, text=True)
        self.assertEqual((found.returncode, found.stdout), (1, ''))
        self.assertRegex(found.stderr, r'^build_windows: needs `clang` on the PATH .*\n$')

    def test_a_header_of_another_licence(self):
        headers = w.unpack(self.tmp)
        tree = self.tmp / 'libc/include/any-windows-any'
        tree.parent.mkdir(parents=True)
        headers.rename(tree)
        with (tree / 'winnt.h').open('a') as header:
            header.write('/* under the GNU Lesser General Public License */\n')
        with self.assertRaisesRegex(SystemExit, r'LGPL.*: winnt\.h$'):
            w.collect_headers(self.tmp, self.tmp / 'out')


if __name__ == '__main__':
    unittest.main()

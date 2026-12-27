#!/usr/bin/env python3
"""The compiler's table of runtime entries as C declarations, which each build of the runtime compiles after its own.

  tools/runtime_entries.py OUT    # the header, for a compile of lib/runtime/object.c with -DKOVA_ENTRIES='"/path/OUT"'

Generated code calls the runtime by the table in `src/core/runtime.kova`, and no C compiler sees the call. So the table
is written as a second declaration of each entry: C refuses one that isn't its definition's in a parameter's width or
sign, their number, the result, or on x86-64 Windows the calling convention. It takes any type of `POINTERS` for the
table's address, which has none. The declarations make no code. The builds of the runtime for Linux
and the browser (`build_runtime.py`), its conformance suites, on macOS too, and its readings for Windows and
WebAssembly (`runtime_layout.py`) have them; the user's C compiler and the Mac's archives (`build_darwin.py`) go without.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
HEADER = 'runtime_entries.h'
TABLE, NAMES, EMITTERS = 'src/core/runtime.kova', 'src/core/runtime_names.kova', 'src/mir/emit*.kova'

# A row's letters (`BINDINGS` in src/core/os.kova).
TYPES = {'p': 'kova_entry_p', 'w': 'size_t', 'z': 'ptrdiff_t', 'b': 'uint8_t', 'c': 'int8_t', 'h': 'uint16_t',
         's': 'int16_t', 'u': 'uint32_t', 'i': 'int32_t', 'q': 'uint64_t', 'l': 'int64_t', 't': 'bool', 'f': 'float',
         'd': 'double', '-': 'void'}
# The checks' failures, which the emitters call by name.
CHECKS = {'kova_panic': 'pp', 'kova_panic_string': 'pp', 'kova_inline_panic': 'pppp', 'kova_index_fail': 'wwp',
          'kova_native_slice_fail': 'wwwwp', 'kova_endian_length': 'wwp'}
# What an entry takes an address of. A pointer to a function is one to generated code: it is written out here, with the
# convention, so that an entry whose own type for it lacks that is refused. A `c fn` of `std`'s has C's convention instead:
# `os::sim_set_program` takes one. A record that has one belongs in FIELDS too.
POINTERS = '''
void *; const void *; char *; const char *; void **; char **; bool *; uint8_t *; const uint8_t *; uint16_t *;
int32_t *; uint32_t *; int64_t *; uint64_t *; const uint64_t *; size_t *; const size_t *;
kova_string *; const kova_string *; struct kova_bytes *; const struct kova_bytes *;
struct kova_native_bytes *; const struct kova_native_bytes *; const struct kova_native_mut_bytes *;
const struct kova_native_strings *; struct kova_group *; const struct kova_group *; struct kova_native_task *;
struct kova_native_hold *; struct kova_file_mapping *; const struct kova_file_mapping *; struct SimProgram *;
struct kova_frame *; struct kova_trace_run *; const struct kova_native_test_root *;
void (KOVA_ABI *)(void *, const char *); bool (KOVA_ABI *)(void *, void *, const char *);
void (KOVA_ABI *)(void *, void *, const char *);
uint8_t (*)(struct SimProgram *, const struct kova_sim_child_io *, uint8_t *)'''
# The pointers to generated code that an entry finds in a record.
FIELDS = {'struct kova_native_test_root': {'plain': 'void (KOVA_ABI *)(void)',
                                           'simulated': 'void (KOVA_ABI *)(struct kova_native_world)'}}


def rows(root=ROOT):
    """Each entry's name with the parameters and results it is called with, as letters: two where a trace adds one."""
    table = re.findall(r'^    "\w+ (\S+) (\S)",$', (root / TABLE).read_text(encoding='utf-8'), re.M)
    source = (root / NAMES).read_text(encoding='utf-8')
    names = dict(re.findall(r'^        (\d+) => return "(\w+)"$', source, re.M))
    found = {}
    for ordinal, row in enumerate(table):
        name = names.pop(str(ordinal), None)
        if name is not None and name.startswith('kova_'):
            found.setdefault(name, []).append(row)
    if len(table) != int(re.search(r'RUNTIME_ROWS: \[(\d+)\]String', (root / TABLE).read_text(encoding='utf-8'))[1]) or names:
        raise SystemExit(f'{__file__}: can\'t read {TABLE} or {NAMES} any more')
    found |= {name: [(params, '-')] for name, params in CHECKS.items()}
    called = {name for path in root.glob(EMITTERS) for name in re.findall(r'call_runtime\(mut out, "(\w+)"', path.read_text(encoding='utf-8'))}
    # A sanitizer's have a convention of their own, and only the user's compiler builds them.
    if unknown := {name for name in called - found.keys() if not name.startswith(('kova_asan_', 'kova_tsan_'))}:
        raise SystemExit(f'{__file__}: give CHECKS the parameters {EMITTERS} calls these with: {", ".join(sorted(unknown))}')
    return found


def declaration(name, params, result):
    # The name in parentheses is no macro's.
    types = ', '.join(TYPES[p] for p in params)
    if result != 'p':
        return f'KOVA_RT {TYPES[result]} ({name})({types});'
    # The definition's own type, whatever it points to: 0 is an argument for any parameter.
    call = f'{name}({", ".join("0" for p in params if p != "-")})'
    return (f'_Static_assert(__builtin_classify_type({call}) == __builtin_classify_type((void *)0), "{name} gives an address");\n'
            f'KOVA_RT __typeof__({call}) ({name})({types});')


def header(root=ROOT):
    out = ['// From the compiler\'s table, by tools/runtime_entries.py.', 'typedef union {']
    for n, pointer in enumerate(p.strip() for p in POINTERS.split(';')):
        out.append('    ' + (re.sub(r'\*\)', f'*p{n})', pointer, count=1) if '(' in pointer else f'{pointer}p{n}') + ';')
    out.append('} kova_entry_p __attribute__((transparent_union));')
    for record, fields in FIELDS.items():
        for field, pointer in fields.items():
            out.append(f'_Static_assert(__builtin_types_compatible_p(__typeof__((({record} *)0)->{field}), {pointer}), '
                       f'"{field} points to generated code: KOVA_ABI");')
    for name, variants in rows(root).items():
        if len(variants) == 1:
            out.append(declaration(name, *variants[0]))
        else:
            plain, traced = variants
            out += ['#ifdef KOVA_TRACED_ENTRIES', declaration(name, *traced), '#else', declaration(name, *plain), '#endif']
    return '\n'.join(out) + '\n'


def flag(directory):
    """The option of a C compiler that has a runtime check its entries, the header written in `directory`."""
    path = Path(directory).resolve() / HEADER
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(header(), encoding='utf-8')
    return f'-DKOVA_ENTRIES="{path}"'


if __name__ == '__main__':
    Path(sys.argv[1]).write_text(header(), encoding='utf-8')

#!/usr/bin/env python3
"""Print what an index of `kova check` says (src/index), for a test or a reader.

  python3 tools/incremental/index_dump.py FILE [--sizes]

Rows are named by the file's own numbers, as an index has no names but hashes. With --sizes only the bytes of each
part. The file is trusted: checksums are the compiler's business.
"""
import argparse
from pathlib import Path
import struct

PARTS = ['program', 'files', 'modules', 'module_imports', 'decls', 'names', 'types', 'methods', 'holds', 'uses',
         'file_uses', 'members', 'file_imports', 'headers', 'held', 'paths']
KINDS = ['function', 'struct', 'enum', 'interface', 'alias', 'constant', 'test', '?']
FLAGS = {3: 'public', 4: 'export', 5: 'on-value', 6: 'operator', 7: 'stays', 8: 'marked', 9: 'calls-c', 10: 'said',
         11: 'main', 12: 'fixed', 13: 'live', 14: 'wire', 15: 'pointed', 16: 'thread-bound', 17: 'starts', 18: 'is-called',
         19: 'is-taken', 20: 'is-taken-outside-tests', 21: 'is-reached', 22: 'may-be-reached'}
NONE = 0xffffffff
USE_FLAGS = 'cvrd'  # called, value taken, reached, read-only half
FILE = 'QIIIIII32s'
DECLARATION = 'QQQIIIIIIII'


def parts(path):
    """The bytes of each part, of the one item it has."""
    data = Path(path).read_bytes()
    index, count = struct.unpack_from('<II', data, len(data) - 12)
    firsts = struct.unpack_from(f'<{count}I', data, len(data) - 12 - 4 * count)
    items = (len(data) - 12 - 4 * count - index) // 8
    ends = [40] + [struct.unpack_from('<I', data, index + 8 * i)[0] for i in range(items)]
    out = {name: b'' for name in PARTS}
    for i, name in enumerate(PARTS[:count]):
        after = firsts[i + 1] if i + 1 < count else items
        out[name] = data[ends[firsts[i]]:ends[after]]
    return out


def rows(form, part):
    return list(struct.iter_unpack('<' + form, part))


def without_flag(decls, name):
    """The part `decls` with the flag of that name off in each row."""
    bit = next(bit for bit, named in FLAGS.items() if named == name)
    return b''.join(struct.pack('<' + DECLARATION, *row[:7], row[7] & ~(1 << bit), *row[8:]) for row in rows(DECLARATION, decls))


def bits(value, names):
    named = names.items() if isinstance(names, dict) else enumerate(names)
    return ' '.join(name for bit, name in named if value >> bit & 1)


def used_row(use):
    return use >> len(USE_FLAGS)


def dump(p):
    a, b, biggest, flags, c, d = struct.unpack('<QQIIQQ', p['program'])
    yield f'program {a:016x}{b:016x} selected {c:016x}{d:016x} biggest {biggest} flags {flags}'
    files, modules = rows(FILE, p['files']), rows('QII', p['modules'])
    decls, types = rows(DECLARATION, p['decls']), rows('IQIII', p['types'])
    flat = {k: [x[0] for x in rows('I', p[k])] for k in ('module_imports', 'methods', 'holds', 'uses', 'file_uses', 'held')}
    members, imports = rows('IQ', p['members']), rows('QQ', p['file_imports'])
    for i, m in enumerate(modules[:-1]):
        yield f'module {i} {m[0]:016x} imports {flat["module_imports"][m[1]:modules[i + 1][1]]}'
    typed = {t[0]: (t, types[i + 1]) for i, t in enumerate(types[:-1])}
    yield from (f'types: row {t[0]} again, nature {t[1]:016x}' for before, t in zip(types, types[1:-1]) if before[0] == t[0])
    for i, f in enumerate(files[:-1]):
        after = files[i + 1]
        who, size, module, first_row, use, flags, imported, text = f
        yield (f'file {i} who {who:016x} text {text.hex()} size {size} module {module} flags {flags} uses '
               f'{flat["file_uses"][use:after[4]]} imports {[f"{x[0]:016x}" for x in imports[imported:after[6]]]}')
        for k in range(first_row, after[3]):
            name, head, body, start, brace, end, owner, said, first, held_at, _ = decls[k]
            uses = ' '.join(f'{used_row(u)}:' + ''.join(c for n, c in enumerate(USE_FLAGS) if u >> n & 1)
                            for u in flat['uses'][first:decls[k + 1][8]])
            yield (f'  {k} {KINDS[said & 7]} [{bits(said, FLAGS)}] {start}-{brace}-{end} name {name:016x} '
                   f'head {head:016x} body {body:016x} owner {"-" if owner == NONE else owner} uses {uses}').rstrip()
            values = flat['held'][held_at:decls[k + 1][9]]
            if values:
                yield f'      values of {" ".join(map(str, values))}'
            if k in typed:
                t, n = typed[k]
                held = [(h >> 1, 'in' if h & 1 else 'by') for h in flat['holds'][t[3]:n[3]]]
                yield (f'      nature {t[1]:016x} methods {flat["methods"][t[2]:n[2]]} holds {" ".join(f"{r}:{how}" for r, how in held)}').rstrip()
                for m in members[t[4]:n[4]]:
                    yield f'      member {m[0]:08x} {m[1]:016x}'
    for key, row in rows('QI', p['names']):
        yield f'name {key:016x} {row}'


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument('file')
    ap.add_argument('--sizes', action='store_true')
    args = ap.parse_args()
    p = parts(args.file)
    if args.sizes:
        for name in PARTS:
            print(f'{len(p[name]):9} {name}')
        print(f'{sum(map(len, p.values())):9} all')
        return
    for line in dump(p):
        print(line)


if __name__ == '__main__':
    main()

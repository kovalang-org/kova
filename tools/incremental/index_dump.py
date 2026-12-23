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
         'file_uses', 'members', 'file_imports', 'headers']
KINDS = ['function', 'struct', 'enum', 'interface', 'alias', 'constant', 'test', '?']
FLAGS = {3: 'public', 4: 'export', 5: 'on-value', 6: 'operator', 7: 'stays', 8: 'marked', 9: 'calls-c', 10: 'said',
         11: 'main'}
NATURE = ['moves', 'body-moves', 'cleanup', 'items-cleanup', 'no-clone', 'thread-bound', 'address', 'pointer',
          'data-pointer', 'public-field', 'value-function', 'exported-numbers', 'lock', 'channel', 'enum', 'handle', 'data-handle',
          *['depth'] * 5, 'guard', 'bare-guard']
NONE = 0xffffffff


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


def bits(value, names):
    named = names.items() if isinstance(names, dict) else enumerate(names)
    return ' '.join(name for bit, name in named if value >> bit & 1)


def dump(p):
    a, b, biggest, flags, _ = struct.unpack('<QQIIQ', p['program'])
    yield f'program {a:016x}{b:016x} biggest {biggest} flags {flags}'
    files, modules = rows('QQIIIIII', p['files']), rows('QII', p['modules'])
    decls, types = rows('QQQIIIIIIQ', p['decls']), rows('IIIIII', p['types'])
    flat = {k: [x[0] for x in rows('I', p[k])] for k in ('module_imports', 'methods', 'holds', 'uses', 'file_uses')}
    members, imports = rows('IQ', p['members']), rows('Q', p['file_imports'])
    for i, m in enumerate(modules[:-1]):
        yield f'module {i} {m[0]:016x} imports {flat["module_imports"][m[1]:modules[i + 1][1]]}'
    typed = {t[0]: (t, types[i + 1]) for i, t in enumerate(types[:-1])}
    for i, f in enumerate(files[:-1]):
        after = files[i + 1]
        yield (f'file {i} who {f[0]:016x} rest {f[1]:016x} size {f[2]} module {f[3]} flags {f[6]} uses '
               f'{flat["file_uses"][f[5]:after[5]]} imports {[f"{x[0]:016x}" for x in imports[f[7]:after[7]]]}')
        for k in range(f[4], after[4]):
            name, head, body, start, brace, end, owner, said, first, _ = decls[k]
            uses = ' '.join(f'{u >> 3}:' + ''.join(c for n, c in enumerate('cvr') if u >> n & 1)
                            for u in flat['uses'][first:decls[k + 1][8]])
            yield (f'  {k} {KINDS[said & 7]} [{bits(said, FLAGS)}] {start}-{brace}-{end} name {name:016x} '
                   f'head {head:016x} body {body:016x} owner {"-" if owner == NONE else owner} uses {uses}').rstrip()
            if k in typed:
                t, n = typed[k]
                held = [(h >> 1, 'in' if h & 1 else 'by') for h in flat['holds'][t[4]:n[4]]]
                size = t[1] >> 24
                yield (f'      nature [{bits(t[1] & ~(31 << 17), NATURE)}] depth {t[1] >> 17 & 31} size {size} '
                       f'interfaces {t[2]:08x} methods {flat["methods"][t[3]:n[3]]} holds {" ".join(f"{r}:{how}" for r, how in held)}').rstrip()
                for m in members[t[5]:n[5]]:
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

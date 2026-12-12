#!/usr/bin/env python3
"""Keep reads of shared declarations visible to the checker and lowering.

Run with --write to migrate direct reads, then zig fmt the changed files. The
rewrite expects formatted Zig and the compiler's naming conventions. A slice
passed to a helper isn't a scan: rewrite the indexing inside the helper too.
"""
import argparse
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/(?:checker\.zig|checker/.*\.zig|core/.*\.zig|c_exports\.zig|facts\.zig|value_types\.zig)$'

# field -> indexed read, whole-table read, count. The type store also passes
# slices to helpers, which read them through infoAt / declAt below.
CHECKER = {
    'sigs': ('sigAt', 'allSigs', 'sigCount'),
    'consts.list': ('at', 'all', 'count'),
    'types()': ('typeAt', 'allTypes', None),
    'list.items': ('typeAt', 'allTypes', None),
}
LOWER = {
    'functions': ('functionAt', 'allFunctions', 'functionCount'),
    'types': ('typeAt', 'typeDecls', None),
}
# The lint also catches receivers not recognized by the rewrite. Ignore
# initializers, installing the constants, and unrelated argument/call lists.
FOR = r'(for \((?:[\w.]+(?:\(\))?, )*)'
MODULE = r'\b(?:module|m|checked\.\?)'
NOT_LIST = r'(?!\.(?:items|append\w*)\b|\()'
MODULE_READ = MODULE + r'\.(?:types|functions)\b' + NOT_LIST + r'|\.functions\['
CHECK = re.compile(MODULE_READ + r'|\.sigs\b(?! = )|consts\.list\b(?! = )|\.list\[|\.list\.items\b(?!\.len)|'
                   r'\.(?:types|typeSlice)\(\)\[|' + FOR + r'[\w.]+\.list(?=[,)])')
CORE = re.compile(MODULE_READ + r'|\.functions\b(?! = |\.get\()|\.types\[|\.typeDecls\(\)\[|'
                  + FOR + r'[\w.]+\.types(?=[,)])')
OTHER = re.compile(r'\b(?:ta\.list\[?|calls(?:\.\?)?\.list\.items|sel\.types\[)$')
# A type slice can be passed unchanged to another helper. At its use, match
# the declaration in the same function: `types` can also be argument types.
PARAM = re.compile(r'\b(\w+): \[\](?:const )?(?:@import\("types\.zig"\)\.|\w+\.)?TypeInfo\b(?!\.)')
DECL_PARAM = re.compile(r'\b(\w+): \[\](?:const )?(?:C\.)?TypeDecl\b(?!\.)')
CORE_TYPES = re.compile(r'\b(\w+): (?:\w+\.)?Types\b')
FN_PARAM = re.compile(r'\b(\w+): \[\](?:const )?C\.Function\b(?!\.)')
LOCAL = re.compile(r'(?:const|var) (\w+) = [\w.]+\.(?:types|typeSlice|allTypes)\(\)')
DECL_LOCAL = re.compile(r'(?:const|var) (\w+) = [\w.]+\.typeDecls\(\)')
FN_LOCAL = re.compile(r'(?:const|var) (\w+) = (?:\w+\.)*functions\.items;')


def end_index(text, start):
    depth = 1
    for i in range(start + 1, len(text)):
        depth += (text[i] == '[') - (text[i] == ']')
        if not depth:
            return i
    raise ValueError(f'unclosed index: {text[start:start + 80]}')


def indexed(text, pattern, replacement):
    # Work right to left so a nested subscript has already been converted.
    for match in reversed(list(pattern.finditer(text))):
        start, bracket = match.span()
        end = end_index(text, bracket)
        index = text[bracket + 1:end]
        if '..' in index:
            continue
        expr = replacement(match, index)
        if text[end + 1:end + 2] != '.':
            if text[start - 1] == '&':
                start -= 1
            else:
                expr += '.*'
        text = text[:start] + expr + text[end + 1:]
    return text


def fields(text, checker):
    for field, (at, walk, count) in (CHECKER | LOWER if checker else LOWER).items():
        if field not in text:
            continue
        if field == 'consts.list':
            receiver, name = r'\bconsts', 'list'
        elif field == 'list.items':
            receiver, name = r'\b(?!calls\b|w\.list\.items\.len)\w+', field
        else:
            receiver, name = (MODULE if field in LOWER else r'\b\w+'), field
        access = f'({receiver})\\.{re.escape(name)}' + ('' if name.endswith(')') else r'\b')
        if field in LOWER:
            access += NOT_LIST
        # Include the path before the receiver when removing an address-of.
        pattern = re.compile(r'\b((?:\w+\.)*)' + access + r'(?=\[)')
        text = indexed(text, pattern, lambda m, i: f'{m[1]}{m[2]}.{at}({i})')
        if count:
            text = re.sub(access + r'\.len\b', rf'\1.{count}()', text)
        if field in CHECKER and not count:
            text = re.sub(access + r'(?=\[)', rf'\1.{walk}()', text)
            if field == 'list.items':
                text = re.sub(access, r'\1.typeSlice()', text)
        else:
            text = re.sub(access + r'(?! = )', rf'\1.{walk}()', text)
    return text


def slice_reads(text, names, at, walk):
    if not names:
        return text
    name = '(' + '|'.join(map(re.escape, sorted(names))) + ')'
    pattern = re.compile(r'(?<![\w.])' + name + r'(?=\[)')
    text = indexed(text, pattern, lambda m, i: f'{at}({m[1]}, {i})')
    # After single-row reads, any remaining subscript here is a range.
    return re.sub(FOR + name + r'(?=[,)\[])', rf'\1{walk}(\2)', text)


def helpers(text, checker):
    if checker:
        text = re.sub(FOR + r'([\w.]+)\.(?:types|typeSlice)\(\)(?=[,)])', r'\1\2.allTypes()', text)
    text = re.sub(FOR + r'([\w.]+\.typeDecls\(\))(?=[,)\[])', r'\1allDecls(\2)', text)
    if not any(word in text for word in ('types[', 'infos[', 'TypeInfo', 'TypeDecl', 'Types',
                                         'functions.items', 'C.Function', 'typeDecls(')) and not LOCAL.search(text):
        return text
    # A local struct's methods can reuse a parameter name for unrelated
    # slices. Keep each method separate, without losing the outer slices.
    parts = re.split(r'(?m)(?=^ *(?:pub )?(?:inline )?fn \w+\()', text)
    outer = set()
    for n, part in enumerate(parts):
        decls = set(DECL_LOCAL.findall(part)) | set(DECL_PARAM.findall(part))
        if checker:
            names = set(LOCAL.findall(part)) | set(PARAM.findall(part))
            if part.startswith('        '):
                names.update(outer)
            else:
                outer = names.copy()
            names.update(('w.types', 's.infos'))
            part = slice_reads(part, names, 'infoAt', 'allInfos')
            # Before module assembly the function list is still growing.
            functions = set(FN_PARAM.findall(part)) | set(FN_LOCAL.findall(part))
            if 'functions[' in part:
                functions.add('functions')
            if 'functions.items' in part:
                functions.update(re.findall(r'\b(?:\w+\.)*functions\.items\b', part))
            part = slice_reads(part, functions, 'C.functionRow', 'C.functionRows')
            if 's.types[' in part:
                decls.add('s.types')
        else:
            decls.update(CORE_TYPES.findall(part))
            decls.update(('types', 'b.types'))
        parts[n] = slice_reads(part, decls, 'declAt', 'allDecls')
    return ''.join(parts)


def rewrite(text, checker, path):
    text = helpers(fields(text, checker), checker)
    for fn in ('infoAt', 'allInfos', 'declAt', 'allDecls'):
        if f'{fn}(' in text and f'const {fn} =' not in text:
            source = 'checker/tables.zig' if fn in ('infoAt', 'allInfos') else 'checked.zig'
            import_path = os.path.relpath(ROOT / 'src' / source, path.parent)
            pos = re.search(r'(?m)^(?:pub )?(?:const|fn) ', text).start()
            text = text[:pos] + f'const {fn} = @import("{import_path}").{fn};\n' + text[pos:]
    return text


def findings(text, checker):
    for m in (CHECK if checker else CORE).finditer(text):
        prefix = text[text.rfind('\n', 0, m.start()) + 1:m.start()]
        if '//' not in prefix and not OTHER.search(prefix + m[0]):
            yield text.count('\n', 0, m.start()) + 1, m[0]
    fixed = helpers(text, checker)
    if fixed != text:
        for i, (before, after) in enumerate(zip(text.splitlines(), fixed.splitlines()), 1):
            if before != after:
                yield i, before.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--write', action='store_true')
    args = parser.parse_args()
    failed = False
    for path in (ROOT / 'src').rglob('*.zig'):
        name = path.relative_to(ROOT).as_posix()
        if not re.fullmatch(READS, name) or name == 'src/checker/tables.zig':
            continue
        checker = name.startswith('src/checker')
        text = path.read_text()
        if args.write:
            new = rewrite(text, checker, path)
            if new != text:
                path.write_text(new)
                print(name)
            continue
        for line, read in findings(text, checker):
            print(f'{name}:{line}: direct table read {read}: use the declaration accessor', file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == '__main__':
    sys.exit(main())

#!/usr/bin/env python3
"""Keep reads of shared declarations visible to the checker and lowering.

Run with --write to migrate indexed reads, then zig fmt the changed files.
The rewrite expects formatted Zig and the compiler's naming conventions.
Migrate walks by hand: a logical range can span both runs of a table.
"""
import argparse
import os
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/(?:checker\.zig|checker/.*\.zig|core/.*\.zig|driver/(?:route|plan_receipt)\.zig|c_exports\.zig|facts\.zig|value_types\.zig)$'

# Field -> single-row accessor. A view can be passed unchanged to a helper.
CHECKER = {'sigs': 'sigAt', 'consts.list': 'at', 'types()': 'typeAt', 'list.items': 'typeAt'}
LOWER = {'functions': 'functionAt', 'types': 'typeAt'}
# The lint also catches receivers not recognized by the rewrite. Ignore
# initializers, installing the constants, and unrelated argument/call lists.
FOR = r'(for \((?:[\w.]+(?:\(\))?, )*)'
MODULE = r'\b(?:module|m|checked\.\?)'
NOT_LIST = r'(?!\.(?:items|append\w*)\b|\()'
MODULE_READ = MODULE + r'\.(?:types|functions)\b' + NOT_LIST + r'|\.functions\['
# Direct indexing, slicing and iteration of either run bypass the read
# hook, as do lookups in a sparse overlay. allTypes() already notes a scan.
INDEX = r'\[(?![^\]\n]*\.\.)'
DIRECT = (MODULE_READ + r'|\.frozen\[|(?<!\.allTypes\(\))\.local\[|\.local\.items\b'
          + r'|\.(?:frozen|signatureRows\(\))\.(?:get\(|all\(|ptr\[)'
          + r'|\.changed(?:\.\?)?\.(?:get\w*|contains|iterator|valueIterator|values)\('
          + r'|\.typeDecls\(\)\[|' + FOR + r'[\w.]+\.typeDecls\(\)(?=[,)])'
          + '|' + FOR + r'[\w.]+(?:\(\))?(?<!\.allTypes\(\))\.(?:frozen|local)(?=[,)])')
CHECK = re.compile(DIRECT + r'|\.sigs\b(?! = )|consts\.list\b(?! = )|\.list\[|\.list\.items\b(?!\.len)|'
                   r'\.(?:types|typeSlice)\(\)\[|' + FOR + r'[\w.]+\.(?:types|typeSlice)\(\)(?=[,)])|' + FOR + r'[\w.]+\.list(?=[,)])')
CORE = re.compile(DIRECT + r'|\.functions\b(?! = |\.get\(|\.local = )|\.types\[|'
                  + FOR + r'[\w.]+\.types(?=[,)])')
OTHER = re.compile(r'\b(?:ta\.list\[?|calls(?:\.\?)?\.list\.items|sel\.types\[)$')
# A type slice can be passed unchanged to another helper. At its use, match
# the declaration in the same function: `types` can also be argument types.
PARAM = re.compile(r'\b(\w+): (?:(?:\w+\.)?Infos|\[\](?:const )?(?:@import\("types\.zig"\)\.|\w+\.)?TypeInfo)\b(?!\.)')
DECL_PARAM = re.compile(r'\b(\w+): (?:(?:C\.)?Decls|\[\](?:const )?(?:C\.)?TypeDecl)\b(?!\.)')
CORE_TYPES = re.compile(r'\b(\w+): (?:\w+\.)?Types\b')
FN_PARAM = re.compile(r'\b(\w+): (?:\*(?:const )?C\.Functions|\[\](?:const )?C\.Function)\b(?!\.)')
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
    for field, at in (CHECKER | LOWER if checker else LOWER).items():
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
    return text


def views(text, checker):
    # A local struct's methods can reuse a parameter name for unrelated
    # slices. Keep each method separate, without losing the outer slices.
    parts = re.split(r'(?m)(?=^ *(?:pub )?(?:inline )?fn \w+\()', text)
    outer = set()
    for part in parts:
        groups = {}
        decls = set(DECL_LOCAL.findall(part)) | set(DECL_PARAM.findall(part))
        if checker:
            names = set(LOCAL.findall(part)) | set(PARAM.findall(part))
            if part.startswith('        '):
                names.update(outer)
            else:
                outer = names.copy()
            names.update(('w.types', 's.infos'))
            groups['infoAt'] = names
            # Before module assembly the function list is still growing.
            functions = set(FN_PARAM.findall(part)) | set(FN_LOCAL.findall(part))
            if 'functions[' in part:
                functions.add('functions')
            if 'functions.items' in part:
                functions.update(re.findall(r'\b(?:\w+\.)*functions\.items\b', part))
            groups['C.functionRow'] = functions
            if 's.types[' in part:
                decls.add('s.types')
        else:
            decls.update(CORE_TYPES.findall(part))
            decls.update(('types', 'b.types'))
        groups['declAt'] = decls
        yield part, {at: '(' + '|'.join(map(re.escape, sorted(names))) + ')'
                     for at, names in groups.items() if names}


def rewrite(text, checker, path):
    parts = []
    for part, groups in views(fields(text, checker), checker):
        for at, name in groups.items():
            pattern = re.compile(r'(?<![\w.])' + name + r'(?=\[)')
            part = indexed(part, pattern, lambda m, i: f'{at}({m[1]}, {i})')
        parts.append(part)
    text = ''.join(parts)
    for fn in ('infoAt', 'declAt'):
        if f'{fn}(' in text and f'const {fn} =' not in text:
            source = 'checker/tables.zig' if fn == 'infoAt' else 'checked.zig'
            import_path = os.path.relpath(ROOT / 'src' / source, path.parent)
            pos = re.search(r'(?m)^(?:pub )?(?:const|fn) ', text).start()
            text = text[:pos] + f'const {fn} = @import("{import_path}").{fn};\n' + text[pos:]
    return text


def findings(text, checker):
    for m in (CHECK if checker else CORE).finditer(text):
        prefix = text[text.rfind('\n', 0, m.start()) + 1:m.start()]
        if '//' not in prefix and not OTHER.search(prefix + m[0]):
            yield text.count('\n', 0, m.start()) + 1, m[0]
    line = 1
    for part, groups in views(text, checker):
        for name in groups.values():
            pattern = r'(?<![\w.])' + name + INDEX + '|' + FOR + name + r'(?=[,)\[])'
            for match in re.finditer(pattern, part):
                yield line + part.count('\n', 0, match.start()), match[0]
        line += part.count('\n')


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

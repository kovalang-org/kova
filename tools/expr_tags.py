"""One image byte per checked expression kind and recognized std function."""
import hashlib
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/(?:tables/expr_tags|seam/checked_write|checked/std_functions|checker/std_declarations)\.kova$'


def tag_table(path, kind, name):
    source = (ROOT / 'src' / path).read_text()
    enum, table = re.sub(r'//.*', '', source).split(f'pub const {name}:')
    variants = re.findall(r'\w+', enum.split('{', 1)[1])
    tags = re.findall(rf'{kind}\.(\w+)', table.split('=', 1)[1].split(']', 1)[0])
    if variants != tags or len(tags) > 256:
        raise SystemExit(f'{path}: list each {kind} once in {name}, in declaration order, within one byte')
    return tags


def main():
    functions = tag_table('checked/std_functions.kova', 'StdFn', 'STD_FUNCTIONS')
    declarations = (ROOT / 'src/checker/std_declarations.kova').read_text()
    entries = re.findall(r'names->add\("(.*?)", checked::StdFn\.(\w+)\)', declarations)
    if [role for _, role in entries] != functions[1:] or len({key for key, _ in entries}) != len(entries):
        raise SystemExit('std_declarations.kova: name each special function once, in STD_FUNCTIONS order')
    tags = tag_table('tables/expr_tags.kova', 'ExprTag', 'EXPR_TAGS')
    # Pin the original byte assignments without a third list. Appending leaves this prefix alone.
    original = '15190b69625e6d1a0a546bf26183dbdc8c2b689e3f79b31c40d37877fef599d3'
    if hashlib.sha256(' '.join(tags[:76]).encode()).hexdigest() != original:
        raise SystemExit('expr_tags.kova: append new tags after Anon; changing existing bytes breaks installed images')
    writer = (ROOT / 'src/seam/checked_write.kova').read_text()
    if sorted(re.findall(r'->expr_tag\(tables::ExprTag\.(\w+)\)', writer)) != sorted(tags):
        raise SystemExit('checked_write.kova: write each ExprTag exactly once, only for expression kinds')


if __name__ == '__main__':
    main()

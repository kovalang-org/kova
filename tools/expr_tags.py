"""The checked writer must have one byte for every ExprTag, including kinds absent from std."""
import hashlib
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/(?:tables/expr_tags|seam/checked_write)\.kova$'


def main():
    source = (ROOT / 'src/tables/expr_tags.kova').read_text()
    enum, table = re.sub(r'//.*', '', source).split('pub const EXPR_TAGS:')
    variants = re.findall(r'\w+', enum.split('{', 1)[1])
    tags = re.findall(r'ExprTag\.(\w+)', table)
    if variants != tags or len(tags) > 256:
        raise SystemExit('expr_tags.kova: list each ExprTag once in EXPR_TAGS, in declaration order, within one byte')
    # Pin the original byte assignments without a third list. Appending leaves this prefix alone.
    original = '15190b69625e6d1a0a546bf26183dbdc8c2b689e3f79b31c40d37877fef599d3'
    if hashlib.sha256(' '.join(tags[:76]).encode()).hexdigest() != original:
        raise SystemExit('expr_tags.kova: append new tags after Anon; changing existing bytes breaks installed images')
    writer = (ROOT / 'src/seam/checked_write.kova').read_text()
    if sorted(re.findall(r'->expr_tag\(tables::ExprTag\.(\w+)\)', writer)) != sorted(tags):
        raise SystemExit('checked_write.kova: write each ExprTag exactly once, only for expression kinds')


if __name__ == '__main__':
    main()

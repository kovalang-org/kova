"""Keep the compiler's C interface out of the generated namespace (c_build/side_objects.kova)."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
READS = r'(?:[^/]+\.h|(?:src|cmd)/.*\.(?:h|inc|kova))$'


def check(path, text, pattern):
    if match := re.search(pattern, text, re.M):
        line = text.count('\n', 0, match.start()) + 1
        raise SystemExit(f'{path}:{line}: `{match[1]}` in the compiler’s C interface starts with kova_, '
                         'so development builds cannot reuse code. Use kovac_ instead.')


def main():
    # A macro, typedef or tag counts too. Follow local includes, not host.c's private OS and runtime headers.
    pending = [ROOT / 'c.h']
    seen = set()
    while pending:
        path = pending.pop().resolve()
        if path in seen:
            continue
        seen.add(path)
        text = re.sub(r'//[^\n]*|/\*.*?\*/', lambda m: ' ' + '\n' * m[0].count('\n'), path.read_text(), flags=re.S)
        if path == ROOT / 'src/c_table/reader.h':
            # The reader's names are macros only for the duration of its include.
            header = (ROOT / 'src/host/kova_cread.h').read_text()
            names = sorted(set(re.findall(r'\bkova_\w+', header)))
            expected = [*(f'#define {name} kovac_{name.removeprefix("kova_")}' for name in names),
                        '#include "../host/kova_cread.h"', *(f'#undef {name}' for name in names)]
            if text.strip().splitlines() != expected:
                raise SystemExit('src/c_table/reader.h: map the reader names only around its include:\n'
                                 + '\n'.join(expected))
            continue
        for name in re.findall(r'^\s*#\s*include\s*"([^"]+)"', text, re.M):
            included = (path.parent / name).resolve()
            if not re.match(READS, included.relative_to(ROOT).as_posix()):
                raise SystemExit(f'{included}: add to READS in tools/compiler_c_names.py so edits run this lint')
            pending.append(included)
        check(path.relative_to(ROOT), re.sub(r'"(?:\\.|[^"\\])*"', '', text), r'\b(kova_\w*)')
    for directory in ('src', 'cmd'):
        for path in (ROOT / directory).rglob('*.kova'):
            check(path.relative_to(ROOT), path.read_text(), r'^[ \t]*(?:pub\s+)?export\s+c\s+fn\s+(kova_\w*)')


if __name__ == '__main__':
    main()

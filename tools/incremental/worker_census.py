"""Check the worker's packed names against the texts sent to it."""

from collections import Counter, defaultdict
from itertools import accumulate

from .name_census import scan


def offsets(text):
    lines = text.split('\n')
    starts = list(accumulate((len(line.encode()) + 1 for line in lines), initial=0))

    def at(line, column):
        part = lines[line]
        if part.isascii():
            return starts[line] + column
        prefix = part.encode('utf-16-le')[:2 * column].decode('utf-16-le')
        return starts[line] + len(prefix.encode())

    return at


def worker(opened, answer, stopped=False):
    texts = {f['path']: f['text'].encode() for f in opened if f['path'].endswith('.kova')}
    positions = {f['path']: offsets(f['text']) for f in opened if f['path'] in texts}
    if not texts:
        return 'no sources'
    names = answer['names']
    counts = defaultdict(Counter)
    # Invalid syntax can leave a whole body unread. Still check every returned
    # range and destination, and count absent and unresolved names separately.
    clean = not stopped and not any(not d['warning'] for d in answer['errors'])
    remaining = set(texts)
    declared, reached = set(), set()
    for file in names['files']:
        path = file['path']
        remaining.remove(path)
        # The worker answers for every open file. Only selected files have names.
        platform = answer.get('platform')
        words = path.rsplit('/', 1)[-1].removesuffix('.kova').removesuffix('.test').split('.')[1:]
        if clean and platform and words and not {platform, platform.split('-')[0]}.intersection(words):
            if file['names']:
                raise ValueError(f'{path}: names outside {platform}')
            continue
        at = positions[path]
        table = {}
        end = 0
        for row in file['names']:
            first, last = at(*row[:2]), at(*row[2:4])
            role, decl, ty = row[4:]
            if first < end or first >= last or role not in (0, 1, 2) or (not role and (decl or ty)):
                raise ValueError(f'{path}: inconsistent row {row}')
            end = last
            target = None
            if role == 1:
                if not decl:
                    raise ValueError(f'{path}: declaration without a target: {row}')
                declared.add(decl)
            if decl:
                d = names['declarations'][decl - 1]
                if d['source'] is not None:
                    dest = names['sources'][d['source']]['path']
                    if dest in texts:
                        reached.add(decl)
                        pos = positions[dest]
                        span = d['range']
                        target = texts[dest][pos(*span[:2]):pos(*span[2:])]
                        if role == 1 and (dest != path or span != row[:4]):
                            raise ValueError(f'{path}: declaration points elsewhere: {row}')
            table[first] = last, not role, target
        scan(path, texts[path], table, counts, complete=clean)
    if clean and reached - declared:
        missing = names['declarations'][min(reached - declared) - 1]
        raise ValueError(f'missing declaration row for {missing}')
    if remaining:
        raise ValueError(f'no answer for {sorted(remaining)}')
    return ('clean' if clean else 'invalid') + ' ' + str(dict(counts['total']))

"""From samples by address to the profile that a release build of the compiler reads.

The compiler writes the map of its blocks (KOVA_INTERNAL_BLOCK_MAP) and reads the profile
(KOVA_INTERNAL_LAYOUT_PROFILE); src/mir/layout_profile.kova describes both. The profile has a line for each function
that ran, in the order to lay them out, with the blocks of it that ran; all other blocks leave the function.
"""
import bisect
import collections
import subprocess
from typing import NamedTuple

HEAD = 'kova layout profile 1'
WHOLE = '0' * 16  # the hash of a function that is listed for its place alone
# The most code put together by who calls whom: what a few dozen pages hold.
CLUSTER = 64 << 10


class Span(NamedTuple):
    start: int
    end: int
    symbol: str
    block: int


def read_map(path):
    """{symbol: (hash, [(block, start, end)])}"""
    functions = {}
    for line in path.read_text().splitlines():
        fields = line.split('\t')
        if len(fields) == 4:
            rows = []
            if fields[2] != fields[3]:
                raise ValueError(f'{path}: {fields[0]} is split; record a compiler built without a profile')
            functions[fields[0]] = fields[1], rows
        else:
            rows.append(tuple(map(int, fields)))
    return functions


class Code:
    """The blocks of a compiler's own functions by address. One without rows in the map is one block, 0."""

    def __init__(self, kova, functions):
        found = []
        for line in subprocess.check_output(['nm', '-S', '--defined-only', kova], text=True).splitlines():
            fields = line.split(' ', 3)
            if len(fields) == 4 and fields[2] in 'tT':
                found.append((int(fields[0], 16), int(fields[1], 16), fields[3]))
        found.sort()
        own = [at for at, _, name in found if '::' in name]
        self.functions, self.starts, self.spans = functions, {}, []
        for at, size, name in found:
            if not own[0] <= at <= own[-1] or name in self.starts:
                continue
            self.starts[name] = at
            rows = [row for row in functions.get(name, ('', ()))[1] if row[1] < row[2]] or [(0, 0, size)]
            for i, (block, start, end) in enumerate(rows):
                self.spans.append(Span(at + (start if i else 0), at + end, name, block))
        self.spans.sort()
        self.keys = [span.start for span in self.spans]
        self.end = self.spans[-1].end
        self.at_start = {at: name for name, at in self.starts.items()}

    def at(self, address):
        i = bisect.bisect_right(self.keys, address) - 1
        return i if i >= 0 and address < self.spans[i].end else None

    def weigh(self, lines, branches):
        """What ran, of address pairs with weights: {symbol: {block: weight}} and {(caller, callee): weight}."""
        change = [0.0] * (len(self.spans) + 1)
        for (start, end), n in lines.items():
            i, j = self.at(start), self.at(end)
            # A line of code doesn't leave its function; one that seems to has lost a branch.
            if i is not None and j is not None and self.spans[i].symbol == self.spans[j].symbol:
                change[i] += n
                change[j + 1] -= n
        ran, now = {}, 0.0
        for span, by in zip(self.spans, change):
            now += by
            if now > 1e-6:
                blocks = ran.setdefault(span.symbol, {})
                blocks[span.block] = max(blocks.get(span.block, 0), now)
        calls = collections.Counter()
        for (source, target), n in branches.items():
            if target in self.at_start and (i := self.at(source)) is not None:
                if self.spans[i].symbol != self.at_start[target]:
                    calls[self.spans[i].symbol, self.at_start[target]] += n
        return ran, calls

    def size(self, symbol, blocks):
        rows = self.functions.get(symbol, ('', ()))[1]
        if not rows:
            return self.spans[self.at(self.starts[symbol])].end - self.starts[symbol]
        return sum(end - start for block, start, end in rows if block in blocks)


def order(ran, calls, size):
    """The functions, each behind the one that calls it most where that keeps clusters small, the densest first."""
    heat = {f: sum(blocks.values()) for f, blocks in ran.items()}
    callers = collections.defaultdict(collections.Counter)
    for (a, b), n in calls.items():
        if a in ran and b in ran:
            callers[b][a] += n
    of = {f: [f] for f in ran}
    for f in sorted(ran, key=lambda f: (-heat[f] / size[f], f)):
        if not callers[f]:
            continue
        caller, n = max(callers[f].items(), key=lambda one: (one[1], one[0]))
        front, back = of[caller], of[f]
        if (front is back or back[0] != f or n * 10 < sum(callers[f].values())
                or sum(size[g] for g in front) + sum(size[g] for g in back) > CLUSTER):
            continue
        front += back
        for g in back:
            of[g] = front
    clusters = {id(c): c for c in of.values()}.values()
    return [f for c in sorted(clusters, key=lambda c: (-sum(heat[g] for g in c) / sum(size[g] for g in c), c[0]))
            for f in c]


def ranges(blocks):
    out = []
    for block in sorted(blocks):
        if out and out[-1][1] == block - 1:
            out[-1][1] = block
        else:
            out.append([block, block])
    return ','.join(str(a) if a == b else f'{a}-{b}' for a, b in out)


def profile(code, ran, calls, stages):
    """The profile's text. STAGES are blocks that ran, {symbol: blocks} each: a function goes where the first stage that
    has it is laid out, so that a command touches few pages of what only later ones run."""
    hot = {f: {0, *ran.get(f, ())} for f in ran}
    parts, placed = [], set()
    for stage in stages:
        for f, blocks in stage.items():
            hot.setdefault(f, {0}).update(blocks)
        parts.append({f: ran.get(f, {}) for f in sorted(stage) if f not in placed})
        placed |= stage.keys()
    size = {f: max(1, code.size(f, hot[f])) for f in hot}
    lines = [HEAD]
    for f in (f for part in parts for f in order(part, calls, size)):
        known = code.functions.get(f)
        lines.append(f'{f}\t{known[0]}\t{ranges(hot[f])}' if known and known[1] else f'{f}\t{WHOLE}\t0')
    return '\n'.join(lines) + '\n'


def read_profile(text):
    """{symbol: (hash, blocks)}"""
    head, *lines = text.splitlines()
    if head != HEAD:
        raise ValueError(f'not a layout profile: {head[:80]}')
    out = {}
    for line in lines:
        symbol, hashed, blocks = line.split('\t')
        bounds = (part.split('-') for part in blocks.split(','))
        out[symbol] = hashed, {n for b in bounds for n in range(int(b[0]), int(b[-1]) + 1)}
    return out

"""Read KOVA_CHECKER_DIFF. Body keys are locations, not unique instance IDs."""

from collections import Counter
from dataclasses import dataclass, field
import re


VERDICTS = ('accept', 'refuse', 'decline')
# Both refuse. `later`: the first shown error is identical, others differ. `wording`: the first
# has the same code, place and severity in other words, whatever follows.
REVIEWED = ('later', 'wording')
DIFFERENCES = ('unsafe', 'output', 'diagnostic', 'verdict', 'state', *REVIEWED)
UNION_CODES = {'borrowed', 'same-place', 'same-value', 'loop-change', 'moved'}
# First codes that pass as `wording` only where listed. The compiler records them as `diagnostic`.
LISTED_ONLY = {
    ('type-mismatch', 'maybe-null'),
    ('optional-value', 'maybe-null'),
    ('result-value', 'maybe-error'),
}
ACCEPTED = 'reference accepted: '
STRATA = ('easy', 'small', 'shallow', 'deep')


@dataclass(frozen=True)
class Record:
    key: str
    kind: str
    detail: str
    uses: int
    actions: int
    depth: int
    reason: int
    family: str

    @property
    def location(self):
        name, start, end = self.key.rsplit(':', 2)
        return name, int(start), int(end)

    @property
    def stratum(self):
        if self.actions <= 16:
            return 'easy'
        if self.uses <= 256:
            return 'small'
        return 'deep' if self.depth >= 12 else 'shallow'


def read(path):
    with path.open(encoding='utf8') as stream:
        for number, line in enumerate(stream, 1):
            try:
                key, kind, detail, uses, actions, depth, reason, family = line.removesuffix('\n').split('\t')
                if (not line.endswith('\n') or not re.fullmatch(r'.+:[0-9]+:[0-9]+', key)
                        or not re.fullmatch('[a-z][a-z0-9-]*', family)
                        or not all(re.fullmatch('[0-9]+', n) for n in (uses, actions, depth, reason))):
                    raise ValueError('invalid fields')
                if kind == 'body':
                    if detail not in VERDICTS or (int(reason) != 0) != (detail == 'decline'):
                        raise ValueError('invalid verdict or reason')
                elif kind != 'trap' and kind not in DIFFERENCES:
                    raise ValueError('unknown difference')
                yield Record(key, kind, detail, int(uses), int(actions), int(depth), int(reason), family)
            except ValueError as error:
                raise ValueError(f'{path}:{number}: {error}: {line!r}') from error


def codes(record):
    """The reference's and the candidate's report names for a difference that a list may allow."""
    if record.kind in REVIEWED:
        old, new = record.detail.split(' -> ')
        return record.kind, old, new
    if record.kind == 'diagnostic' and ' -> ' in record.detail:
        old, new = record.detail.split(' -> ')
        if (old.split(',')[0], new.split(',')[0]) in LISTED_ONLY:
            return 'wording', old, new
    if record.kind == 'verdict' and record.detail.startswith(ACCEPTED):
        new = record.detail.removeprefix(ACCEPTED)
        if new and set(new.split(',')) <= UNION_CODES:
            return 'union', 'accept', new
    if record.kind == 'output' and record.detail.startswith('wire '):
        # Pinned to the exact bytes: another difference in the same body is a new row.
        return 'union', 'accept', record.detail
    return None


class Allowed:
    """Reviewed differences, one exact row each. A row that no longer occurs is an error too."""

    def __init__(self, later=None, union=None, wording=None):
        self.rows = {}
        self.seen = set()
        self.ran = set()
        self.blocks = []
        self.edits = {}
        self.unlisted = {}
        for name, path in (('later', later), ('union', union), ('wording', wording)):
            if path is None:
                continue
            lines = path.read_text(encoding='utf8').splitlines()
            if not lines or lines[0].split('\t')[:3] != ['case', 'mode', 'path:span']:
                raise ValueError(f'{path}: missing header')
            for number, line in enumerate(lines[1:], 2):
                fields = line.split('\t')
                if len(fields) != 6 or not all(f.strip() for f in fields):
                    raise ValueError(f'{path}:{number}: want six nonempty fields')
                row = (name, *fields[:5])
                if row in self.rows:
                    raise ValueError(f'{path}:{number}: repeated row')
                self.rows[row] = fields[5]

    def filter(self, case, mode, path):
        """Yield the records of one log that are not allowed."""
        self.ran.add((case, mode))
        texts = {}
        reports = path.with_name(path.name + '.reports')
        if reports.exists():
            for block in re.split('(?m)^=== ', reports.read_text(encoding='utf8'))[1:]:
                key = re.match('(.+?:[0-9]+:[0-9]+) ', block)[1]
                texts.setdefault(key, []).append(block)
        edits = path.with_name(path.name + '.edits')
        if edits.exists():
            for line in edits.read_text(encoding='utf8').splitlines():
                key, code, source, file, start, end, text = line.split('\t')
                text = re.sub(r'\\(.)', lambda m: {'n': '\n', 't': '\t', 'r': '\r'}.get(m[1], m[1]), text)
                # A body checked twice repeats its rows; the pieces of one edit are distinct.
                pieces = self.edits.setdefault((case, mode, key, code, source), {})
                pieces[file, int(start), int(end), text] = None
        shown = set()
        for r in read(path):
            found = codes(r)
            if found is None:
                yield r
                continue
            kind, old, new = found
            row = kind, case, mode, r.key, old, new
            listed = row in self.rows
            if row not in shown:
                shown.add(row)
                state = ('listed: ' + self.rows[row] if listed else
                         'NOT APPROVED, needs a decision' if r.kind == 'diagnostic' else 'NOT LISTED')
                body = '\n'.join(dict.fromkeys(texts.get(r.key, ['no reports recorded\n'])))
                self.blocks.append(f'##### {case} {mode} {kind} {state}\n{body}')
            if listed:
                self.seen.add(row)
            else:
                if r.kind != 'diagnostic':
                    self.unlisted[row] = None
                yield r

    def stale(self):
        return [row for row in self.rows if row not in self.seen and row[1:3] in self.ran]

    def finish(self, out, complete):
        """Write what a reviewer reads; return the number of stale rows."""
        (out / 'reviewed.txt').write_text('\n'.join(self.blocks), encoding='utf8')
        with (out / 'unlisted.tsv').open('w', encoding='utf8') as file:
            for kind, *row in self.unlisted:
                print(*row, kind, sep='\t', file=file)
        stale = [r for r in self.rows if r not in self.seen] if complete else self.stale()
        for row in stale:
            print('STALE', *row, sep='\t')
        print('listed differences:', len(self.seen), 'seen;', len(self.unlisted), 'not listed;', len(stale), 'stale')
        return len(stale)


@dataclass
class Summary:
    jobs: Counter = field(default_factory=Counter)
    uses: Counter = field(default_factory=Counter)
    differences: Counter = field(default_factory=Counter)
    reasons: Counter = field(default_factory=Counter)
    traps: Counter = field(default_factory=Counter)

    def add(self, group, case, records):
        for r in records:
            if r.kind == 'trap':
                self.traps[group, r.family, r.reason] += 1
                self.traps[group, 'all', 0] += 1
                continue
            if r.kind != 'body':
                self.differences[r.kind, r.family, case] += 1
                continue
            for label in ('all', r.stratum, 'family:' + r.family):
                key = group, label, r.detail
                self.jobs[key] += 1
                self.uses[key] += r.uses
            if r.reason:
                self.reasons[group, r.family, r.reason, 'jobs'] += 1
                self.reasons[group, r.family, r.reason, 'uses'] += r.uses

    def report(self):
        print('group stratum/family   jobs accept/refuse/decline   uses accept/refuse/decline   handled uses')
        for group, label in sorted({(g, s) for g, s, _ in self.jobs}):
            jobs, uses = ([c[group, label, v] for v in VERDICTS] for c in (self.jobs, self.uses))
            share = f'{sum(uses[:2]) / sum(uses):.2%}' if sum(uses) else '-'
            print(group, label, '/'.join(map(str, jobs)), '/'.join(map(str, uses)), share)
        print('first decline: group family reason jobs uses')
        for (group, family, reason, unit), count in self.reasons.most_common():
            if unit == 'uses':
                print(group, family, reason, self.reasons[group, family, reason, 'jobs'], count)
        for (group, family, reason), count in self.traps.most_common():
            print('trap', group, family, reason, count)
        totals = Counter()
        for (kind, family, case), count in sorted(self.differences.items()):
            print(kind, family, case, count)
            totals[kind] += count
        print('differences:', *(f'{k}={totals[k]}' for k in DIFFERENCES), flush=True)

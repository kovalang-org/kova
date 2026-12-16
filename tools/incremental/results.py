"""Run the compiler once per tree and image form. Compare by key, not by body name."""
from dataclasses import dataclass, field
import os
from pathlib import Path
import subprocess
import tempfile


# Package world hits of every dump, from any thread.
observed = []


@dataclass(frozen=True)
class Row:
    name: str
    parts: tuple
    diagnostics: int = 0
    edits: int = 0

    @property
    def publish(self):
        return not (self.diagnostics or self.edits)

    def changed(self, other):
        if self.parts[0] == other.parts[0]:
            return ''
        if len(self.parts) == 1:
            return 'check'
        return ','.join(label for label, a, b in zip(('code', 'data', 'fixups', 'pc'),
                                                      self.parts[1:], other.parts[1:]) if a != b)


@dataclass(frozen=True)
class Dump:
    rows: dict
    image: str | None
    warnings: tuple
    # Package world hits, summaries and fragments: under verification, each
    # one compared with a fresh result. Not a result, so not compared.
    world_hits: int = field(default=0, compare=False)


def dump(kova, pkg, form, *options, clean=True, std=None):
    """Input is disposable: development builds may format it or insert local types."""
    with tempfile.TemporaryDirectory() as folder:
        out = Path(folder) / 'results'
        # Compare freshly computed results, not the same cached result on both sides.
        env = dict(os.environ, KOVA_INTERNAL_RESULT_HASHES=str(out), KOVA_INTERNAL_RESULT_HASHES_ONLY='1',
                   KOVA_INTERNAL_CONTAIN='1', KOVA_CACHE_VERIFY='1')
        if std:
            env['KOVA_INTERNAL_STD'] = str(std)
        p = subprocess.run([kova, form, '.', *options], cwd=pkg, env=env, capture_output=True, timeout=120)
        log = (p.stdout + p.stderr).decode(errors='replace')
        if p.returncode not in (0, 1) or clean and p.returncode or not out.exists():
            raise RuntimeError(f'{pkg}: {form} exited {p.returncode}\n{log[:1200]}')
        rows = {}
        warnings = []
        image = None
        reads = None
        world_hits = 0
        for line in out.read_text().splitlines():
            kind, *fields = line.split('\t')
            if kind == 'check':
                module, file, name, key, digest, diagnostics, edits = fields
                row = Row(f'{module}/{file}:{name}', (digest,), int(diagnostics), int(edits))
            elif kind == 'frag':
                image, symbol, key, digest, code, data, fixups, pc = fields
                row = Row(symbol, (digest, code, data, fixups, pc))
            elif kind == 'global':
                warnings.append(fields[0])
                continue
            elif kind == 'contain':
                reads, outside = map(int, fields)
                if outside:
                    raise RuntimeError(f'{form}: {outside} reads outside body keys')
                continue
            elif kind == 'world':
                world_hits += int(fields[1]) + int(fields[2])
                continue
            elif kind in ('cpu', 'diagnostic', 'store', 'frag-order'):
                # Emission positions are not per-body results; edits can move a fragment.
                continue
            else:
                raise RuntimeError(f'{form}: {line}')
            if key in rows and rows[key] != row:
                raise RuntimeError(f'{form}: conflicting rows for {key}: {rows[key]} and {row}')
            rows[key] = row
        if reads is None or (image and not reads):
            raise RuntimeError(f'{form}: missing declaration-read audit')
        # Renaming or deleting main can leave a valid dependency-only library.
        # Still compare its checks. Never accept a missing image on the baseline.
        library = not clean and form == 'build' and 'is used through `[deps]`; nothing to build' in log
        if not p.returncode and (not rows or form != 'check' and not image and not library):
            raise RuntimeError(f'{form}: no results\n{log[:1200]}')
        observed.append(world_hits)
        return Dump(rows, image, tuple(warnings), world_hits)


def compare(left, right):
    stale = []
    hits = 0
    for key in left.rows.keys() & right.rows.keys():
        a, b = left.rows[key], right.rows[key]
        # Either side could have been built first. Neither errors nor pending edits publish.
        if not (a.publish or b.publish):
            continue
        hits += 1
        if parts := a.changed(b):
            stale.append(f'{a.name}: {parts}')
    return hits, sorted(stale)

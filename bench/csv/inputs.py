"""Build large streams from two small upstream samples and two pairs of rows."""
import csv
import hashlib
import io
from pathlib import Path
import subprocess
import tarfile

OUT = Path('out')
BASE = 'https://raw.githubusercontent.com/BurntSushi/rust-csv/05612e87e6e92910d40d7214b70952b8434fef9b/examples/data/bench/'
HEADER = ['id', 'status', 'name', 'note', 'unit', 'amount']
PAIRS = {
    'short': (4_000_000, ['1', 'a', 'X', 'y', 'z', '7'], ['2', 'b', 'Y', 'x', 'w', '-3']),
    'quoted': (800_000,
               ['123', 'paid "yes"', 'Lee, Jo', 'the "blue", not the red', '12"', '42'],
               ['456', 'due "now"', 'Ng, Amy', 'say "hello"\nto Fred', '6"', '-9']),
}
FILTER = {'cities': ('Country', 'us'), 'nfl': ('off', 'NE'),
          'short': ('status', 'a'), 'quoted': ('status', 'paid "yes"')}


def fetch(name, url, digest):
    path = OUT / name
    if not path.exists():
        subprocess.run(['curl', '-fsSL', '--remove-on-error', '--retry', '3', url, '-o', path], check=True)
    if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
        raise ValueError(f'bad checksum: {path}')
    return path


def sources():
    for name in ('cities', 'nfl'):
        sample(name)
    for repo, tag, digest in [
        ('liquidaty/zsv', 'v1.4.4', '99486b6901d6b576bf15afceb0bcc888ceeb3f555a6d489547eefe67eff52079'),
        ('peymanmortazavi/csv-zero', 'v0.5.0', '84f6c5e8716d681ed6385df596a4350d7c1725995ae155e78e7a3d911ba794d2'),
    ]:
        name = repo.split('/')[1]
        archive = fetch(name + '.tgz', f'https://codeload.github.com/{repo}/tar.gz/refs/tags/{tag}', digest)
        with tarfile.open(archive) as tar:
            tar.extractall(OUT, filter='data')


def sample(name):
    if name == 'cities':
        path = fetch('worldcitiespop.source', BASE + 'worldcitiespop.csv',
                     'f41fdd110e2e8adc42e6e4c91ea9b26d73190c915018422f482c3c223b9a6560')
        header, *rows = path.read_bytes().splitlines(keepends=True)
        return header, b''.join(r for r in rows if b'"' not in r), 128
    if name == 'nfl':
        path = fetch('nfl.source', BASE + 'nfl.csv',
                     'f19c3fc40ba0ba279a6e9dd84d275729cc71cb529ff39c2a864939f084b9aaad')
        header, _, data = path.read_bytes().partition(b'\n')
        return header + b'\n', data, 96
    pairs, a, b = PAIRS[name]
    buf = io.StringIO()
    csv.writer(buf, lineterminator='\n').writerows([HEADER, a, b])
    header, _, data = buf.getvalue().encode().partition(b'\n')
    return header + b'\n', data, pairs


def numeric(name, row):
    if name == 'cities':
        return int(row[4] or 0) + int(float(row[5]) * 1000)
    if name == 'nfl':
        return int(row[10]) + int(row[11])
    return int(row[0]) + int(row[5])


def prepare(name):
    header, data, repeats = sample(name)
    names, *rows = csv.reader(io.StringIO((header + data).decode()), strict=True)
    column, value = FILTER[name]
    col = names.index(column)
    fields = sum(map(len, rows)) * repeats
    # One delimiter or LF per field; embedded newlines belong to raw cells.
    lengths = {
        'zsv-fast': len(data) * repeats - fields,
        'Sep': sum(len(c.encode('utf-16-le')) // 2 for r in rows for c in r) * repeats,
        'bytes': sum(len(c.encode()) for r in rows for c in r) * repeats,
    }
    matches = sum(r[col] == value for r in rows) * repeats
    total = sum(numeric(name, r) for r in rows) * repeats
    path = OUT / (name + '.csv')
    with path.open('wb') as file:
        file.write(header)
        block = min(repeats, max(1, 2**20 // len(data)))
        chunk = data * block
        for _ in range(repeats // block):
            file.write(chunk)
        file.write(data * (repeats % block))
    with path.open('rb') as file:
        digest = hashlib.file_digest(file, 'sha256').hexdigest()
    if digest != SHA256[name]:
        raise ValueError(f"bad checksum: {path}")
    return path, digest, len(rows) * repeats, fields, lengths, matches, total


SHA256 = {
    'cities': '2a69e7418e99bab018fe56aa5e9f5b6009ea87dfadd43b9d954e5e412691f054',
    'nfl': '5c24398c001012dc924eedc95784a0af7cbdfc940bf2181af8815bd46cf5fc09',
    'short': 'fe9caac68632396e718b52ead87c5258cd6aee558064f98d3516520e394a4e42',
    'quoted': '59d29bdcc55ae98aafea7f4eecc4b5066592831cde09c4bb1eeb314a6405a9d8',
}

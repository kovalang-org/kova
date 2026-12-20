"""File-at-a-time parser/formatter adapter over the batched check protocol."""

from collections import Counter
import json
import os
import re

from compare import Skip

SOURCE = 'input.kova'
COMPANION = 'input.test.kova'
VARIANTS = ('original', 'untidy', 'second pass')
HEADER = re.compile(r'(?m)^(\S[^\n]*?):\d+:\d+: (error|warning)\[([^\]\n]+)\]: ')
SUMMARY = re.compile(r'(?m)^\d+ (?:errors?(?:, \d+ warnings?)?|warnings?)\n\Z')
COMPANION_REFUSAL = (
    f'{COMPANION}:1:8: error[standalone-c]: a standalone file cannot import `c`\n'
    '    import c\n'
    '           ^\n'
    "  fix: move it into the package's `cmd/<name>/` to use its `c.h`, "
    'or run `kova init` to make a package with its own `c.h`\n\n'
)


def diagnostic_count(kinds):
    counts = Counter(kinds)
    return ', '.join(f'{n} {kind}{"s" if n != 1 else ""}'
                     for kind in ('error', 'warning') if (n := counts[kind])) + '\n'


def diagnostics(row):
    text = row['output']
    headers = list(HEADER.finditer(text))
    summary = SUMMARY.search(text)
    if (not headers or not summary or row['status'] != 1
            or text[:headers[0].start()] not in ('', f'formatted  {SOURCE}\n')
            or summary[0] != diagnostic_count(m[2] for m in headers)
            or [m[3] for m in headers if m[2] == 'error'] != row['codes']
            or any(m[1] not in (SOURCE, COMPANION) for m in headers)
            or [(m[2], m[3]) for m in headers if m[1] == COMPANION] != [('error', 'standalone-c')]):
        raise ValueError(f'unexpected check adapter result: {row!r}')
    # The synthetic companion's import stops check before inferred-type edits.
    # Standalone C refusal is a package-selection diagnostic, not a parse error;
    # files taken out of C packages can have it too. Rebuild the parse count.
    blocks, kinds = [], []
    for i, header in enumerate(headers):
        end = headers[i + 1].start() if i + 1 < len(headers) else summary.start()
        block = text[header.start():end]
        if header[1] == COMPANION:
            if block != COMPANION_REFUSAL:
                raise ValueError(f'unexpected synthetic import diagnostic: {block!r}')
        elif (header[2], header[3]) != ('error', 'standalone-c'):
            blocks.append(block)
            kinds.append(header[2])
    return (''.join(blocks) + diagnostic_count(kinds)).encode() if blocks else b''


def untidy(text):
    newline = b'\r\n' if b'\r\n' in text else b'\n'
    # Do not change indent inside multiline strings or touch syntactic tokens.
    text = re.sub(rb'(?m)^([ \t]*[^ \t\r\n])', rb'   \1', text, count=1)
    return newline * 2 + text


def observe(run, workspace, entries, formatter=None):
    """Return separate original, untidy and idempotence input observations."""
    for i in range(len(entries)):
        folder = workspace / str(i)
        folder.mkdir()
        companion = folder / COMPANION
        companion.write_bytes(b'import c\n')
        os.utime(companion, (0, 0))

    def call(inputs):
        paths = [workspace / str(i) / SOURCE for i in inputs]
        for path, data in zip(paths, inputs.values()):
            path.write_bytes(data)
            os.utime(path, (0, 0))
        if not paths:
            return {}
        if formatter is None:
            done = run('check', '--internal-check-batch', *(str(path.relative_to(workspace)) for path in paths),
                       stdin=b'\n' * len(paths))
            if done.returncode or done.stderr:
                raise ValueError(f'check adapter exited {done.returncode}: {done.stderr!r}')
            rows = [json.loads(line) for line in done.stdout.splitlines()]
            if [row['index'] for row in rows] != list(range(len(paths))):
                raise ValueError('check adapter returned incomplete or unordered results')
            parsed = [diagnostics(row) for row in rows]
            return {i: {'exit': int(bool(diag)), 'diagnostics': diag, 'source': path.read_bytes()}
                    for i, diag, path in zip(inputs, parsed, paths)}
        results = {}
        for i, path in zip(inputs, paths):
            done = run(SOURCE, cwd=path.parent, program=formatter)
            results[i] = {'exit': done.returncode, 'diagnostics': done.stderr,
                          'source': done.stdout if done.returncode == 0 else path.read_bytes()}
            if done.returncode != 0 and done.stdout:
                results[i]['unexpected stdout'] = done.stdout
        return results

    original = call(dict(enumerate(entries)))
    messy = call({i: untidy(entries[i]) for i, rows in original.items() if rows['exit'] == 0})
    second = call({i: rows['source'] for i, rows in messy.items() if rows['exit'] == 0})
    results = {}
    for i in range(len(entries)):
        results[i, 'original'] = original[i]
        results[i, 'untidy'] = messy.get(i, Skip('original rejected by parser/formatter'))
        if i in second and second[i] != messy[i]:
            raise ValueError(f'input {i}: formatter changed its result on the second pass')
        results[i, 'second pass'] = second.get(i, Skip('no successful untidy formatting'))
    return results

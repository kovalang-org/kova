"""Format files one at a time: as given, with untidy layout, and a second time."""

import re

from compare import Skip

SOURCE = 'input.kova'


def untidy(text):
    newline = b'\r\n' if b'\r\n' in text else b'\n'
    # Do not change indent inside multiline strings or touch syntactic tokens.
    text = re.sub(rb'(?m)^([ \t]*[^ \t\r\n])', rb'   \1', text, count=1)
    return newline * 2 + text


def observe(run, workspace, entries, formatter):
    """Return separate original, untidy and idempotence input observations."""
    for i in range(len(entries)):
        (workspace / str(i)).mkdir()

    def call(inputs):
        paths = [workspace / str(i) / SOURCE for i in inputs]
        for path, data in zip(paths, inputs.values()):
            path.write_bytes(data)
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

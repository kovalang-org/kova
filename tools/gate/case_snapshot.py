"""Case oracles: diagnostics, panic traces and formatter rewrites."""

import difflib
import re


def compare(label, wanted, actual):
    if wanted == actual:
        return
    diff = difflib.diff_bytes(difflib.unified_diff, wanted.splitlines(True), actual.splitlines(True),
                              label.encode(), b'actual')
    raise ValueError(b''.join(diff).decode(errors='replace'))


def matches(wanted, actual):
    if wanted == actual:
        return True
    # Only the depth of an already repeated stack overflow frame can vary.
    prefix = None
    panic_stream = False
    left, right = wanted.split(b'\n'), actual.split(b'\n')
    if len(left) != len(right):
        return False
    for want, got in zip(left, right):
        if prefix and want.startswith(prefix) and got.startswith(prefix):
            frame = want[len(prefix):]
            if frame.startswith(b'  in '):
                if want == got:
                    continue
                before, _, count = frame.rpartition(' × '.encode())
                other, _, seen = got[len(prefix):].rpartition(' × '.encode())
                if not (before == other and re.fullmatch(rb'  in [^ ]+ .*[^ ]:\d+:\d+', before)
                        and count.isdigit() and seen.isdigit() and min(int(count), int(seen)) >= 2):
                    return False
                continue
            if want == got and frame.startswith('  … '.encode()):
                continue
        prefix = None
        if want != got:
            return False
        if not want.startswith(b'| '):
            panic_stream = want in (b'stderr:', b'terminal:')
        for start in (b'      ', b'| '):
            if (panic_stream or start != b'| ') and want.rpartition(b' at ')[0] == start + b'panic: stack overflow':
                prefix = start
    return True


ERROR = re.compile(rb'^[^ \n]+:\d+:\d+: error\[', re.M)


def without_io_notes(text):
    # Both diagnostics and quoted program stderr can contain several notes.
    text = re.sub(rb'^(?P<quote>\| |)note\[threaded-io\]: [^\n]*\n?(?:(?P=quote)  [^\n]*\n?){0,9}',
                  b'', text, flags=re.M)
    return re.sub(rb'^stderr:\n(?!\| )', b'', text, flags=re.M)


def check_kind(name, output):
    if name.startswith(('dev_', 'fmt_')):
        return
    if bool(ERROR.search(output)) != name.startswith('err_'):
        raise ValueError('only an err_ case should have compile errors')
    if name.startswith('err_'):
        return
    if not ran_tests(output):
        last = output.rstrip(b'\n').rpartition(b'\n')[2]
        raise ValueError(f'expected at least one test and a valid summary, got {last!r}')


def ran_tests(output):
    last = output.rstrip(b'\n').rpartition(b'\n')[2]
    full = re.fullmatch(rb'(\d+) (tests?): (\d+) passed, (\d+) failed', last)
    if full and (full[2] == b'test') == (int(full[1]) == 1) and int(full[1]) == int(full[3]) + int(full[4]) > 0:
        return True
    part = re.fullmatch(rb'(\d+) of (\d+) tests \(.*\): (\d+) passed(?:, ([1-9]\d*) failed)?', last)
    return part is not None and 0 < int(part[1]) <= int(part[2]) and int(part[1]) == int(part[3]) + int(part[4] or 0)


def last_line(text):
    return text.rstrip(b'\n').rpartition(b'\n')[2]


def default_result(section):
    shown, _, status = section.rstrip(b'\n').rpartition(b'\n')
    if not status.startswith(b'exit: '):
        raise ValueError('snapshot first section must end with `exit: `')
    return last_line(shown.partition(b'\n\nfix of ')[0]), status[6:]


def runtime_snapshot(text):
    return re.split(rb'\n(?:doc:\n|format: )', text, maxsplit=1)[0]


def sections(text):
    return re.split(rb'(?=\n(?:test: |run: |library: |fix of ))', text)


def rejected_run(section):
    return section.endswith(b'\nexit: 1\n') and any(
        line.startswith(b'| ') and (line.startswith(b'| error: ') or ERROR.match(line[2:]))
        for line in section.split(b'\n'))


def executable(case):
    # Decide from the base snapshot, before selecting an override. A rejected run
    # shows compiler diagnostics, not program execution.
    for section in sections(runtime_snapshot((case / 'expected.txt').read_bytes())):
        if section.startswith(b'\nrun: '):
            if not rejected_run(section):
                return True
        elif section.startswith(b'\nlibrary: '):
            if b'\nhost:\n' in section:
                return True
        elif ran_tests(section.rpartition(b'\nexit: ')[0]):
            return True
    return False


# Accept only the known GCC/Clang presentations preceding these Kova errors.
SOURCE_ERROR = (b'this file is not finished', b'#error this file is not finished')
C_ERRORS = {
    'err_c_compiler': [(b'c.h:4:2', (b'"this header is not finished"', b'#error "this header is not finished"')),
                       (b'rough@1.0.0-c.h.check.c:4:26', (b'attempt to use a poisoned identifier',
                                                       b"attempt to use poisoned 'labs'", b'attempt to use poisoned "labs"'))],
    'err_c_source': [(b'vendor/broken.c:2:2', SOURCE_ERROR)],
    'err_c_source_dep': [(b'rough@1.0.0/vendor/rough.c:2:2', SOURCE_ERROR)],
    'err_deps_indirect_c': [(b'rough@1.0.0/vendor/rough.c:2:2', SOURCE_ERROR)],
}


def diagnostics(name, output, default):
    rest = output
    normalized = b''
    for location, causes in C_ERRORS.get(name, ()):
        block, _, rest = rest.partition(b'\n\n')
        lines = block.split(b'\n')
        allowed = {b'1 error generated.'}
        kind = b'c-source'
        if name == 'err_c_compiler':
            kind = b'c-header'
            dep = location.startswith(b'rough')
            include = b'In file included from ' + (b'rough@1.0.0-' if dep else b'') + b'c.h.check.c:2:'
            allowed.add(include)
            if dep:
                allowed.add(b'rough@1.0.0/c.h:2:20: note: poisoned here')
            if lines[0] == include:
                lines.pop(0)
        if lines and lines.pop(0) in [location + b': error: ' + cause for cause in causes]:
            while lines and (lines[0] in allowed or re.match(rb'^ +\d* * \| ', lines[0])):
                lines.pop(0)
            if lines and ERROR.match(lines[0]) and b': error[' + kind + b']: ' in lines[0]:
                normalized += (b'C compiler error: ' + location + b': ' + causes[0] + b'\n'
                               + b'\n'.join(lines) + b'\n\n')
                continue
        if default:
            raise ValueError(f'expected forwarded C compiler error: {block!r}')
        return output
    return normalized + rest


def without_traces(text):
    """`text` without what differs between a development and a release build: the traces of a panic and of an error, the
    place of a stack overflow and of a use of freed memory, which a release build doesn't know, the lines that say `kova`
    formatted a source, which it does as it builds, and the flag of a command that runs a test again."""
    for pattern, kept in (
            (rb'^(?:formatted|typed|marked|added)  .*\n', b''),
            (rb'^(    replay: <kova> test) --release', rb'\1'),
            (r'^(?:\| |      )  (?:in .+ (?:\S+:\d+:\d+|\(unknown\)|\(no call yet\))(?: × \d+)?|… \d+ frames?(?: in std)?)\n'.encode(), b''),
            (rb'^(?:\| |      )?error trace:\n', b''),
            (rb'^(?:\| |      )?  (?:\S+:\d+:\d+ in .* \([^()]*\)|\.\.\. \d+ sites? omitted)\n', b''),
            (rb'(panic: stack overflow) (?:in .* \(a development build names the line\)|at \S+:\d+:\d+)$', rb'\1'),
            (rb'(panic: read or write of freed memory \(.*\)) at (?:\(unknown\)|\S+:\d+:\d+)$', rb'\1')):
        text = re.sub(pattern, kept, text, flags=re.M)
    return text


def hunks(before, after):
    """Two context lines; align code ahead of blank lines, delete before inserting on ties."""
    a, b = [text.removesuffix(b'\n').split(b'\n') if text else [] for text in (before, after)]
    m, n = len(a), len(b)
    weight = [[0] * (n + 1) for _ in range(m + 1)]
    for i in reversed(range(m)):
        points = m + n + 1 if a[i].strip(b' \t\r') else 1
        for j in reversed(range(n)):
            weight[i][j] = (weight[i+1][j+1] + points if a[i] == b[j]
                            else max(weight[i+1][j], weight[i][j+1]))
    rows = []
    i = j = 0
    while i < m or j < n:
        if i < m and j < n and a[i] == b[j]:
            rows.append((i+1, ' ', a[i]))
            i += 1
            j += 1
        elif i < m and (j == n or weight[i+1][j] >= weight[i][j+1]):
            rows.append((i+1, '-', a[i]))
            i += 1
        else:
            rows.append(('', '+', b[j]))
            j += 1
    last = None
    shown = bytearray()
    for k, (number, mark, text) in enumerate(rows):
        if all(sign == ' ' for _, sign, _ in rows[max(0, k-2):k+3]):
            continue
        if last is not None and last + 1 != k:
            shown.extend(b'    ...\n')
        last = k
        shown.extend(f'    {number:>{len(str(m))}} {mark} |'.encode() + (b' ' if text else b'') + text + b'\n')
    return bytes(shown) or b'    (only the line endings differ)\n'

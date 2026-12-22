#!/usr/bin/env python3
"""Compare two KOVA_INTERNAL_CORE_GRAPHS receipts.

Import differences(before: bytes, after: bytes) -> list[str]. Empty means
equal; malformed input raises ValueError. CLI exits 0/1/2 (equal/different/bad input).
"""

import argparse
from itertools import zip_longest
from pathlib import Path
import re
from struct import unpack_from
import sys

KEY = ('package', 'file', 'start', 'end', 'role', 'instantiation')
DIGEST = re.compile('[a-f0-9]{32}')
HEX = re.compile('(?:[a-f0-9]{2})+')
LANE = ('target', 'action', 'route', 'tier', 'snapshot', 'convention', 'trace',
        'checks', 'sanitizer', 'opt-config')
FIELDS = ('lanes', 'ops', 'blocks', 'slots', 'sites', 'constants', 'abi', 'status')


def check_key(key: tuple) -> None:
    _, pkg, path, start, end, role, inst = key
    if (not HEX.fullmatch(pkg) or not HEX.fullmatch(path) or not role
            or not 0 <= int(start) <= int(end)
            or (inst not in ('ordinary', 'template')
                and not (inst.startswith('concrete') and HEX.fullmatch(inst[len('concrete'):])))):
        raise ValueError(f'invalid key: {key!r}')


def describe_body(key: tuple) -> str:
    lane, pkg, file, start, end, role, instantiation = key
    text = lambda value: bytes.fromhex(value).decode('utf-8', 'backslashreplace')
    if instantiation.startswith('concrete'):
        instantiation = 'concrete ' + repr(text(instantiation[len('concrete'):]))
    return f'lane {lane} {text(pkg)}:{text(file)}[{start},{end}) {role} {instantiation}'


def body_key(lane, cols):
    body, variant = tuple(cols[:len(KEY)]), cols[len(KEY)]
    if body[:2] == ('-', '-'):
        scope, sep, spelling = variant.partition(':')
        if body[2:] != ('0', '0', 'generated', 'ordinary') or not (
                sep and HEX.fullmatch(scope) and HEX.fullmatch(spelling)):
            raise ValueError(f'invalid generated body: {cols!r}')
    else:
        check_key((lane, *body))
        if not variant:
            raise ValueError(f'missing body variant: {cols!r}')
    return (*body, variant)


def describe(lane, key):
    *body, variant = key
    if body[:2] == ['-', '-']:
        scope, spelling = (bytes.fromhex(x).decode('utf-8', 'backslashreplace')
                           for x in variant.split(':'))
        return f'lane {lane} generated {scope}:{spelling}'
    return f'{describe_body((lane, *body))} variant {variant}'


def read(data: bytes) -> list[tuple]:
    lines = data.decode('utf-8').split('\n')[:-1]
    if not data.endswith(b'\n') or not lines or lines[0] != 'core-graphs\t1':
        raise ValueError('missing core-graphs version 1 header or final newline')
    lanes = []
    header = None
    for i, line in enumerate(lines[1:], 1):
        kind, *cols = line.split('\t')
        if kind == 'end' and cols == [str(len(lanes))] and i == len(lines) - 1 and header is None:
            return lanes
        number = len(lanes)
        if not cols or cols[0] != str(number):
            raise ValueError(f'invalid lane: {line!r}')
        if kind == 'lane' and header is None and len(cols) == len(LANE) + 1:
            header, graphs, tape, order = cols[1:], {}, [], []
            continue
        if header is None or len(cols) < 2 or cols[1] != str(len(order)):
            raise ValueError(f'invalid row ordinal: {line!r}')
        if kind == 'end-lane' and len(cols) == 2:
            lanes.append((header, graphs, tape, order))
            header = None
            continue
        vals = cols[2:]
        if kind == 'graph' and len(vals) == len(KEY) + 2 + len(FIELDS):
            stage, status, *hashes = vals[len(KEY) + 1:]
            key = (*body_key(number, vals), stage)
            if key in graphs or not stage or status not in ('verified', 'unchecked', 'edited', 'unchanged', 'skipped'):
                raise ValueError(f'invalid or duplicate graph: {describe(number, key[:-1])} stage {stage}')
            if not all(DIGEST.fullmatch(h) for h in hashes):
                raise ValueError(f'invalid graph digest: {line!r}')
            graphs[key] = (*hashes, status)
            order.append((kind, key))
        elif kind == 'entry' and len(vals) == len(KEY) + 3 and DIGEST.fullmatch(vals[-1]):
            key = body_key(number, vals[1:-1])
            tape.append((kind, f'{vals[0]} {describe(number, key)}', vals[-1]))
            order.append((kind, len(tape) - 1))
        elif kind not in ('graph', 'entry', 'end-lane', 'end', 'lane') and len(vals) == 1 and vals[0]:
            tape.append((kind, '', vals[0]))
            order.append((kind, len(tape) - 1))
        else:
            raise ValueError(f'invalid row: {line!r}')
    raise ValueError('incomplete core-graphs receipt')


def field_diff(labels, before, after):
    for field, x, y in zip(labels, before, after):
        if x != y:
            return f'{field}: {x} != {y}'
    return None


def differences(before: bytes, after: bytes) -> list[str]:
    """Name the first differing field per body and stage, and the first tape difference per lane."""
    result = []
    for lane, (a, b) in enumerate(zip_longest(read(before), read(after))):
        if a is None or b is None:
            result.append(f'lane {lane}: missing on {"left" if a is None else "right"}')
            continue
        ha, ga, ta, oa = a
        hb, gb, tb, ob = b
        if delta := field_diff(LANE, ha, hb):
            result.append(f'lane {lane}: {delta}')
        for key in dict.fromkeys((*ga, *gb)):
            name = f'{describe(lane, key[:-1])} stage {key[-1]}'
            if key not in ga or key not in gb:
                result.append(f'{name}: missing on {"left" if key not in ga else "right"}')
            elif delta := field_diff(FIELDS, ga[key], gb[key]):
                result.append(f'{name}: {delta}')
        for ordinal, (x, y) in enumerate(zip_longest(ta, tb)):
            if x != y:
                result.append(f'lane {lane} tape {ordinal}: {x} != {y}')
                break
        else:
            if ga.keys() == gb.keys() and oa != ob:
                i, x, y = next((i, x, y) for i, (x, y) in enumerate(zip(oa, ob)) if x != y)
                result.append(f'lane {lane} row {i} order: {x} != {y}')
    return result



LANE_ORDINAL = 0xFFFFFFFF
VERIFIED, GRAPH, VALUE = range(3)


def raw_frames(data):
    """Yield each frame's join key, kind, part bytes (graph or value) and index bytes."""
    data = memoryview(data)
    if data[:4] != b'CGI3':
        raise ValueError('missing CGI3 header')
    offset = 4
    while offset + 4 <= len(data):
        size, = unpack_from('<I', data, offset)
        offset += 4
        if size == 0 and offset == len(data):
            return
        end = offset + size
        if size < 16 or end > len(data):
            break
        lane, ordinal, kind, part_size = unpack_from('<4I', data, offset)
        start = offset + 16
        split = start + part_size
        if kind > VALUE or split > end or (split < end) != (kind == VERIFIED) or (kind == VERIFIED and not part_size):
            break
        yield (lane, ordinal), kind, (data[start:split], data[split:end])
        offset = end
    raise ValueError(f'incomplete CGI3 frame at offset {offset}')


def row_differences(receipt, before, after):
    """Compare raw bytes; require a frame for every graph row and the lane headers."""
    names, need = {}, set()
    for lane, (_, _, tape, order) in enumerate(read(receipt)):
        names[lane, LANE_ORDINAL] = (VALUE, f'lane {lane} header')
        need.add((lane, LANE_ORDINAL))
        for ordinal, (kind, key) in enumerate(order):
            if kind == 'graph':
                names[lane, ordinal] = (VERIFIED if key[-1] == 'pre-opt' else GRAPH,
                                        f'{describe(lane, key[:-1])} stage {key[-1]}')
                need.add((lane, ordinal))
            else:
                names[lane, ordinal] = (VALUE, f'lane {lane} row {ordinal} {kind}')
    if not any(kind == VERIFIED for kind, _ in names.values()):
        raise ValueError('no pre-opt graphs in receipt')
    seen = set()
    for left, right in zip_longest(raw_frames(before), raw_frames(after)):
        if left is None or right is None:
            raise ValueError(f'raw frame count differs: {"left" if left is None else "right"} ends first')
        if left[:2] != right[:2]:
            return [f'frame {left[0]} kind {left[1]} != frame {right[0]} kind {right[1]}']
        row, kind, sections = left
        if names.get(row, (None,))[0] != kind or row in seen:
            raise ValueError(f'frame {row} kind {kind} does not match the receipt')
        seen.add(row)
        name = names[row][1]
        for section, a, b in zip(('graph' if kind != VALUE else 'value', 'index'), sections, right[2]):
            if a != b:
                first, (x, y) = next((i, pair) for i, pair in enumerate(zip_longest(a, b))
                                      if pair[0] != pair[1])
                return [f'{name}: {section} byte {first}: {x} != {y}']
    if missing := sorted(need - seen):
        raise ValueError(f'no raw frame for {names[missing[0]][1]}')
    return []

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--rows-for', type=Path, metavar='TSV',
                        help='compare CGI3 row files, keyed by this core graph receipt')
    parser.add_argument('before', type=Path)
    parser.add_argument('after', type=Path)
    args = parser.parse_args()
    try:
        before, after = args.before.read_bytes(), args.after.read_bytes()
        if args.rows_for:
            diff = row_differences(args.rows_for.read_bytes(), before, after)
        else:
            diff = differences(before, after)
    except (OSError, ValueError) as err:
        print(err, file=sys.stderr)
        return 2
    print('\n'.join(diff), end='\n' if diff else '')
    return bool(diff)


if __name__ == '__main__':
    sys.exit(main())

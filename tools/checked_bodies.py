#!/usr/bin/env python3
"""Compare two KOVA_INTERNAL_CHECKED_BODIES receipts.

Import differences(before: bytes, after: bytes) -> list[str], or run this
script with two receipt paths. Empty means equal; malformed input raises
ValueError. The CLI exits 0 for equality, 1 for differences, 2 for bad input.
"""

import argparse
from pathlib import Path
import re
import sys


KEY = ('package', 'file', 'start', 'end', 'role', 'instantiation')
FIELDS = ('status', 'types', 'nodes', 'occurrences', 'edges', 'facts', 'edits')
LANE = ('target', 'purpose', 'emit', 'roots', 'every', 'snapshot',
        'expected', 'trees', 'skipped', 'duplicates', 'unkeyed',
        'missing bodies', 'expected events', 'missing events')
EVENTS = {
    'discover': {'discovered', 'linked'},
    'resolve': {'walked', 'cached', 'refused'},
    'publish': {'published'},
    'types_published': {'published'},
    'replay': {'reconstructed'},
}
WORLDS = {'exact', 'carried', 'new', 'store'}
CACHE_STEPS = {'lookup', 'record', 'publish', 'contain'}
DIGEST = re.compile('[a-f0-9]{32}')
HEX = re.compile('(?:[a-f0-9]{2})+')
STATUS = {'deferred', 'bodyless', 'incomplete', 'checked', 'validated',
          'specialized', 'summary', 'replayed', 'linked', 'refused'}


def check_key(key: tuple) -> None:
    _, pkg, path, start, end, role, inst = key
    if (not HEX.fullmatch(pkg) or not HEX.fullmatch(path) or not role
            or not 0 <= int(start) <= int(end)
            or (inst not in ('ordinary', 'template')
                and not (inst.startswith('concrete') and HEX.fullmatch(inst[len('concrete'):])))):
        raise ValueError(f'invalid key: {key!r}')


def read(data: bytes) -> tuple[dict, dict, dict]:
    lanes, bodies, events, _ = read_all(data)
    return lanes, bodies, events


def read_all(data: bytes) -> tuple[dict, dict, dict, dict]:
    """Also return the summary-store rows: (lane, 'world') and (lane, sequence)."""
    lines = data.decode('ascii').splitlines()
    if not lines or lines[0] != 'checked-bodies\t3':
        raise ValueError('missing checked-bodies version 3 header')
    lanes, bodies, events, cache = {}, {}, {}, {}
    counts = {}
    for line in lines[1:]:
        kind, _, rest = line.partition('\t')
        lane, *cols = rest.split('\t')
        number = int(lane)
        if kind == 'lane' and len(cols) == len(LANE) and number == len(lanes):
            lanes[number] = cols
            counts[number] = [0, 0, 0]
        elif kind == 'body' and len(cols) == len(KEY) + len(FIELDS) and number in lanes:
            key = (number, *cols[:len(KEY)])
            fields = cols[len(KEY):]
            check_key(key)
            if key in bodies:
                raise ValueError(f'duplicate body: {describe(key)}')
            if any(h != '-' and not DIGEST.fullmatch(h) for h in fields[1:]):
                raise ValueError(f'invalid digest: {describe(key)}')
            status, types, nodes, occurrences, edges, facts, _ = fields
            if status not in STATUS:
                raise ValueError(f'invalid status: {describe(key)}')
            if ((types == '-') != (nodes == '-') or (nodes == '-') != (edges == '-')
                    or (occurrences == '-') != (facts == '-') or (nodes == '-' and facts != '-')):
                raise ValueError(f'partial tree digest: {describe(key)}')
            bodies[key] = fields
            counts[number][0] += 1
            counts[number][1] += fields[1] != '-'
        elif kind == 'event' and len(cols) == 1 + len(KEY) + 3 and number in lanes:
            seq = int(cols[0])
            if seq != counts[number][2]:
                raise ValueError(f'out-of-order event in lane {number}: {seq}')
            key = (number, *cols[1:1 + len(KEY)])
            check_key(key)
            phase, outcome, digest = cols[-3:]
            has_digest = phase == 'resolve' and outcome != 'refused'
            if (outcome not in EVENTS.get(phase, ())
                    or (not DIGEST.fullmatch(digest) if has_digest else digest != '-')):
                raise ValueError(f'invalid event: {line!r}')
            events[number, seq] = [describe(key), phase, outcome, digest]
            counts[number][2] += 1
        elif kind == 'world' and len(cols) == 1 and cols[0] in WORLDS and number in lanes and (number, -1) not in cache:
            cache[number, -1] = ['-', 'world', cols[0]]
            counts[number].append(0)
        elif kind == 'cache' and len(cols) == 1 + len(KEY) + 2 and (number, -1) in cache:
            seq = int(cols[0])
            if seq != counts[number][3]:
                raise ValueError(f'out-of-order cache row in lane {number}: {seq}')
            key = (number, *cols[1:1 + len(KEY)])
            step, outcome = cols[-2:]
            unkeyed = key[1:] == ('-', '-', '0', '0', '-', '-')
            if not unkeyed:
                check_key(key)
            if step.partition(':')[0] not in CACHE_STEPS or not outcome:
                raise ValueError(f'invalid cache row: {line!r}')
            cache[number, seq] = [f'lane {number} unkeyed' if unkeyed else describe(key), step, outcome]
            counts[number][3] += 1
        else:
            raise ValueError(f'invalid row: {line!r}')
    for number, values in lanes.items():
        expected, trees, skipped, duplicates, unkeyed, missing_bodies, admitted, missing_events = map(int, values[-8:])
        if ([expected, trees, admitted - missing_events] != counts[number][:3]
                or trees + skipped != expected or not 0 <= missing_bodies <= skipped
                or min(duplicates, unkeyed, missing_events) < 0):
            raise ValueError(f'bad coverage counts in lane {number}')
    return lanes, bodies, events, cache


def describe(key: tuple) -> str:
    lane, pkg, file, start, end, role, instantiation = key
    text = lambda value: bytes.fromhex(value).decode('utf-8', 'backslashreplace')
    if instantiation.startswith('concrete'):
        instantiation = 'concrete ' + repr(text(instantiation[len('concrete'):]))
    return f'lane {lane} {text(pkg)}:{text(file)}[{start},{end}) {role} {instantiation}'


def differences(before: bytes, after: bytes) -> list[str]:
    """Return the first differing field per matched row, plus missing rows."""
    left_lanes, left, left_events, left_cache = read_all(before)
    right_lanes, right, right_events, right_cache = read_all(after)

    def event_name(key):
        body, phase, _, _ = (left_events if key in left_events else right_events)[key]
        return f'{body} event {key[1]} ({phase})'
    result = []
    for a, b, labels, name in ((left_lanes, right_lanes, LANE, lambda i: f'lane {i}'),
                                (left, right, FIELDS, describe),
                                (left_events, right_events, ('body', 'phase', 'outcome', 'resolution'), event_name),
                                (left_cache, right_cache, ('body', 'step', 'outcome'), lambda key: f'lane {key[0]} cache {key[1]}')):
        for key in sorted(a.keys() | b.keys()):
            if key not in a:
                result.append(f'{name(key)}: missing on left')
            elif key not in b:
                result.append(f'{name(key)}: missing on right')
            else:
                for label, x, y in zip(labels, a[key], b[key]):
                    if x != y:
                        result.append(f'{name(key)}: {label}: {x} != {y}')
                        break
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('before', type=Path)
    parser.add_argument('after', type=Path)
    args = parser.parse_args()
    try:
        diff = differences(args.before.read_bytes(), args.after.read_bytes())
    except (OSError, ValueError) as err:
        print(err, file=sys.stderr)
        return 2
    print('\n'.join(diff), end='\n' if diff else '')
    return bool(diff)


if __name__ == '__main__':
    sys.exit(main())

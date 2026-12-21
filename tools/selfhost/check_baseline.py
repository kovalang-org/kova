"""Read the reviewed Linux x86-64 check results. No compiler, cache or update path."""

from collections import defaultdict
import csv
from dataclasses import dataclass
import hashlib
import json
import lzma
import os
from pathlib import Path
import stat

import baseline
import check_contract as contract
import oracle
from routing import command_ratchet


DATA = Path(__file__).with_suffix('')
INDEX = '7f00309079a68472fe6772dea0912edb76ff85a0150cb694f93cc246e3f846cc'
SOURCE = {
    'compiler': 'e4e18aa4ceab7c8965857f347d4d39dd93968df1d316c9dc782e8038a97e0cc8',
    'runner': '2c5be1248b62e57bceb6edc9a06988005efb4966f671f50fb8583b9c606ac85d',
    'runtime': 'c53e07c134237b9a499eba5d542f6387b1b268e8a8b1a5cc7b8c76a195a1a0da',
    'recorder': '5510cf7eb135a644013f917af9d29d139a8243db3e0908026bf2587241ba7bd0',
    'commands': ['check', 'build', 'run', 'test'],
    'umask': '022',
}
BINDINGS = {
    'setup': '15550b86526837f333f46bbb6ec50bb9389e21c82c10764319a602dc3cd520dd',
    'sidecars': 'c02687a5f1ee8e9153d66bb5cd30c275d126b167868a0f6881dcfa5ce78ea2d7',
    'schema': '50bec79018836200ade0c29c464d88b6a790e09bb161683419dff243ebf84047',
}


@dataclass(frozen=True)
class Case:
    required: set
    bindings: dict
    run_eligible: bool
    expectations: list


def streams():
    result = {'-': b''}
    with lzma.open(DATA / 'streams.tsv.xz') as records:
        for record in records:
            key, text = record.decode().split('\t', 1)
            value = json.loads(text).encode()
            if hashlib.sha256(value).hexdigest() != key or key in result:
                raise ValueError(f'changed or duplicate check stream: {key}')
            result[key] = value
    return result


def changes(name, delta, lane_root):
    for entry, digest in delta.items():
        if digest == 'cwd':
            # runs.txt asks for an absolute link to the original case, not the
            # formatter copy. Compare its literal bytes, just like a live pair.
            yield entry, os.fsencode(lane_root / 'input' / name)
        else:
            path = DATA / 'files' / digest
            if path.lstat().st_mode != (stat.S_IFREG | 0o644) or baseline.file_digest(path) != digest:
                raise ValueError(f'{name}: changed check file: {entry}')
            yield entry, path


def read_case(name, required, rows, values, lane_root):
    case = oracle.CASES / name
    bindings = BINDINGS | {'fixture': rows[0]['fixture']}
    actual = contract.inputs(case, SOURCE, False)
    if actual != bindings:
        raise ValueError(f'{name}: stale check inputs: {[key for key in actual if actual[key] != bindings[key]]}')
    status = contract.case_files.default_section(case).splitlines()[-1]
    planned = [step for step in contract.plan(case, required) if step.obligation != 'health']
    vectors = []
    for step, row in zip(planned, rows, strict=True):
        if (step.key[3:] != (row['label'], int(row['occurrence'])) or step.argv != json.loads(row['argv'])
                or step.obligation != row['obligation'] or row['fixture'] != bindings['fixture']
                or status != b'exit: ' + row['test_exit'].encode()):
            raise ValueError(f'{step.key}: check baseline disagrees with fixture or ratchet')
        try:
            bodies, stdout, stderr = (values[row[field]] for field in ('bodies', 'stdout', 'stderr'))
        except KeyError as error:
            raise ValueError(f'{step.key}: missing stream {error}') from error
        delta = dict(changes(name, json.loads(row['changes']), lane_root))
        vectors.append(contract.Expectation(*step.key[3:], bodies, row['exit'].encode(), stdout, stderr, delta))
    return Case(required, bindings, status == b'exit: 0', vectors)


def load(lane_root):
    """Key by relative fixture path. lane_root is the absolute parent of input/."""
    index = DATA / 'checks.tsv'
    if baseline.file_digest(index) != INDEX:
        raise ValueError('changed check baseline index')
    required = defaultdict(set)
    for key in command_ratchet(oracle.ROOT):
        if key[1] == 'check':
            required[key[0]].add(key)
    cases = defaultdict(list)
    with index.open(encoding='utf-8', newline='') as file:
        for row in csv.DictReader(file, delimiter='\t', quoting=csv.QUOTE_NONE):
            cases[row['case']].append(row)
    if required.keys() != cases.keys():
        raise ValueError(f'check baseline case mismatch: {sorted(required.keys() ^ cases.keys())}')
    values = streams()
    return {name: read_case(name, required[name], rows, values, lane_root) for name, rows in cases.items()}

#!/usr/bin/env python3
"""Check that a body starts with nothing left over from the one before it.

One `Walk` checks every body. A mark or a list that outlives its body can
prove something about the next one, whose expressions and places have the same
numbers. So `start_job` sets every field of `Walk` back, and `reset` every
field of the records in it that keep their lists, and of the workspace around
it; a field that must stay is named here, with the reason.
"""
import argparse
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
READS = r'src/checker/(?:walk|walk_facts|walk_demand|walk_cleanup|walk_iteration|walk_finish_aliases|body)\.kova$'
WHERE = 'src/checker'

# (file, record, the function that empties it)
RECORDS = [
    ('walk.kova', 'Walk', 'start_job'),
    ('walk_facts.kova', 'WalkEvents', 'reset'),
    ('walk_demand.kova', 'WalkDemands', 'reset'),
    ('walk_cleanup.kova', 'WalkCleanup', 'reset'),
    ('walk_iteration.kova', 'WalkIteration', 'reset'),
    ('walk_finish_aliases.kova', 'WalkAliases', 'reset'),
    ('body.kova', 'BodyWorkspace', 'reset'),
]
NAMES = 'the local of each name, taken out when its block ends, however the body ends'
MODE = 'how this checker runs, the same for every body'
CALLER = 'set for the body by its caller, before the start'
PACKAGE = 'a fact of the package, set once before its bodies'
TABLE = 'a table of the package, which only grows'
WALK = 'carried from one walk of a body to the next, and emptied by its caller'
STAYS = {'Walk': {
    'child': MODE, 'in_loop': MODE, 'constant': MODE,
    'supplied': CALLER, 'start': CALLER, 'end': CALLER, 'file': CALLER, 'recover_syntax': CALLER,
    'open_defaults': CALLER, 'printed': CALLER, 'site': CALLER,
    'query': 'read only for a cursor site, reset by start_job whenever site is set',
    'out': TABLE, 'names': TABLE, 'builtins': TABLE,
    'slots': NAMES,
    'rewalks': WALK, 'lost': WALK, 'worker_moves': WALK, 'learned': WALK, 'walks': WALK,
}, 'WalkDemands': {'c_marked': PACKAGE}, 'BodyWorkspace': {
    'walk': 'emptied by `start_job`', 'rules': 'lent the stores of the package and the open file, never a body\'s own rows',
    'file': 'the name of the open file',
}}


def fields(text, record):
    body = re.search(r'^(?:pub )?struct ' + record + r' \{\n(.*?)^\}', text, re.M | re.S)
    return re.findall(r'^    (?:pub )?(\w+): ', body[1], re.M) if body else []


def emptied(text, record, function):
    found = re.search(r'^fn \((\w+): mut ' + record + r'\)->' + function + r'\(.*?^\}', text, re.M | re.S)
    if not found:
        return set()
    # A record in the record is emptied field by field, or by its own `reset`.
    return set(re.findall(r'^    ' + found[1] + r'\.(\w+)(?: = |->clear\(|->reset\(|\.\w+(?: = |->clear\())', found[0], re.M))


def findings(texts):
    for file, record, function in RECORDS:
        named, set_back = fields(texts[file], record), emptied(texts[file], record, function)
        if not named or not set_back:
            yield f'{file}: no `struct {record}` with a `{function}`: name where it is now in tools/body_state.py'
            continue
        stays = STAYS.get(record, {})
        for name in named:
            if name not in set_back and name not in stays:
                yield (f'{file}: `{record}.{name}` keeps the value of the body before: set it back in `{function}`,'
                       ' or give the reason in `STAYS` of tools/body_state.py')
        for name in stays:
            if name not in named or name in set_back:
                yield f'{file}: `{record}.{name}` is no field that stays: take it out of `STAYS` in tools/body_state.py'


def main():
    argparse.ArgumentParser(description=__doc__.splitlines()[0]).parse_args()
    found = list(findings({file: (ROOT / WHERE / file).read_text() for file, _, _ in RECORDS}))
    for line in found:
        print(f'{WHERE}/{line}')
    if not found:
        print('body-state: every body starts empty')
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main())

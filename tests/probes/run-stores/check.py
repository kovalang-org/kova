"""A small copy of a constant length writes its bytes with its own stores: up to its return, the
function calls nothing, and its stores that aren't to the frame are as many as listed."""
import re
import sys

STORES = {'little': 1, 'big': 1, 'half': 1, 'made': 3, 'moved': 1}
bodies = {}
name = None
for line in open(sys.argv[1]).read().splitlines():
    head = re.match(r'[0-9a-f]+ <app::(\w+)>:$', line)
    if head or not line:
        name = head and head.group(1)
        continue
    if name in STORES:
        bodies.setdefault(name, []).append(line.split('\t', 1)[-1].strip())
failed = False
for name, want in STORES.items():
    body = bodies.get(name, [])
    ends = [i for i, line in enumerate(body) if line.startswith('ret')]
    # A failed check's exit lies past the return.
    hot = body[:ends[0]] if ends else []
    stores = [line for line in hot if re.match(r'mov\w*\s.*,[-0-9a-fx]*\((?!%r[bs]p\))[^)]*\)$', line)]
    # The first argument may wait there while the others change places.
    frame = [line for line in hot if re.match(r'mov\w*\s+(?!\s|%rdi,).*,[-0-9a-fx]*\(%r[bs]p\)$', line)]
    calls = [line for line in hot if line.startswith('call')]
    if len(stores) != want or frame or calls or not hot:
        failed = True
        print(f'{name}: expected {want} store(s), no call and no array in the frame:', *body, sep='\n  ', file=sys.stderr)
sys.exit(failed)

"""Check every byte of the deep native run, including siblings and suffixes."""
import sys
from pathlib import Path


depth = int(sys.argv[1])
box_head = b'Spine.Link{ next: ' * depth + b'Spine.End'
with Path(sys.argv[2]).open('rb') as actual:
    assert actual.readline() == (
        b'Nest{ items: [' * depth + b'Nest{ items: [] }' + b', Nest{ items: [] }] }' * depth + b'\n'
    ), 'recursive List item order or text'
    assert actual.readline() == b'custom: ' + box_head + b', mark: 31 }' * depth + b'\n', 'custom text'
    assert actual.readline() == (
        b'Report{ caption: Label{ text: "quoted\\n" }, spine: ' + box_head + b', mark: 1F }' * depth + b' }\n'
    ), 'generated literal bypasses custom text and retains hex style'
    assert actual.readline() == (
        b'ArraySpine.Link{ kids: [ArrayKid{ child: ' * depth + b'ArraySpine.End'
        + b' }, ArrayKid{ child: ArraySpine.End }], elapsed: 1500ms }' * depth + b'\n'
    ), 'recursive array item order or std literal formatter'
    assert actual.readline() == (
        b'[2: ' + b'Chain.Link{ next: Hop{ child: ' * depth + b'Chain.Link{ next: Hop{ child: null }, mark: 7 }'
        + b' }, mark: 31 }' * depth + b', 3: Chain.End]\n'
    ), 'optional chain inside std Map\'s written formatter'
    assert not actual.read(1), 'extra output'

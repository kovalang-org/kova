"""Small reviewed examples, not a baseline for the entire command comparison.

Source: cold, reference-only runs of the ReleaseFast Zig compiler and case
runner from 2dabda44b, installed runtime (embedded std, no sidecars). The
hashes identify the original producer, not a compiler under test. The TSVs
are checked-bodies v3 without cache/world rows. No update mode.
"""

from pathlib import Path

import baseline
from cases_runner import warm_array_pin
from check_contract import Expectation
import oracle
import reference_cache


HERE = Path(__file__).parent
SOURCE = {
    'compiler': 'e4e18aa4ceab7c8965857f347d4d39dd93968df1d316c9dc782e8038a97e0cc8',
    'runner': '2c5be1248b62e57bceb6edc9a06988005efb4966f671f50fb8583b9c606ac85d',
    'runtime': '7b362a2090c179448c109961145369b0a443b044476704bf3b74e4a926c53db9',
    'recorder': baseline.file_digest(reference_cache.RECORDER),
    'commands': ['check', 'build', 'run', 'test'],
    'umask': '022',
}
BINDINGS = {
    'setup': '866a03d9dbf6132d648c1ddc6b9d25a50d1d959b27c631cec05f0b42d2e3757e',
    'sidecars': '2c9f1e8de21c8bb26b9a5b3f29742b3d5ffa0ceaf13a228da246ea7b47fbbd87',
    'schema': '50bec79018836200ade0c29c464d88b6a790e09bb161683419dff243ebf84047',
}
FIXTURES = {
    'modules/dev_unused_imports': '83d50c8a4bd3d104b68d399bd83f2e13e2db102b79ac61ef70e5a6c79da09586',
    'modules/check_declarations': '2616c14a34444e5ce710a13ee7997caa2bf0892d748cc4474b218aa6418eb16e',
    'memory/dev_array_init_stack': '2f5e58b1c159a2253fa6751bd65de91d66cbdeadee738b2241132f051fc95a45',
    'expressions/vector_in_interpolation': '597287bd07884ea8fad22db801707bc89659a45812845965c5d9af31f2fe50e0',
}


def rows(name):
    return (HERE / 'check_vectors' / f'{name}.tsv').read_bytes()


def examples():
    # Only the two explicit check sections, not the test's --fixes output.
    snapshot = (oracle.CASES / 'modules/dev_unused_imports/expected.txt').read_bytes()
    warnings, errors = snapshot.split(b'\ntest: check\n')[1].split(b'\ntest: check --release\n')
    warnings = warnings.removesuffix(b'exit: 0\n')
    errors = errors.removesuffix(b'exit: 1\n')
    # All steps leave the fixture unchanged, TMPDIR empty and stderr silent.
    # Development warnings become release errors; both formatter checks
    # revisit the warnings, now replaying the two root summaries.
    return {
        'modules/dev_unused_imports': [
            Expectation('check', 1, rows('unused-dev'), stdout=warnings),
            Expectation('check --release', 1, rows('unused-release'), exit=b'1', stdout=errors),
            Expectation('format check', 1, rows('unused-warm'), stdout=warnings),
            Expectation('format check', 2, rows('unused-warm'), stdout=warnings),
        ],
        # Choice, helper, helper test and pair, including unused declarations.
        'modules/check_declarations': [
            Expectation('check', 1, rows('declarations-release')),
            Expectation('default check', 1, rows('declarations-release')),
            Expectation('format probe', 1, rows('declarations-probe')),
        ],
        'memory/dev_array_init_stack': [
            Expectation('format check', 1, rows('array-cold')),
            Expectation('format check', 2, warm_array_pin('zig')),
        ],
        # Only the probe is ratcheted. The release check is a prerequisite.
        'expressions/vector_in_interpolation': [
            Expectation('default check', 1, rows('vector-release')),
            Expectation('format probe', 1, rows('vector-probe')),
        ],
    }

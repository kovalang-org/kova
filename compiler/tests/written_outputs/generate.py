#!/usr/bin/env python3
"""Write the `kova init` cases the receipt runs: `OUT/cases/<case>/args`, the command line a line each, and two
copies of the directory it runs in, `zig/work` and `kova/work`, one for each compiler.

  generate.py OUT

A row of a case that can't be compared has a `skip_<row>` file (`exit`, `stdout`, `stderr` or `files`) that says why.
"""

import os
from pathlib import Path
import sys

MAIN = 'fn main() {}\n'


def files(**named):
    """A setup writing each named file (`__` for `/`, `_dot_` for `.`) with its text."""
    def setup(work):
        for name, text in named.items():
            path = work / name.replace('__', '/').replace('_dot_', '.')
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    return setup


def sources_moved(work):
    files(pkg__main_dot_kova=MAIN, pkg__util_dot_kova='pub fn f() {}\n', pkg__util_dot_test_dot_kova='test "t" {}\n',
          pkg__notes_dot_txt='notes\n', pkg__sub__x_dot_kova=MAIN)(work)
    (work / 'pkg/dir.kova').mkdir()


def link(target, at, setup=None):
    def make(work):
        if setup:
            setup(work)
        (work / at).parent.mkdir(parents=True, exist_ok=True)
        os.symlink(target, work / at)
    return make


def mkdirs(*names):
    def make(work):
        for n in names:
            (work / n).mkdir(parents=True)
    return make


def read_only(work):
    (work / 'pkg').mkdir()
    (work / 'pkg').chmod(0o555)


def fifo(work):
    (work / 'pkg').mkdir()
    os.mkfifo(work / 'pkg/pipe.kova')


def two_non_regular(work):
    fifo(work)
    os.symlink('pipe.kova', work / 'pkg/a.kova')


# name: (command line after `init`, setup of `work`)
CASES = {
    'starter_new': (['fresh'], None),
    'starter_here': ([], None),
    'starter_existing_empty': (['pkg'], mkdirs('pkg')),
    'starter_nested_new': (['a/b/c'], None),
    'starter_trailing_slash': (['newdir/'], None),
    'starter_dot_slashes': (['./x//y'], mkdirs('x')),
    'starter_dotdot_existing': (['real/../y'], mkdirs('real')),
    'sources_moved': (['pkg'], sources_moved),
    'sources_here': ([], files(a_dot_kova=MAIN, b_dot_test_dot_kova='test "b" {}\n')),
    'named': (['pkg', '--name=my_app'], None),
    'named_first': (['--name=other', 'pkg'], files(pkg__a_dot_kova=MAIN)),
    'name_dashed': (['My-Project'], None),
    'name_from_link': (['link'], link('the_real', 'link', mkdirs('the_real'))),
    'bad_inferred_name': (['2fast'], None),
    'keyword_name': (['fn'], None),
    'reserved_name': (['std'], None),
    'testdata_name': (['pkg', '--name=testdata'], None),
    'bad_given_name': (['pkg', '--name=Bad'], None),
    'has_manifest': (['pkg'], files(pkg__kova_dot_toml='name = "x"\n', pkg__a_dot_kova=MAIN)),
    'has_manifest_dir': (['pkg'], mkdirs('pkg/kova.toml')),
    'has_src': (['pkg'], files(pkg__src__a_dot_kova=MAIN)),
    'has_src_link': (['pkg'], link('nowhere', 'pkg/src')),
    'empty_path': ([''], None),
    'dotdot_after_missing': (['missing/../x'], None),
    'inside_testdata': (['testdata/p'], None),
    'testdata_through_link': (['link'], link('data/testdata/p', 'link', mkdirs('data/testdata/p'))),
    'source_link': (['pkg'], link('b.txt', 'pkg/a.kova', files(pkg__b_dot_txt='b\n'))),
    'source_link_to_dir': (['pkg'], link('lib', 'pkg/lib.kova', mkdirs('pkg/lib'))),
    'source_fifo': (['pkg'], fifo),
    'bad_source_name': (['pkg'], files(pkg__Main_dot_kova=MAIN)),
    'bad_source_dots': (['pkg'], files(pkg__a_dot_b_dot_kova=MAIN)),
    'hidden_source': (['pkg'], files(pkg___dot_hidden_dot_kova=MAIN)),
    'folder_is_file': (['pkg'], files(pkg='not a directory\n')),
    'past_a_file': (['f.txt/x'], files(f_dot_txt='file\n')),
    'read_only': (['pkg'], read_only),
    'two_non_regular_sources': (['pkg'], two_non_regular),
}

# case: {row: why it isn't compared}
SKIPPED = {
    'two_non_regular_sources': {
        'stderr': "the existing compiler names the first of two non-regular sources in the order the file system "
                  "lists them, which it sets; this one names the first by name\n",
    },
}


def main():
    out = Path(sys.argv[1]) / 'cases'
    for name, (words, setup) in CASES.items():
        case = out / name
        for side in ('zig', 'kova'):
            work = case / side / 'work'
            work.mkdir(parents=True)
            if setup:
                setup(work)
        (case / 'args').write_text(''.join(f'{w}\n' for w in ['init', *words]))
        for row, why in SKIPPED.get(name, {}).items():
            (case / f'skip_{row}').write_text(why)


if __name__ == '__main__':
    main()

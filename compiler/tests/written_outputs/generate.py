#!/usr/bin/env python3
"""Write the command cases: `OUT/cases/<case>/args`, NUL-separated arguments, and two
copies of the directory it runs in, `zig/work` and `kova/work`, one for each compiler.

  generate.py OUT ROOT

A row of a case that can't be compared has a `skip_<row>` file (`exit`, `stdout`, `stderr` or `files`) that says why.
"""

import os
from pathlib import Path
import os
import subprocess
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


def build_case(work):
    files(sample_dot_kova=MAIN)(work)


def build_with(setup):
    def both(work):
        build_case(work)
        setup(work)
    return both


BUILDS = {
    'build_default': ([], build_case),
    'build_override': (['--out-dir=published/deep'], build_case),
    'build_here': (['--out-dir=.'], build_case),
    'build_replaces_existing': (['--out-dir=out'], build_with(files(out__sample='old\n'))),
    'build_replaces_link': (['--out-dir=out'], build_with(link('../target', 'out/sample', files(target='keep\n')))),
    'build_dest_alias': (['--out-dir=alias'], build_with(link('actual', 'alias', mkdirs('actual')))),
    'build_keeps_ignore': ([], build_with(files(**{'kova-out___dot_gitignore': 'keep\n'}))),
    'build_dest_is_file': (['--out-dir=conflict'], build_with(files(conflict='keep\n'))),
    'build_dest_past_file': (['--out-dir=conflict/out'], build_with(files(conflict='keep\n'))),
    'build_member_is_dir': (['--out-dir=out'], build_with(mkdirs('out/sample'))),
    'build_dest_newline': (['--out-dir=out\nputs'], build_case),
}


MANIFEST = 'name = "app"\n'
LIBRARY = 'pub fn value() u32 {\n    return 1\n}\n'


def add_case(manifest=MANIFEST, source=LIBRARY, **extra):
    return files(kova_dot_toml=manifest, lib__kova_dot_toml='name = "lib"\nversion = "1.0.0"\n',
                 lib__src__lib_dot_kova=source, **extra)


PATH_LINE = '[deps]\nlib = { path = "lib" } # keep\n'
ADDS = {
    'add_local': ('./lib', add_case()),
    'add_stable': ('./lib', add_case(MANIFEST + '\n' + PATH_LINE)),
    'add_inspect_path': ('lib', add_case(MANIFEST + '\n' + PATH_LINE)),
    'add_version_path': ('lib@1.0.1', add_case(MANIFEST + '\n' + PATH_LINE)),
    'add_missing_dep': ('nothing', add_case()),
    'add_missing_dir': ('./missing', add_case()),
    'add_missing_manifest': ('./outside', mkdirs('outside')),
    'add_bad_version': ('lib@01.0.1', add_case()),
    'add_empty': ('', add_case()),
    'add_bad_manifest': ('./lib', add_case('name = 1\n')),
    'add_root_main': ('./lib', add_case(source=MAIN)),
    'add_crlf': ('./lib', add_case('name = "app"\r\n\r\n[deps]')),
    'add_replaces_table': ('./lib', add_case(MANIFEST + '\n' + PATH_LINE.replace('"lib"', '"old"'))),
    'add_manifest_alias': ('./lib', link('real/kova.toml', 'kova.toml', files(
        real__kova_dot_toml=MANIFEST, lib__kova_dot_toml='name = "lib"\n', lib__src__lib_dot_kova=LIBRARY))),
}


def local_git(out):
    """A tagged dependency; setup and both receipt legs use the same isolated Git settings."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'package_selection'))
    from receipt import git, git_settings

    settings = git_settings(out)
    env = {'PATH': os.environ.get('PATH', os.defpath), **settings}
    repo = out / 'git'
    files(kova_dot_toml='name = "lib"\nversion = "1.0.0"\n', src__lib_dot_kova=LIBRARY)(repo)
    for args in (['init', '-q'], ['add', '.'], ['-c', 'user.name=Receipt', '-c', 'user.email=receipt@example.invalid',
                                               '-c', 'commit.gpgsign=false', 'commit', '-qm', 'fixture'],
                 ['-c', 'tag.gpgsign=false', 'tag', 'v1.0.0']):
        git(args, env, cwd=repo)
    (out / 'git-env').write_bytes(b'\0'.join(word.encode() for pair in settings.items() for word in pair))
    return repo.resolve().as_uri()


def check_cases(root):
    cases = root / 'tests' / 'cases' / 'tooling'
    block = files(block_dot_kova=(cases / 'err_semicolon_multiple/block.kova').read_text())
    source = (cases / 'err_semicolon_separator/sum.kova').read_text()

    def sum_case(work):
        files(sum_dot_kova=source)(work)
        (work / 'sum.kova').chmod(0o751)

    return [
        ('apply_overlapping_syntax', ['check', '--release', '--apply=syntax', 'block.kova'], block),
        ('apply_separator', ['check', '--release', '--apply=syntax', 'sum.kova'], sum_case),
        ('apply_unparsed', ['check', '--release', '--apply=other', 'block.kova'], block),
        ('apply_format_advice', ['check', '--release', '--apply=format', 'sample.kova'],
         files(sample_dot_kova='fn main(){}\n')),
        ('fixes_overlapping_syntax', ['check', '--fixes', 'block.kova'], block),
        ('fixes_separator', ['check', '--fixes', 'sum.kova'], sum_case),
        ('fixes_release_format', ['check', '--release', '--fixes', 'sample.kova'],
         files(sample_dot_kova='fn main(){}\n')),
    ]


def main():
    out = Path(sys.argv[1])
    product = out / 'product' / 'work'
    product.mkdir(parents=True)
    build_case(product)
    entries = [(n, ['init', *words], setup) for n, (words, setup) in CASES.items()]
    entries += [(n, ['build', *words, 'sample.kova'], setup) for n, (words, setup) in BUILDS.items()]
    entries += [(n, ['add', word], setup) for n, (word, setup) in ADDS.items()]
    entries += check_cases(Path(sys.argv[2]))
    url = local_git(out)
    git_app = files(kova_dot_toml=MANIFEST + 'version = "0.1.0"\n')
    entries += [
        ('add_git_latest', ['add', url], git_app),
        ('add_git_pin', ['add', f'{url}@1.0.0'], git_app),
        ('add_git_offline', ['add', url + '-missing'], git_app),
    ]
    for name, words, setup in entries:
        case = out / 'cases' / name
        for side in ('zig', 'kova'):
            work = case / side / 'work'
            work.mkdir(parents=True)
            if setup:
                setup(work)
        if name in ('add_git_latest', 'add_git_pin'):
            (case / 'want-pin').write_text(url)
        (case / 'args').write_bytes(b'\0'.join(w.encode() for w in words))
        for row, why in SKIPPED.get(name, {}).items():
            (case / f'skip_{row}').write_text(why)


if __name__ == '__main__':
    main()

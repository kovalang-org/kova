#!/usr/bin/env python3
"""Capture the seam fixture coverage set with one compiler, here or on another host.

  seam_corpus.py KOVA OUT [--only NAME ...] [--list]
  seam_corpus.py --main COMMIT OUT [--only NAME ...]
  seam_corpus.py --host linux-arm64|macos OUT [--at REF] [--only NAME ...]

The first form runs seam_fixtures.py over every row of fixtures.md's coverage table with the install KOVA,
into OUT (which must be new): OUT/NAME/one/ holds the fixtures, OUT/NAME/plain/ the cold build's products,
and OUT/coverage.tsv one line per row: name, result, the seams it reached and why it failed. The second
copies each row from the shared store of captures by main's stored install (seam_fixtures.py --main),
capturing it there on a miss. The third runs the first on the arm64 Linux VM or the Mac through
remote_run.py, at REF's commit (default HEAD) with a Debug install built there, and unpacks the same tree
into OUT here. Fixtures are inputs of one compiler build, so a port regenerates them for its base commit
rather than keeping copies.
"""

import argparse
import base64
import os
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path[:0] = [str(HERE), str(ROOT / 'tools'), str(ROOT / 'bench')]

import seam_fixtures  # noqa: E402

MANIFEST = 'name = "{0}"\nversion = "0.1.0"\n'
BEGIN, END = '--- seam corpus archive ---', '--- end seam corpus archive ---'


def write(root, files):
    for name, text in files.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
    return root


def wide(inputs, invalid=False):
    """32,768 wrapping additions in one expression, a branch and a `List` to clean up; invalid adds a late
    unknown name that main reaches."""
    late = 'fn late() u8 {\n    return missing\n}\n' if invalid else ''
    terms = ' +% '.join('n' if i % 2 else str(i % 251) for i in range(32_769))
    return write(inputs, {'wide.kova': f"""import std

fn wide(n: u32) u32 {{
    return {terms}
}}

fn main() u8 {{
    let xs: List<u32> = List<u32>.from([1, 2, 3])
    if wide(u32(xs.len())) > 7 {{
        return 1
    }}
    return {'late()' if invalid else '0'}
}}
{late}"""}) / 'wide.kova'


def wide_header(inputs):
    """Calls to prototypes 1, 32,768 and 39,999 of a 40,000-prototype C header: references past 16 bits."""
    called = (1, 32_768, 39_999)
    return write(inputs / 'wide_header', {
        'kova.toml': MANIFEST.format('wide_header') + '\n[c]\nsources = ["called.c"]\n',
        'c.h': '#include <stdint.h>\n\n' + ''.join(f'int32_t f{i}(int32_t x);\n' for i in range(40_000)),
        'called.c': '#include "c.h"\n\n' + ''.join(f'int32_t f{i}(int32_t x) {{ return x + {i % 7}; }}\n'
                                                   for i in called),
        'src/main.kova': 'import c\n\n#c(never_blocks)\nfn main() u8 {\n    return u8.wrap('
                         + ' + '.join(f'c::f{i}({n})' for n, i in enumerate(called)) + ')\n}\n',
    })


def out_of_line(inputs):
    """One callee kept inline and one forced out of line."""
    return write(inputs / 'app', {'kova.toml': MANIFEST.format('app'), 'src/main.kova': """fn retained(n: u64) u64 {
    return n * 3 + 1
}

fn separate(n: u64) u64 {
    return n * 5 + 2
}

fn main() u8 {
    return u8.wrap(retained(7) + separate(9))
}
"""})


def budget(inputs):
    """A loop whose sixty calls to one mid-sized callee run out of the caller's growth budget."""
    steps = '\n'.join(f'    h = (h ^ {0x9e3779b97f4a7c15 + 2 * i}) *% 31' for i in range(50))
    calls = '\n'.join(f'        acc = acc +% mix(acc +% {i})' for i in range(60))
    return write(inputs / 'budget', {'budget.kova': f"""fn mix(x: u64) u64 {{
    var h: u64 = x
{steps}
    return h
}}

fn main() u8 {{
    var acc: u64 = 0
    for _ in 0..<10 {{
{calls}
    }}
    return u8.wrap(acc)
}}
"""}) / 'budget.kova'


def warm(inputs):
    from incremental.holes import replay_edits
    before, _, _ = replay_edits()['recipe-order']
    return write(inputs / 'warm', before) / 'pkg'


def scale(inputs):
    from build_scale.gen import write_package
    write_package(inputs / 'scale', 100_000, 964)
    return inputs / 'scale'


def scoreboard():
    from scoreboard_inputs import packages
    return [(path.parent.name if path.name == 'kova' else path.name, path) for path, _, _ in packages()]


def rows():
    """name → (input maker, harness options). A maker takes the inputs directory."""
    fixed = lambda path: lambda _: ROOT / path
    table = {
        'scalar': (fixed('tools/selfhost/seam_smoke.kova'), {}),
        'scalar-archive': (fixed('tools/selfhost/seam_smoke.kova'), {'archive': True}),
        'c-narrow-args': (fixed('tests/cases/c-abi/c_narrow_args_program'), {}),
        'c-narrow-args-release': (fixed('tests/cases/c-abi/c_narrow_args_program'), {'release': True}),
        'c-link': (fixed('tools/selfhost/witnesses/c_link'), {}),
        'c-link-release': (fixed('tools/selfhost/witnesses/c_link'), {'release': True}),
        'c-link-absent': (fixed('tools/selfhost/witnesses/c_link_absent'), {'link_refused': True}),
        'wide-header': (wide_header, {}),
        'modules': (fixed('tests/cases/modules/package'), {}),
        'modules-warm': (fixed('tests/cases/modules/package'), {'warm': True}),
        'dep-path-invalid': (fixed('tests/cases/modules/err_path_dep_import'), {'invalid': True}),
        'wide': (lambda d: wide(d / 'wide'), {}),
        'wide-invalid': (lambda d: wide(d / 'wide-invalid', invalid=True), {'invalid': True}),
        'scale-100k': (scale, {}),
        'warm': (warm, {'warm': True}),
        'release-out-of-line': (out_of_line, {'release': True, 'out_of_line': 'app::separate'}),
        'release-budget': (budget, {'release': True, 'budget': True}),
        'pack-hello': (fixed('tests/cases/programs/hello'), {'pack': True}),
        'pack-wordfreq': (fixed('tests/cases/programs/wordfreq'), {'pack': True}),
        'pack-100k': (scale, {'pack': True}),
    }
    for name, path in scoreboard():
        table[f'score-{name}'] = ((lambda p: lambda _: p)(path), {})
    return table


def seams(one):
    names = {p.name for p in one.iterdir()} if one.is_dir() else set()
    found = [label for label, test in (
        ('checker', lambda n: n.endswith('.ksf')), ('core', lambda n: n.endswith('.ksc')),
        ('warm', lambda n: n.endswith('.ksw')), ('mir', lambda n: n.endswith('.ksm')),
        ('fragments', lambda n: n.endswith('.kfr')), ('link', lambda n: n.startswith('link-')),
        ('archive', lambda n: n.startswith('archive-')), ('system', lambda n: n.endswith('.ksx'))) if any(test(n) for n in names)]
    return ','.join(found) or '-'


def capture(kova, out, only, main=None):
    table = rows()
    unknown = set(only) - table.keys()
    if unknown:
        raise SystemExit(f'unknown rows: {", ".join(sorted(unknown))}')
    out = out.resolve()
    out.mkdir(parents=True)
    inputs = out / 'inputs'
    inputs.mkdir()
    made = {}
    lines, failed = [], 0
    for name, (maker, options) in table.items():
        if only and name not in only:
            continue
        work = out / name
        try:
            key = maker.__name__ if maker in (scale, warm) else name
            source = made[key] if key in made else maker(inputs)
            made[key] = source
            seam_fixtures.require_local_links(source)
            if main:
                seam_fixtures.stored(seam_fixtures.arguments().parse_args(
                    ['--main', main, str(source), str(work), *seam_fixtures.flag_argv(options)]),
                    source.resolve(strict=True), work)
            else:
                seam_fixtures.run(kova.resolve(), source.resolve(), work, options.get('release', False),
                                  options.get('invalid', False), **{k: v for k, v in options.items()
                                                                    if k not in ('release', 'invalid')})
            for leaf in ('two', 'replay', 'unindexed'):
                if (work / leaf).exists():
                    shutil.rmtree(work / leaf)
            lines.append(f'{name}\tpass\t{seams(work / "one")}\t')
        except Exception as e:  # one row's failure is that row's result
            failed += 1
            why = ' '.join(str(e).split())[:400]
            lines.append(f'{name}\tfail\t{seams(work / "one")}\t{type(e).__name__}: {why}')
        print(lines[-1], flush=True)
    shutil.rmtree(inputs)
    (out / 'coverage.tsv').write_text(''.join(line + '\n' for line in lines))
    return 1 if failed else 0


def emit(out):
    """The captured tree on stdout, between markers, for the caller of a remote run: a few hundred MB, streamed."""
    archive = out.with_name(out.name + '.tar.gz')
    with tarfile.open(archive, mode='w:gz') as tar:
        tar.add(out, arcname='.')
    print(BEGIN)
    with open(archive, 'rb') as f:
        while chunk := f.read(57 * 1024):  # whole 57-byte groups: 76-character lines
            text = base64.b64encode(chunk).decode()
            sys.stdout.write(''.join(text[i:i + 76] + '\n' for i in range(0, len(text), 76)))
    print(END, flush=True)
    archive.unlink()


def remote(host, out, ref, only):
    if out.exists():
        raise SystemExit(f'{out} exists')
    scratch = 'kova-out/seam-corpus'  # inside the run's fresh checkout, which the next run replaces
    # The seams are the frozen reference compiler's: this builds it there, with that host's own Zig.
    command = ('python3 -B tools/zig_reference.py install --summary none && python3 -B tools/selfhost/seam_corpus.py '
               f'zig-out/bin/kova {scratch} --emit' + (' --only ' + shlex.join(only) if only else ''))
    run = [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', host, '--no-build',
           *(['--at', ref] if ref else []), '--', 'sh', '-c', command]
    out.parent.mkdir(parents=True, exist_ok=True)
    child = subprocess.Popen(run, stdout=subprocess.PIPE, text=True, cwd=ROOT)
    received, inside = False, False
    with tempfile.TemporaryFile(dir=out.parent) as archive:
        for line in child.stdout:
            line = line.rstrip('\n')
            if line == BEGIN:
                inside = received = True
            elif line == END:
                inside = False
            elif inside:
                archive.write(base64.b64decode(line))
            else:
                print(line, flush=True)
        code = child.wait()
        if not received:
            print(f'seam_corpus: no capture came back (exit {code})', file=sys.stderr)
            return code or 1
        archive.seek(0)
        out.mkdir()
        with tarfile.open(fileobj=archive, mode='r:gz') as tar:
            tar.extractall(out, filter='data')
    print(f'seam_corpus: {host} capture in {out}')
    return code


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('paths', nargs='+', type=Path, help='KOVA OUT, or OUT with --host or --main')
    parser.add_argument('--host', choices=('linux-arm64', 'linux-arm64-16k', 'macos'))
    parser.add_argument('--main', metavar='COMMIT', help="copy each row from the shared store of main's captures")
    parser.add_argument('--at', help='the commit to capture at on another host (default HEAD)')
    parser.add_argument('--only', nargs='+', default=[], metavar='NAME')
    parser.add_argument('--list', action='store_true', help='print the row names and stop')
    parser.add_argument('--emit', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.list:
        print('\n'.join(rows()))
        return 0
    if args.main:
        if len(args.paths) != 1 or args.host or args.at or args.emit:
            parser.error('--main takes OUT only')
        return capture(None, args.paths[0], args.only, args.main)
    if args.host:
        if len(args.paths) != 1:
            parser.error('--host takes OUT only')
        return remote(args.host, args.paths[0].resolve(), args.at, args.only)
    if len(args.paths) != 2 or args.at:
        parser.error('KOVA OUT required; --at needs --host')
    kova, out = args.paths
    code = capture(kova, out, args.only)
    if args.emit:
        emit(out)
        shutil.rmtree(out)
    return code


if __name__ == '__main__':
    sys.exit(main())

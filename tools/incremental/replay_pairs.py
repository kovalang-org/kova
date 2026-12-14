#!/usr/bin/env python3
"""Check fixed pairs, seeded mutations, or pairs of package revisions for stale hits."""
import argparse
import json
import os
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from itertools import combinations
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

import holes
import mutate
import results

ROOT = Path(__file__).resolve().parents[2]


# Both bodies read `Reader`, which `KOVA_INTERNAL_CONTAIN_NO_ROOTS` leaves
# outside their keys.
OUTSIDE_READ = '''struct Reader {
    n: u32,
}

fn (a: Reader) + (b: Reader) Reader {
    return Reader{ n: a.n + b.n }
}

fn main() {
    let x: Reader = Reader{ n: 2 }
    let y: Reader = x + x
    if y.n != 4 {
        panic("bad")
    }
}
'''


def write(root, files):
    for path, text in files.items():
        dest = root / path
        dest.parent.mkdir(exist_ok=True, parents=True)
        if text is None:
            dest.unlink()
        else:
            dest.write_text(text)


def witness(case, before, after):
    """Check the intended body was actually exercised, even on an all-miss pair."""
    def shared(text, *, check=False):
        for key, row in before.rows.items():
            if text in row.name and (len(row.parts) == 1) == check and key in after.rows:
                return row, after.rows[key]
        raise RuntimeError(f'{case}: expected a shared key for {text}')

    def changed(symbol):
        old = {r.name: r for r in before.rows.values() if len(r.parts) > 1 and symbol in r.name}
        if not any(r.name in old and old[r.name].changed(r) for r in after.rows.values()):
            raise RuntimeError(f'{case}: intended edit had no effect on {symbol}')

    if case == 'reserved-name':
        if not any(r.name.endswith(':answer') and r.diagnostics for r in before.rows.values()):
            raise RuntimeError('missing diagnostic for the refused constant in answer')
        if not any(r.name.endswith(':answer') and r.publish for r in after.rows.values()):
            raise RuntimeError('expected a clean answer for the literal')
        return
    if case == 'early-error':
        if not any(r.name.endswith(':bad') and r.diagnostics for r in before.rows.values()):
            raise RuntimeError('missing declaration error in bad')
        for dump in (before, after):
            if not any(r.name.endswith(':size') and r.edits for r in dump.rows.values()):
                raise RuntimeError('diagnostic retry lost the pending insertion in size')
        return
    if case in ('format', 'inferred-import', 'public-import', 'direct-import'):
        edited, clean = (before, after) if case == 'format' else (after, before)
        if not any(r.name.endswith(':main') and r.edits for r in edited.rows.values()):
            raise RuntimeError(f'{case}: missing edit in main')
        if not any(r.name.endswith(':main') and len(r.parts) == 1 and r.publish for r in clean.rows.values()):
            raise RuntimeError(f'{case}: expected a clean main')
        if case == 'format':
            shared('N4:main')  # Emission sees the same formatted text.
        return
    if case == 'std-method':
        shared('string4:trim')
        if not any(r.name.endswith(':Label.trim_start') and r.publish for r in after.rows.values()):
            raise RuntimeError('missing unrelated package method')
        return
    if case == 'add-operator':
        shared('string4:trim')
        if not any('Delay + std::Duration' in r.name and len(r.parts) > 1 for r in after.rows.values()):
            raise RuntimeError('missing added operator fragment')
        return
    if case in ('std-operator', 'inline-operator', 'operator-leaf'):
        shared(':main', check=True)
        if case == 'std-operator':
            shared('std::Duration / std::Duration')
    if case == 'operator-budget':
        shared(':points', check=True)
        shared('Score<T> + Score<T>1:B2:u8')
        shared('N6:points')
    if case == 'witness-display':
        shared('core witness|')
    if case == 'operator-dispatch':
        shared('core witness method|')
        shared('N4:read')
        changed('core closure|')
    if case in ('operator-derived', 'operator-order'):
        shared('N4:main')
        shared('N7:initial')
    if case == 'operator-overload':
        for dump, target in ((before, 'Score * Score'), (after, 'Score * u8')):
            if not any(target in r.name and len(r.parts) > 1 for r in dump.rows.values()):
                raise RuntimeError(f'missing selected overload {target}')
    # Against std's closed prefix a library body sees neither a package's
    # generic method nor its I/O exports: neither changes its key or its code.
    if case in ('std-context', 'std-export'):
        shared({'std-context': 'N9:member_in', 'std-export': 'N15:by_instructions'}[case])
        shared('N4:main')
        return
    # Require a key change even when the generated code stays identical.
    rekey = {'std-operator': 'N4:main', 'inline-operator': 'N4:main', 'operator-leaf': 'N4:main',
             'operator-derived': 'core key|equal.', 'ctx-header': 'string4:trim'}
    if case in rekey:
        symbol = rekey[case]
        keys = [{k for k, r in d.rows.items() if symbol in r.name} for d in (before, after)]
        if before.image != after.image or not all(keys) or keys[0] & keys[1]:
            raise RuntimeError(f'{case}: expected a new key for {symbol} in the same image form')
    if case in ('std-reader', 'std-default'):
        shared('N10:read_exact')
    if case == 'std-reach':
        shared('string4:trim')
        return
    if case == 'twin-path':
        # Only the callee gains a writable twin; the unchanged caller now checks.
        if not any(r.name.endswith(':Cell<T>.get') and r.diagnostics for r in before.rows.values()):
            raise RuntimeError('missing read-only return error in get')
        if not any(r.name.endswith(':Cell<T>.get') and r.publish for r in after.rows.values()):
            raise RuntimeError('expected a clean get after adding #also_mut to read')
        return
    if case == 'H6':
        if not all(r.edits for r in shared(':size', check=True)):
            raise RuntimeError('pending local insertion not reported in size')
        if not any(r.name.endswith(':broken') and r.diagnostics for r in before.rows.values()):
            raise RuntimeError('missing error in broken')
        return
    if case == 'recipe-order':
        shared(':main', check=True)
        shared('N4:main')
    if case == 'N1-cleanup-ids':
        shared('N5:names')
        shared('core cleanup|drop.')
    if case == 'recursive-visit':
        shared('core visit|display.')
    if case == 'wire-local':
        shared('Line9:serialize')
        shared('Page9:serialize')
        changed('Page11:deserialize')
    if case == 'H4':
        shared(':Money.joined', check=True)
    if case == 'ctx-system-link':
        if (before.image, after.image) != ('written', 'pic'):
            raise RuntimeError(f'expected written vs pic, got {before.image} vs {after.image}')
        shared(':main', check=True)
        if not any(r.name == 'C|probe' for r in after.rows.values()):
            raise RuntimeError('missing export adapter fragment for probe')
        # The written and PIC forms may emit identical bytes, but must not share a fragment key.
        main_keys = [{k for k, r in d.rows.items() if 'N4:main' in r.name} for d in (before, after)]
        if not all(main_keys) or main_keys[0] & main_keys[1]:
            raise RuntimeError('expected a different main fragment key for PIC')
        return
    if case == 'ctx-use':
        shared(':value', check=True)
        if before.warnings != ('unused-function',) or after.warnings:
            raise RuntimeError('expected a cross-body unused-function warning only before the edit')
    if case == 'ctx-file-order':
        shared('N4:pick')
    changed({
        'operator-dispatch': 'Score5:total', 'operator-order': 'N5:later', 'operator-budget': 'N4:main',
        'operator-leaf': 'N4:main', 'operator-default': 'N7:initial', 'operator-overload': 'N4:main',
        'operator-added': 'core key|equal.', 'operator-derived': 'Rank == Rank',
        'inline-operator': 'N4:main', 'std-operator': 'Delay + std::Duration', 'std-reader': 'Input4:read', 'std-default': 'N4:main',
        'H1': 'N4:main', 'H2': 'N4:main', 'H3': 'Payment9:serialize', 'H4': 'Money6:joined',
        'wire-local': 'Line11:deserialize',
        'derived-equality': 'N4:main', 'declared-equality': 'N4:main', 'recipe-order': 'N5:score',
        'recipe-hooks': 'core key|equal.',
        'custom-display': 'N4:main', 'library-instance': 'N4:main', 'format-dispatch': 'Shape6:format',
        'H5a': 'N4:pick', 'H7': 'List4:push', 'H7-array': 'List4:push',
        'N1-cleanup-ids': 'N4:main', 'recursive-visit': 'N4:main',
        'optional-default': 'N4:main', 'generic-default': 'N4:main', 'witness-display': 'N4:show',
        'ctx-comment-top': 'N4:pick', 'ctx-line-above': 'N5:total', 'ctx-file-renamed': 'N2:at',
        'ctx-file-order': 'N2:at', 'ctx-header': 'N4:main',
        'ctx-use': 'N4:main', 'path dependency': 'N4:pick',
    }[case])


def fixed(kova):
    # Containment alone must not enable the dump's std override or skip execution.
    with tempfile.TemporaryDirectory() as tmp:
        write(Path(tmp), {'main.kova': 'fn main() u8 {\n    return 7\n}\n'})
        env = dict(os.environ, KOVA_INTERNAL_CONTAIN='1', KOVA_INTERNAL_STD='missing',
                   KOVA_INTERNAL_RESULT_HASHES_ONLY='1')
        env.pop('KOVA_INTERNAL_RESULT_HASHES', None)
        run = subprocess.run([kova, 'run', 'main.kova'], cwd=tmp, env=env, capture_output=True, timeout=120)
        if run.returncode != 7 or run.stdout or run.stderr:
            raise RuntimeError(f'containment changed the program result: {run}')
    for case, (before, after, forms) in holes.holes().items():
        for form in forms:
            rows = []
            for i, tree in enumerate((before, after)):
                with tempfile.TemporaryDirectory() as tmp:
                    write(Path(tmp), tree)
                    rows.append(results.dump(kova, Path(tmp) / 'pkg', form, clean=case not in ('H6', 'early-error', 'reserved-name', 'twin-path') or i == 1))
            witness(case, *rows)
            yield case + '/' + form, results.compare(*rows)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        pkg = root / 'pkg'
        write(pkg, {
            'kova.toml': holes.TOML.format('shop'),
            'src/main.kova': holes.TRIM.replace('return ', 'return points() + '),
            'src/score.kova': holes.SCORE + '\n' + holes.TOTAL.replace('main', 'points'),
            'src/trim.test.kova': 'test "trim" {\n    if " x ".trim() != "x" || points() != 11 {\n        panic("trim")\n    }\n}\n',
        })
        build = results.dump(kova, pkg, 'build', '--target=linux-x86_64')
        arm = results.dump(kova, pkg, 'build', '--target=linux-arm64')
        mac = results.dump(kova, pkg, 'build', '--target=macos-arm64')
        tests = results.dump(kova, pkg, 'test')
        run = results.dump(kova, pkg, 'run')

        # The same caller is shared across hosted images, never with written code.
        def points(d):
            key, = (k for k, r in d.rows.items() if r.name.endswith('N6:points'))
            return key

        if points(tests) != points(run) or len({points(tests), points(build), points(arm), points(mac)}) != 4:
            raise RuntimeError('wrong operator caller key across forms or targets')
        yield 'operator in test vs run', results.compare(tests, run)
        std = root / 'std'
        copy_package(ROOT / 'lib/std', std)
        # A replacement library is read only by check, which publishes only package bodies:
        # main's key must still cover the whole library.
        carried = results.dump(kova, pkg, 'check')
        original = results.dump(kova, pkg, 'check', f'--std={std}')
        text = (std / 'string.kova').read_text()
        write(std, {'string.kova': text.replace('return s.trim_start().trim_end()', 'return s.trim_start()')})
        edited = results.dump(kova, pkg, 'check', f'--std={std}')
        if not all(any(r.name.endswith(':main') for r in d.rows.values()) for d in (carried, original, edited)):
            raise RuntimeError('replacement: missing check of main')
        for desc, left, right in [('target', build, arm), ('target OS', arm, mac),
                                  ('override', carried, original), ('replacement', original, edited)]:
            if left.rows.keys() & right.rows.keys():
                raise RuntimeError(f'{desc}: expected complete invalidation')
            yield desc, results.compare(left, right)
        yield 'trim in test vs build', results.compare(tests, build)
    if sys.platform == 'linux':
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp) / 'pkg'
            copy_package(ROOT / 'tests/cases/c-abi/c_call_mark_handoff', pkg)
            before = results.dump(kova, pkg, 'build')
            write(pkg, {'src/a.kova': 'pub fn added() u32 {\n    return 3\n}\n'})
            after = results.dump(kova, pkg, 'build')
            wrappers = [key for key, row in before.rows.items()
                        if row.name.startswith('core blocking|') and row.name.endswith('3:hop')]
            if before.image != 'pic' or len(wrappers) != 2 or not all(key in after.rows for key in wrappers):
                raise RuntimeError('missing or renumbered blocking C wrapper')
            yield 'blocking C wrapper after unrelated declaration', results.compare(before, after)
    else:
        print('incremental: skipped blocking C wrapper comparison (requires the Linux epoll backend)', flush=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        write(root, {'libs/nums/kova.toml': holes.NUMS, 'libs/nums/src/nums.kova': holes.NUMS_SRC})
        deps = []
        for name, rel in [('app', '../libs/nums'), ('deep/app', '../../libs/nums')]:
            manifest = holes.TOML.format('app') + f'\n[deps]\nnums = {{ path = "{rel}" }}\n'
            write(root / name, {'kova.toml': manifest, 'src/main.kova': holes.APP})
            deps.append(results.dump(kova, root / name, 'build'))
        witness('path dependency', *deps)
        yield 'path dependency', results.compare(*deps)
        forms = {}
        for name in ('p', 'a/much/longer/path'):
            for form in ('test', 'build', 'run'):
                pkg = root / name / form
                write(pkg, holes.ctx())
                rows = results.dump(kova, pkg / 'pkg', form)
                if form in forms and forms[form] != rows:
                    raise RuntimeError(f'{form}: results depend on absolute path')
                forms[form] = rows
        if {k: v.image for k, v in forms.items()} != {'test': 'hosted', 'run': 'hosted', 'build': 'written'}:
            raise RuntimeError('expected hosted tests and run, written build')
        for a, b in combinations(forms, 2):
            yield f'{a} vs {b}', results.compare(forms[a], forms[b])


def copy_package(src, dest):
    shutil.copytree(src, dest, ignore=shutil.ignore_patterns('.git', 'kova-out', 'target', 'zig-out'))


def mutations(args):
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        copy_package(args.pkg, base / 'pkg')
        if args.std:
            copy_package(args.std, base / 'std')
        tree = mutate.Tree(base, 'std' if args.std else 'pkg', tests=args.form == 'test' and not args.std)
        jobs = mutate.pick(tree, random.Random(args.seed), args.n)
        if len(jobs) != args.n:
            raise RuntimeError(f'only {len(jobs)} mutations available')

        def run(edits, clean=False):
            with tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                shutil.copytree(base, root, dirs_exist_ok=True)
                write(root, edits)
                return results.dump(args.kova, root / 'pkg', args.form, clean=clean,
                                    std=root / 'std' if args.std else None)

        original = run({}, clean=True)
        if original != run({}, clean=True):
            raise RuntimeError('nondeterministic compiler results')

        def one(job):
            kind, desc, edits = job
            try:
                changed = run(edits)
                if args.std and original.rows.keys() & changed.rows.keys():
                    raise RuntimeError('changed std left a key unchanged')
                return (f'{kind} {desc}', results.compare(original, changed), changed.warnings,
                        changed.image is not None, not changed.rows)
            except Exception as err:
                raise RuntimeError(f'{kind} {desc}: {err}') from err

        images = empty = shared = 0
        warnings = Counter()
        with ThreadPoolExecutor(max_workers=args.workers) as pool:
            for desc, comparison, global_warnings, built, no_rows in pool.map(one, jobs):
                warnings.update(global_warnings)
                images += built
                empty += no_rows
                shared += comparison[0] > 0
                yield desc, comparison
        print(f'{args.n} mutations: {images} images, {empty} without body results, {shared} with hits; '
              f'cross-body warnings: {dict(warnings)}', flush=True)
        if args.mode == 'suite' and (not images or not (args.std or shared)):
            raise RuntimeError('no mutated images or no package hits')


def commits(args):
    for revision in args.commits.read_text().splitlines():
        pair = []
        for ref in (revision + '^', revision):
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                archive = root / 'src.tar'
                subprocess.run(['git', '-C', args.repo, 'archive', '-o', archive, f'{ref}:{args.pkg}'], check=True)
                with tarfile.open(archive) as tar:
                    tar.extractall(root / 'pkg', filter='data')
                pair.append(results.dump(args.kova, root / 'pkg', args.form))
        yield revision, results.compare(*pair)


def package_world(p, cache):
    """A build's package world: whether it was exact, carried or new, then its
    summary hits and writes and its fragment hits and writes (a carried world
    adds a line on what the declaration change kept)."""
    m = re.fullmatch(cache + r' cache: linked=true gets=\d+ hits=\d+ written=\d+\n'
                     r'package world: (\w+) summaries (\d+) hit (\d+) written, fragments (\d+) hit (\d+) written\n'
                     r'(?:package delta: .*\n)?', p.stderr)
    return (m[1], *map(int, m.groups()[1:])) if m else None


def stale_control(kova, root, command, before, after, stale, mismatch):
    """Positive and negative control: with the world root forced to leave out
    the bytes outside bodies, a declaration edit keeps the world and its hits
    go stale. The ordinary build must show the stale result, verification must
    stop on it; without the fault neither happens."""
    for fault in (False, True):
        folder = root / ('stale' if fault else 'sound')
        folder.mkdir()
        env = dict(os.environ, XDG_CACHE_HOME=str(folder / 'cache'), KOVA_CACHE='1', KOVA_CACHE_VERIFY='0')
        env.pop('KOVA_INTERNAL_CACHE_STATS', None)
        if fault:
            env['KOVA_INTERNAL_STALE_WORLD'] = '1'
        src = folder / 'main.kova'
        for text in (before, after):
            src.write_text(text)
            p = subprocess.run([kova, command, src.name], cwd=folder, env=env, capture_output=True, text=True, timeout=60)
        if stale(p) != fault:
            raise RuntimeError(f'{command} {"forced stale" if fault else "sound"} hit: {p}')
        p = subprocess.run([kova, command, src.name], cwd=folder, env=dict(env, KOVA_CACHE_VERIFY='1'),
                           capture_output=True, text=True, timeout=60)
        if (mismatch in p.stderr) != fault or (fault and p.returncode in (0, 1, 2)):
            raise RuntimeError(f'{command} verification of a {"forced stale" if fault else "sound"} world: {p}')


def cache_probe(kova):
    """Require actual hits before a verify sweep can count as coverage."""
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, XDG_CACHE_HOME=tmp, KOVA_CACHE='1', KOVA_INTERNAL_CACHE_STATS='1')
        src = Path(tmp) / 'test.kova'

        def answer(value):
            return f'fn answer() u32 {{\n    return {value}\n}}\n\npub fn read() u32 {{\n    return answer()\n}}\n'

        # Summary hits and writes. Verification compares each hit of the
        # package's exact world with a fresh check.
        for mode, program, audit, expected in [
            # A callee's body isn't part of the caller's key.
            ('prime', answer(1), '1', ('new', 0, 2)),
            ('verify', answer(2), '1', ('exact', 1, 1)),
            ('reuse', answer(2), '1', ('exact', 2, 0)),
            ('edit', answer(3), '0', ('exact', 1, 1)),
            ('verify', answer(3), '0', ('exact', 2, 0)),
            # Cross the compact length boundary in a declaration. Only the two
            # source bodies probe, never the generated serializer or its helpers.
            ('wire', holes.H3.format('x' * 254), '0', ('carried', 0, 2)),
            ('reuse', holes.H3.format('x' * 254), '0', ('exact', 2, 0)),
            ('wire-edit', holes.H3.format('x' * 255), '0', ('carried', 0, 2)),
            ('verify', holes.H3.format('x' * 255), '0', ('exact', 2, 0)),
        ]:
            env['KOVA_INTERNAL_CONTAIN'] = audit
            src.write_text(program)
            env['KOVA_CACHE_VERIFY'] = '1' if mode == 'verify' else '0'
            p = subprocess.run([kova, 'check', src.name], cwd=tmp, env=env, capture_output=True, text=True, timeout=60)
            if p.returncode or p.stdout:
                raise RuntimeError(f'{mode}: {p}')
            world = package_world(p, 'check')
            if not world or world[:3] != expected:
                raise RuntimeError(f'{mode}: {p.stderr}')
        # A new checkout can read the same spans before it has local stat hints.
        # Changing bytes while preserving size and mtime must not hide a parse error.
        fresh = Path(tmp) / 'fresh'
        fresh.mkdir()
        copy = fresh / src.name
        src.write_text(answer(1))
        shutil.copy2(src, copy)
        env.pop('KOVA_INTERNAL_CACHE_STATS')
        env.update(KOVA_INTERNAL_SPAN_STATS='1', KOVA_CACHE_VERIFY='0')
        for mode, stat, content in [('copy', 0, 1), ('same', 1, 0), ('edit', 0, 0)]:
            if mode == 'edit':
                stamp = copy.stat()
                copy.write_text(answer(')'))
                os.utime(copy, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            p = subprocess.run([kova, 'check', copy.name], cwd=fresh, env=env, capture_output=True, text=True, timeout=60)
            if p.returncode != int(mode == 'edit') or p.stderr != f'span hits: stat={stat} content={content}\n':
                raise RuntimeError(f'spans {mode}: {p}')
        # A type added after the bodies keeps their keys but moves the
        # signatures they call: a stale summary misses the call to answer.
        pad = 'struct Pad {\n    x: u32,\n}\n'
        stale_control(kova, Path(tmp), 'check', answer(1), answer(1) + '\n' + pad,
                      lambda p: 'calls `answer`' in p.stdout, 'package world summary mismatch')
    print('check cache: linked')


def require_fragment_hit(p, label):
    if not re.search(r'^package world: .* fragments [1-9]\d* hit \d+ written$', p.stderr, re.M):
        raise RuntimeError(f'{label}: no package fragment hits: {p.stderr}')


def generated_entry_probe(kova, root, env):
    """Introduce generated entries after caching callers of the original ones."""
    def check(pkg, edit):
        def fragments(cache, *, reuse=False):
            path = root / 'rows'
            options = dict(env, KOVA_CACHE=cache, KOVA_INTERNAL_RESULT_HASHES=str(path),
                           KOVA_INTERNAL_RESULT_HASHES_ONLY='1')
            p = subprocess.run([kova, 'test', '.'], cwd=pkg, env=options, capture_output=True, text=True,
                               check=True, timeout=60)
            if reuse:
                require_fragment_hit(p, pkg.name)
            return [line for line in path.read_text().splitlines() if line.startswith('frag\t')]

        fragments('1')
        write(pkg, edit)
        fresh = fragments('0')
        if not fresh or fresh != fragments('1'):
            raise RuntimeError(f'{pkg.name}: cached test fragments differ after adding an entry')
        # Adding entries can change the world key. The next run must replay its fragments.
        if fresh != fragments('1', reuse=True):
            raise RuntimeError(f'{pkg.name}: replayed test fragments differ after adding an entry')

    # The C compiler must check constants even if the only body using one hits.
    constants = root / 'constants'
    write(constants, {'kova.toml': holes.TOML.format('constants'),
                      'c.h': '#ifdef __ARO_EMULATE__\n#define WIDTH 1\n#else\n#define WIDTH 2\n#endif\n',
                      'src/main.kova': 'import c\n\nfn width() u8 {\n    return c::WIDTH\n}\n\nfn main() u8 {\n    return width()\n}\n'})
    for mode in ('cold', 'warm'):
        p = subprocess.run([kova, 'build', '.'], cwd=constants, env=env, capture_output=True, text=True, timeout=60)
        if p.returncode != 1 or 'error[c-disagree]' not in p.stderr:
            raise RuntimeError(f'{mode} C constant check: {p}')
        if mode == 'warm':
            require_fragment_hit(p, 'C constant check')

    # The same assertion is needed for constants in deferred std patterns.
    # Force a system link and make the C compiler see a different value.
    write(constants, {'c.h': '#define WIDTH 1\n', 'src/main.kova': '''import c
import std::crypto

fn main() !crypto::CryptoError {
    if i32(c::WIDTH) == 1 {
        try crypto::verify_password("pw", "invalid")
    }
}
''', 'disagree.sh': r'''for file do
    case "$file" in
        *password_kdf-c.h.check.c) sed -i '/^#include/a #undef KOVA_PASSWORD_KDF_OK\n#define KOVA_PASSWORD_KDF_OK 99' "$file" ;;
    esac
done
exec cc "$@"
'''})
    opts = dict(env, CC=f'sh {constants}/disagree.sh')
    for mode in ('cold', 'warm'):
        p = subprocess.run([kova, 'build', '.'], cwd=constants, env=opts, capture_output=True, text=True, timeout=60)
        if p.returncode != 1 or 'error[c-disagree]' not in p.stderr or 'c::KOVA_PASSWORD_KDF_OK' not in p.stderr:
            raise RuntimeError(f'{mode} std constant check: {p}')
        diagnostics = re.sub(r'^(?:fragment cache|package world|package delta): .*\n', '', p.stderr, flags=re.M)
        if mode == 'cold':
            cold = diagnostics
        else:
            require_fragment_hit(p, 'std constant check')
            if diagnostics != cold:
                raise RuntimeError(f'std constant diagnostics changed: {cold!r} vs {diagnostics!r}')

    # A second test using real I/O introduces a blocking wrapper and runner.
    blocking = root / 'blocking'
    copy_package(ROOT / 'tests/cases/c-abi/c_call_mark_handoff_entries', blocking)
    write(blocking, {'src/entry.test.kova': '#c(blocks)\ntest "handoff" {\n    set_stamp(3)\n}\n'})
    check(blocking, {'src/real.test.kova': 'import std\n\ntest "real" (io: std::Io) {\n    taskgroup (io) {\n        spawn set_stamp(3)\n    }\n}\n'})

    # An earlier callback must not take the symbol cached callers use for widen,
    # even if the first spelling interned for the C type changes too.
    def callback(name, call, offset):
        return f'''import c
import std::testing

export fn {name}(byte: u8) i32 {{
    return i32(byte) + {offset}
}}

#c(never_blocks)
test "{name}" {{
    testing::expect(c::{call}({name}) == {200 + offset})
}}
'''

    callbacks = root / 'callbacks'
    write(callbacks, {'kova.toml': holes.TOML.format('callbacks'),
                      'c.h': '#include <stdint.h>\n'
                             'static inline int call_char(int (*f)(char)) { return f((char)200); }\n'
                             'static inline int32_t alias_char(int32_t (*f)(char)) { return f((char)200); }\n',
                      'src/c.test.kova': callback('widen', 'call_char', 0)})
    check(callbacks, {'src/b.test.kova': callback('other', 'call_char', 1)})
    check(callbacks, {'src/a.test.kova': callback('first', 'alias_char', 2)})

    # Linux u64 is unsigned long. Adapting unsigned long long needs a C bridge.
    def bridge(name, expected):
        return f'''import c
import std::ptr
import std::testing

#c(never_blocks)
test "{name}" {{
    let f: export fn(u64) u64 = c::{name}
    testing::expect(ptr::call(f, u64(4)) == {expected})
}}
'''

    bridges = root / 'bridges'
    write(bridges, {'kova.toml': holes.TOML.format('bridges'),
                    'c.h': 'static inline unsigned long long twice(unsigned long long n) { return n * 2; }\n'
                           'static inline unsigned long long once(unsigned long long n) { return n; }\n',
                    'src/b.test.kova': bridge('twice', 8)})
    check(bridges, {'src/a.test.kova': bridge('once', 4)})


def fragment_probe(kova):
    """Require both a semantic summary and a fragment hit for each unchanged body."""
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, XDG_CACHE_HOME=tmp, KOVA_CACHE='1', KOVA_INTERNAL_CACHE_STATS='1')
        src = Path(tmp) / 'test.kova'
        # Without the library's code pack: two package summaries and four
        # fragments, main, answer and two cleanup steps. Only the array step
        # references the String step. Verification compares each hit of the
        # exact world with a fresh build.
        counted = dict(env, KOVA_INTERNAL_NO_STD_PACK='1')
        for mode, value, world in [('prime', 1, ('new', 0, 2, 0, 4)), ('verify', 2, ('exact', 1, 1, 3, 1)), ('reuse', 2, ('exact', 2, 0, 4, 0))]:
            src.write_text(f'''struct Cell {{
    value: ?u8,
}}

fn answer() ?u8 {{
    return {value}
}}

fn main() u8 {{
    var cell: Cell = Cell{{ value: null }}
    cell.value = answer()
    let n: u8 = cell.value ?? 0
    let texts: [_]String = ["${{n}}", "0"]
    if cell.value == n && cell.value != null && texts[0] != texts[1] {{
        return n
    }}
    return 0
}}
''')
            counted['KOVA_CACHE_VERIFY'] = '1' if mode == 'verify' else '0'
            p = subprocess.run([kova, 'run', src.name], cwd=tmp, env=counted, capture_output=True, text=True, timeout=60)
            if p.returncode != value or p.stdout:
                raise RuntimeError(f'{mode}: {p}')
            if package_world(p, 'fragment') != world:
                raise RuntimeError(f'{mode}: {p.stderr}')
        # The summary is shared, but a hosted fragment cannot supply a written image.
        counted['KOVA_CACHE_VERIFY'] = '0'
        p = subprocess.run([kova, 'build', src.name], cwd=tmp, env=counted, capture_output=True, text=True, timeout=60)
        if p.returncode or package_world(p, 'fragment') != ('exact', 2, 0, 0, 4):
            raise RuntimeError(f'new form: {p}')
        # Compare code emitted from rematerialized bodies with a full check.
        p = subprocess.run([kova, 'build', src.name], cwd=tmp, env=dict(counted, KOVA_CACHE_VERIFY='1'),
                           capture_output=True, text=True, timeout=60)
        if p.returncode or package_world(p, 'fragment') != ('exact', 2, 0, 4, 0):
            raise RuntimeError(f'verify new form: {p}')
        # Exercise ordinary replay too: verification alone never takes a summary
        # hit. Change a declaration in another file, then force code misses by
        # switching image forms and verify the newly emitted fragments.
        for case, (before, after, _) in holes.replay_edits().items():
            root = Path(tmp) / case
            for tree, status in [(before, 9), (after, 7)]:
                write(root, tree)
                p = subprocess.run([kova, 'run', '.'], cwd=root / 'pkg', env=env, capture_output=True, text=True, timeout=60)
                if p.returncode != status or p.stdout:
                    raise RuntimeError(f'{case}, expected {status}: {p}')
            for verify in ('0', '1'):
                p = subprocess.run([kova, 'build', '.'], cwd=root / 'pkg', env=dict(env, KOVA_CACHE_VERIFY=verify),
                                   capture_output=True, text=True, timeout=60)
                if p.returncode:
                    raise RuntimeError(f'{case}, verify={verify}: {p}')
                if verify == '1':
                    require_fragment_hit(p, case)
                # Four package summaries, including main. The first written
                # build must recreate all six fragments; verification then
                # compares them.
                if case == 'recipe-order' and package_world(p, 'fragment') != ('exact', 4, 0, 6 if verify == '1' else 0, 0 if verify == '1' else 6):
                    raise RuntimeError(f'expected replay across image forms: {p}')
        # Exact overloads may change the target; a second scalar overload
        # must still be rejected even with the successful caller in the store.
        root = Path(tmp) / 'overload'
        before, after, _ = holes.operator_edits()['operator-overload']
        duplicate = {'pkg/src/extra.kova': 'fn (a: Score) * (b: u16) Score {\n    return Score{ v: a.v * u8(b) }\n}\n'}
        for edit, status in ((before, 18), (after, 19), (None, 19), (duplicate, 1)):
            if edit is not None:
                write(root, edit)
            p = subprocess.run([kova, 'run', '.'], cwd=root / 'pkg', env=env, capture_output=True, text=True, timeout=60)
            if p.returncode != status or (status == 1 and 'error[duplicate-operator]' not in p.stderr):
                raise RuntimeError(f'operator overload, expected {status}: {p}')
            if edit is None:
                require_fragment_hit(p, 'operator overload')
        if sys.platform == 'linux':
            generated_entry_probe(kova, Path(tmp), env)
        else:
            print('fragment cache: skipped generated entries (Linux C ABI and blocking wrappers)')
        # A stale fragment returns the old constant.
        constant = 'const LIMIT: u8 = {}\n\nfn get() u8 {{\n    return LIMIT\n}}\n\nfn main() u8 {{\n    return get()\n}}\n'
        stale = Path(tmp) / 'stale'
        stale.mkdir()
        stale_control(kova, stale, 'run', constant.format(1), constant.format(2),
                      lambda p: p.returncode == 1, 'package world fragment mismatch')
        # A read outside the body key vetoes the body's publication whenever
        # containment samples it.
        outside = Path(tmp) / 'outside'
        outside.mkdir()
        write(outside, {'main.kova': OUTSIDE_READ})
        for sample, written in (('1', 0), ('1000000007', 2)):
            options = dict(env, XDG_CACHE_HOME=str(outside / sample), KOVA_INTERNAL_CONTAIN_SAMPLE=sample,
                           KOVA_INTERNAL_CONTAIN_NO_ROOTS='1', KOVA_CACHE_VERIFY='0')
            p = subprocess.run([kova, 'run', 'main.kova'], cwd=outside, env=options, capture_output=True, text=True, timeout=60)
            world = package_world(p, 'fragment')
            if p.returncode or not world or world[0] != 'new' or world[4] != written:
                raise RuntimeError(f'sampled containment, one body in {sample}: {p}')
        # Coverage and specialization reports describe complete checked trees.
        reports = Path(tmp) / 'reports'
        reports.mkdir()
        env.pop('KOVA_INTERNAL_CACHE_STATS')
        env['KOVA_INTERNAL_BACKEND_REPORT'] = str(reports)
        env['KOVA_INTERNAL_INSTANCE_CENSUS'] = '1'
        observations = []
        for flags in (['--no-cache'], []):
            p = subprocess.run([kova, 'build', src.name, *flags], cwd=tmp, env=env,
                               capture_output=True, text=True, timeout=60, check=True)
            report, = reports.glob('*.jsonl')
            observations.append((json.loads(report.read_text())['nonempty_roots'], p.stderr))
            report.unlink()
        if observations[0] != observations[1]:
            raise RuntimeError(f'incomplete reports on a warm build: {observations}')
    print('fragment cache: linked')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('fixed', 'mutations', 'commits', 'suite', 'cache-probe', 'fragment-probe'))
    parser.add_argument('--kova', type=Path, required=True)
    parser.add_argument('--pkg', type=Path, default=Path('bench/lox/kova'))
    parser.add_argument('--std', type=Path, help='mutate this std instead of the package')
    parser.add_argument('--repo', type=Path, default=ROOT)
    parser.add_argument('--commits', type=Path, help='one revision per line, compared with its parent')
    parser.add_argument('--n', type=int, default=100)
    parser.add_argument('--seed', type=int, default=2)
    parser.add_argument('--workers', type=int, default=1)
    parser.add_argument('--form', choices=('test', 'build', 'run', 'check'), default='build')
    args = parser.parse_args()
    args.kova = args.kova.resolve()
    # Count actual body keys and store hits for std too, not pack symbols.
    os.environ['KOVA_INTERNAL_NO_STD_PACK'] = '1'
    if args.mode == 'cache-probe':
        return cache_probe(args.kova)
    if args.mode == 'fragment-probe':
        return fragment_probe(args.kova)
    if args.mode == 'suite':
        # Require real store hits before comparing keys and results.
        cache_probe(args.kova)
    total = stale = hits = 0

    def check(pairs):
        nonlocal total, stale, hits
        for desc, (n, errors) in pairs:
            total += 1
            hits += n
            stale += len(errors)
            if errors or args.mode == 'fixed':
                print(f'{desc}: {n} hits, {len(errors)} stale', *errors, sep='\n  ', flush=True)

    if args.mode in ('fixed', 'suite'):
        check(fixed(args.kova))
    if args.mode == 'mutations':
        check(mutations(args))
    if args.mode == 'commits':
        if not args.commits:
            parser.error('commits needs --commits')
        check(commits(args))
    if args.mode == 'suite':
        for name, std, count in [('bench/lox/kova', False, 500), ('bench/ape/kova', False, 1150),
                                 ('bench/llm_server/kova', False, 350), ('bench/lox/kova', True, 300),
                                 ('bench/llm_server/kova', True, 300)]:
            args.pkg = ROOT / name
            args.std = ROOT / 'lib/std' if std else None
            args.n = count
            args.seed += 1
            print(name, 'std' if std else 'pkg', count, flush=True)
            check(mutations(args))
    # With the store on, verification compares each package world hit with a
    # fresh result: a store that took none observed nothing. A replaced std
    # keeps fine keys alone.
    world = sum(results.observed)
    store = os.environ.get('KOVA_CACHE') != '0'
    std_only = args.mode == 'mutations' and args.std
    print(f'incremental: {total} pairs, {hits} hits, {stale} stale, {world} world hits')
    return int(not total or (not hits and not std_only) or stale != 0 or (store and not world and not std_only))


if __name__ == '__main__':
    raise SystemExit(main())

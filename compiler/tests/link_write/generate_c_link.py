#!/usr/bin/env python3
"""Record cold C links with a native argv/environment observer in front of GCC."""

import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys


def record(kova, source, work, cc, std, *, release=False, refused=False, mixed=False):
    package = work / 'package'
    shutil.copytree(source, package)
    if mixed:
        # Two package objects in manifest (not filename) order, and two std
        # slots, one with many members.
        main = package / 'src/main.kova'
        text = main.read_text().replace('import std::stdout', 'import std::math\nimport std::stdout')
        main.write_text(text.replace('    let n =', '    try stdout::print("${math::sin(0.75)}\\n", io)\n    let n ='))
        manifest = package / 'kova.toml'
        manifest.write_text(manifest.read_text().replace('["mix.c"]', '["mix.c", "extra.c"]'))
        (package / 'extra.c').write_text('unsigned c_link_mask(void) { return 0x9e3779b9u; }\n')
        mix = package / 'mix.c'
        mix.write_text('unsigned c_link_mask(void);\n' + mix.read_text().replace('0x9e3779b9u', 'c_link_mask()'))
    for folder in ('capture', 'seam', 'zig-out', 'port-out', 'tmp'):
        (work / folder).mkdir()
    capture = work / 'capture'
    env = dict(PATH=f':{cc.parent}:/usr/bin:/bin', CC=f'{cc.name} -pipe', HOME=str(work), TMPDIR=str(work / 'tmp'),
               RECORD_C_TOOL=str(capture), LC_ALL='fr_FR.UTF-8', LANG='en_US.UTF-8',
               PWD='/logical-launch', KOVA_INTERNAL_NO_STD_PACK='1',
               KOVA_INTERNAL_SEAM_FIXTURES=str(work / 'seam'))
    (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
    args = [kova, 'build', f'--out-dir={work / "zig-out"}', str(package)]
    if release:
        args.append('--release')
    run = subprocess.run(args, env=env, capture_output=True)
    if run.returncode != int(refused) or not (work / 'seam/system-0.ksx').is_file():
        raise SystemExit(f'{work.name}: no reference system link ({run.returncode})\n{run.stderr.decode(errors="replace")}')
    if not refused:
        product, = run.stdout.decode().splitlines()
        shutil.copyfile(product, work / 'reference.exe')
    reference = work / 'reference'
    capture.rename(reference)
    capture.mkdir()

    # Only the request, image and aliases are inputs. Keep later sections out
    # of the file that the port opens before it runs.
    ksx = (work / 'seam/system-0.ksx').read_bytes()
    at = 4
    for _ in range(5):  # object directory, object bytes, then three row sections
        at += 4 + struct.unpack_from('<I', ksx, at)[0]
    (work / 'system-input.ksx').write_bytes(ksx[:at])
    label_stages(reference, std)


def label_stages(reference, std):
    # Replace only private file paths. Identify each join by the source that
    # wrote its first member; do not sort the members or the joins.
    # A generated C header-check translation unit belongs to C declaration
    # checking, not to the package objects fed to this link.
    compiled = {p.read_bytes(): os.fsencode(p.stem) for p in reference.glob('*.path')
                if not p.name.endswith('c.h.check.c.path')}
    places = {p: b'<source:' + name + b'>' for p, name in compiled.items()}
    remaining = {os.fsdecode(name) for name in compiled.values()}
    (reference / 'sources').write_text(''.join(name + '\n' for name in sorted(remaining)))
    stages = []
    for stage in (reference / 'stages').read_text().splitlines():
        if stage.startswith('source:'):
            remaining.remove(stage.removeprefix('source:'))
            continue
        if remaining:
            raise SystemExit(f'{reference}: {stage} launched before C sources completed: {sorted(remaining)}')
        if stage == 'link':
            stages.append(stage)
            continue
        raw = (reference / f'{stage}.argv').read_bytes().split(b'\0')
        into = raw.index(b'-o') + 1
        # The source argv still holds the path under std, not just its basename.
        first = os.fsdecode(compiled[raw[into + 1]])
        source = (reference / f'{first}.argv').read_bytes().split(b'\0')
        parent = Path(os.fsdecode(source[source.index(b'-c') + 1])).parent
        while parent != Path('.') and not (std / parent / 'c.h').is_file():
            parent = parent.parent
        if parent == Path('.'):
            raise SystemExit(f'{reference}: no std module owns {first}')
        label = f'join-{parent.as_posix().replace("/", ":")}'
        stages.append(label)
        places[raw[into]] = os.fsencode(f'<{label}>')
        (reference / f'{label}.argv').write_bytes(b'\0'.join(places.get(w, w) for w in raw))
        for suffix in ('env', 'o'):
            (reference / f'{stage}.{suffix}').rename(reference / f'{label}.{suffix}')
    (reference / 'stages').write_text(''.join(s + '\n' for s in stages))
    raw = (reference / 'link.argv').read_bytes().split(b'\0')
    places[raw[raw.index(b'-o') + 1]] = b'<output>'
    kova, = (w for w in raw if w.endswith(b'/kova-code.o'))
    places[kova] = b'<kova>'
    (reference / 'link.argv').write_bytes(b'\0'.join(places.get(w, w) for w in raw))


def plain_package(pkg, sources):
    (pkg / 'src').mkdir(parents=True)
    items = ', '.join(f'"{name}"' for name in sources)
    (pkg / 'kova.toml').write_text(f'name = "plain"\nversion = "0.1.0"\n\n[c]\nsources = [{items}]\n')
    (pkg / 'src/main.kova').write_text('''\
import std
import std::math
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("${math::sin(0.75)}\\n", io)
}
''')
    for name, text in sources.items():
        (pkg / name).write_text(text)


def record_diagnostics(kova, root, cc):
    failures = {
        'duplicate-sources': (
            'c-link', {
                'z.c': 'int c_spelling __asm__("zed") = 1; int alpha = 2, _Reserved = 3, just_weak = 4;\n',
                'common.S': '.comm zed,4,4\n.comm alpha,4,4\n.comm _Reserved,4,4\n.weak just_weak\n'
                            '.data\njust_weak: .long 4\n.section .note.GNU-stack,"",@progbits\n',
                'a.c': 'int alpha = 5;\n',
            },
        ),
        'duplicate-std': (
            'c-link', {'z.c': 'double kova_math_sin(double x) { return x; }\n'},
        ),
        'runtime-name': (
            'c-name', {
                'z.c': 'void kova_panic(void); void copy_failed(void) __asm__("kova_copy_run_fail");\n'
                       'void (*use_panic)(void) = kova_panic;\n'
                       'void (*use_copy)(void) = copy_failed;\nint competing = 1;\n',
                'a.c': 'void panic_name(void) __asm__("kova_panic");\n'
                       '__attribute__((weak)) void panic_name(void) {}\nint competing = 2;\n',
            },
        ),
    }
    for key, (category, sources) in failures.items():
        work = root / key
        pkg = work / 'package'
        plain_package(pkg, sources)
        (work / 'port-out').mkdir()
        (work / 'tmp').mkdir()
        capture = work / 'capture'
        capture.mkdir()
        env = dict(PATH='/usr/bin:/bin', CC=str(cc), HOME=str(work), TMPDIR=str(work / 'tmp'),
                   RECORD_C_TOOL=str(capture), LC_ALL='C', KOVA_INTERNAL_NO_STD_PACK='1')
        (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
        run = subprocess.run([kova, 'build', f'--out-dir={work / "zig-out"}', '.'], cwd=pkg,
                             env=env, capture_output=True)
        if run.returncode != 1 or run.stdout or f'error[{category}]'.encode() not in run.stderr:
            raise SystemExit(f'{key}: reference did not diagnose {category}: {run}')
        if (capture / 'link.argv').exists():
            raise SystemExit(f'{key}: reference launched the link driver before diagnosing {category}')
        capture.rename(work / 'reference')
        capture.mkdir()
        (work / 'stderr').write_bytes(run.stderr)


def append(path, text):
    with path.open('a') as f:
        f.write(text)


def record_origins(kova, cases, root, cc):
    def prepare(key, original):
        work = root / key
        pkg = work / 'package'
        shutil.copytree(cases / original, pkg, ignore=shutil.ignore_patterns('expected.txt', '*.test.kova', 'tests.txt'))
        return work, pkg

    def build(work, pkg, *, diagnoses, extra=''):
        for folder in ('capture', 'seam', 'port-out', 'tmp'):
            (work / folder).mkdir()
        capture = work / 'capture'
        env = dict(PATH='/usr/bin:/bin', CC=f'{cc}{extra}', HOME=str(work), TMPDIR=str(work / 'tmp'),
                   RECORD_C_TOOL=str(capture), LC_ALL='C', KOVA_INTERNAL_NO_STD_PACK='1',
                   KOVA_INTERNAL_SEAM_FIXTURES=str(work / 'seam'),
                   KOVA_INTERNAL_CHECKED_BODIES=str(work / 'seam/bodies.tsv'),
                   KOVA_INTERNAL_CORE_GRAPHS=str(work / 'seam/graphs.tsv'),
                   KOVA_INTERNAL_CORE_GRAPH_ROWS=str(work / 'seam/graphs.rows'))
        (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
        ran = subprocess.run([kova, 'build', f'--out-dir={work / "zig-out"}', '.'], cwd=pkg,
                             env=env, capture_output=True)
        if (ran.returncode != 1 or ran.stdout or (capture / 'link.argv').exists()
                or not (work / 'seam/core-0.ksc').is_file()
                or any(marker.encode() not in ran.stderr for marker in diagnoses)):
            raise SystemExit(f'{work.name}: expected pre-link diagnostics {diagnoses}: {ran}')
        capture.rename(work / 'objects')
        capture.mkdir()
        (work / 'stderr').write_bytes(ran.stderr)

    work, pkg = prepare('runtime-origins', 'err_c_name_runtime')
    append(pkg / 'c.h', '''
#ifdef LINK_NAMES_WITNESS
void kova_free_alloc(void);
void kova_panic(const char *, const char *);
static inline int wrapped(void) {
    kova_free_alloc();
    kova_panic("side", "c.h");
    return 4;
}
#else
static inline int wrapped(void) { return 4; }
#endif
''')
    names = pkg / 'src/names.kova'
    names.write_text(names.read_text().replace('import c\n', 'import c\nimport dep\n'))
    append(names, '''
#c(never_blocks)
fn main() {
    foreign_name()
    c::wrapped()
    dep::value()
}
''')
    append(pkg / 'kova.toml', '\n[deps]\ndep = { path = "local/dep" }\n')
    dep = pkg / 'local/dep'
    (dep / 'src').mkdir(parents=True)
    (dep / 'kova.toml').write_text('name = "dep"\nversion = "0.1.0"\n\n[c]\nsources = ["dep.c"]\n')
    (dep / 'c.h').write_text('int dep_value(void);\nvoid named_in_dep(void) __asm__("kova_load_fail");\n')
    (dep / 'dep.c').write_text('void kova_inline_panic(void);\n'
                               'int dep_value(void) { kova_inline_panic(); return 1; }\n')
    (dep / 'src/value.kova').write_text('import c\n\n#c(never_blocks)\n'
                                      'pub fn value() i32 {\n    return c::dep_value()\n}\n')
    append(pkg / 'names.c', 'void competing_export(void) __asm__("kova_alloc");\n'
           '__attribute__((weak)) void competing_export(void) {}\nint duplicate = 1;\n')
    append(pkg / 'uses.c', 'void kova_copy_run_fail(void);\n'
           'void use_declared_runtime(void) { kova_copy_run_fail(); }\n'
           'int duplicate = 2;\n')
    build(work, pkg, extra=' -DLINK_NAMES_WITNESS', diagnoses=(
        'the C name of this export', 'the symbol `c.h` gives `counted`',
        'the C kova compiles to call `c.h`', 'the C source `names.c` defines',
        'the C source `uses.c` uses', 'the symbol `dep@0.1.0/c.h` gives `named_in_dep`',
        'the C source `dep.c` uses'))

    work, pkg = prepare('header-definitions', 'err_c_link_twice')
    append(pkg / 'src/twice.kova', '\nfn main() {\n    doubled_bump()\n}\n')
    append(pkg / 'c.h', '\nextern int declared_only;\n')
    for name in ('a.c', 'b.c'):
        append(pkg / 'vendor' / name, '\nint declared_only;\n')
    build(work, pkg, diagnoses=('`c.h` defines `doubled` with a symbol',
          '`c.h` defines `counter` with a symbol', '`c.h` declares it',
          "the C file kova compiles to call `c.h`'s inline functions"))

    work, pkg = prepare('export-dependencies', 'err_c_export_std_name')
    angles = pkg / 'src/angles.kova'
    angles.write_text('import c\n' + angles.read_text())
    append(angles, '\n#c(never_blocks)\nfn main() {\n    call_dep()\n    c::keep_header()\n}\n')
    append(pkg / 'kova.toml', '\n[c]\nsources = ["mine.c"]\n')
    (pkg / 'c.h').write_text('int call_dep(void) { return 9; }\n'
                             'static inline int keep_header(void) { return 1; }\n')
    (pkg / 'mine.c').write_text('#include "c.h"\nint shared_count;\n')
    dep = pkg / 'local/dep'
    append(dep / 'kova.toml', '\n[c]\nsources = ["dep_a.c", "dep_b.c"]\n')
    (dep / 'dep_a.c').write_text('int shared_count, dependency_count;\n')
    (dep / 'dep_b.c').write_text('int dependency_count;\n')
    build(work, pkg, diagnoses=('the C of `std::math`', 'the definition in `mine.c`',
          'would reach this export', 'fix the local package at `local/dep`',
          '`mine.c` defines `shared_count`'))


root, kova, repo = map(Path, sys.argv[1:])
if sys.platform == 'linux' and platform.machine() == 'x86_64':
    root.mkdir(parents=True)
    cc = root / 'gcc'
    subprocess.run(['/usr/bin/gcc', '-std=c17', '-Wall', '-Wextra', '-Werror',
                    Path(__file__).resolve().parents[1] / 'c_compile/recorder.c', '-o', cc], check=True)
    witnesses = repo / 'tools/selfhost/witnesses'
    std = repo / 'lib/std'
    record(kova, repo / 'tests/cases/c-abi/c_narrow_args_program', root / 'c-narrow', cc, std)
    record(kova, witnesses / 'c_link', root / 'c-link-dev', cc, std, mixed=True)
    record(kova, witnesses / 'c_link', root / 'c-link-release', cc, std, release=True, mixed=True)
    record(kova, witnesses / 'c_link_absent', root / 'c-link-absent', cc, std, refused=True)
    plain = root / 'plain-input'
    plain_package(plain, {'z.c': '__attribute__((weak)) int entry = 1;\n', 'a.c': 'int entry = 2;\n'})
    record(kova, plain, root / 'c-plain', cc, std)
    record_diagnostics(kova, root, cc)
    record_origins(kova, repo / 'tests/cases/c-abi', root, cc)

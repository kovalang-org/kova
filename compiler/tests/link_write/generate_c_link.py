#!/usr/bin/env python3
"""Record cold C links with a native argv/environment observer in front of GCC."""

import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
from generate_library import record_libraries


def checked_env(work):
    return dict(KOVA_INTERNAL_CHECKED_BODIES=str(work / 'seam/bodies.tsv'),
                KOVA_INTERNAL_CORE_GRAPHS=str(work / 'seam/graphs.tsv'),
                KOVA_INTERNAL_CORE_GRAPH_ROWS=str(work / 'seam/graphs.rows'))


def record(kova, source, work, cc, std, *, release=False, refused=False, mixed=False,
           checked=False, source_errors=()):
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
    for i, path in enumerate(source_errors):
        broken = package / path
        # Zig schedules larger inputs first, but reports in link-slot order.
        padding = '\n/*' + ' ' * (1024 * i) + '*/\n' if i else ''
        broken.write_text(f'#error broken {broken.name}\n' + broken.read_text() + padding)
    for folder in ('capture', 'seam', 'zig-out', 'port-out', 'tmp'):
        (work / folder).mkdir()
    capture = work / 'capture'
    env = dict(PATH=f':{cc.parent}:/usr/bin:/bin', CC=f'{cc.name} -pipe', HOME=str(work), TMPDIR=str(work / 'tmp'),
               RECORD_C_TOOL=str(capture), LC_ALL='fr_FR.UTF-8', LANG='en_US.UTF-8',
               PWD='/logical-launch', KOVA_INTERNAL_NO_STD_PACK='1',
               KOVA_INTERNAL_SEAM_FIXTURES=str(work / 'seam'))
    if checked:
        env.update(checked_env(work))
    (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
    args = [kova, 'build', f'--out-dir={work / "zig-out"}', '.' if source_errors else str(package)]
    if release:
        args.append('--release')
    run = subprocess.run(args, cwd=package if source_errors else None, env=env, capture_output=True)
    if source_errors:
        first = Path(source_errors[0]).name
        later = [Path(path).name for path in source_errors[1:]]
        if (run.returncode != 1 or run.stdout or (capture / 'link.argv').exists()
                or run.stderr.count(b'error[c-source]') != 1 or f'broken {first}'.encode() not in run.stderr
                or any(f'broken {name}'.encode() in run.stderr for name in later)):
            raise SystemExit(f'{work.name}: expected one error for {first}, before link: {run}')
        (work / 'stderr').write_bytes(run.stderr)
    elif run.returncode != int(refused) or not (work / 'seam/system-0.ksx').is_file():
        raise SystemExit(f'{work.name}: no reference system link ({run.returncode})\n{run.stderr.decode(errors="replace")}')
    if checked and not (work / 'seam/core-0.ksc').is_file():
        raise SystemExit(f'{work.name}: no checked module for the C link preflight')
    if not refused and not source_errors:
        product, = run.stdout.decode().splitlines()
        shutil.copyfile(product, work / 'reference.exe')
    reference = work / 'reference'
    capture.rename(reference)
    capture.mkdir()
    if not source_errors:
        input_image(work)
        label_stages(reference, std)


def input_image(work):
    # Only the request, image and aliases are inputs. Keep later sections out
    # of the file that the port opens before it runs.
    ksx = (work / 'seam/system-0.ksx').read_bytes()
    at = 4
    for _ in range(5):  # object directory, object bytes, then three row sections
        at += 4 + struct.unpack_from('<I', ksx, at)[0]
    (work / 'system-input.ksx').write_bytes(ksx[:at])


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


def copy_case(cases, root, key, name):
    work = root / key
    pkg = work / 'package'
    shutil.copytree(cases / name, pkg, ignore=shutil.ignore_patterns('expected.txt', '*.test.kova', 'tests.txt'))
    return work, pkg


def record_failure(kova, cc, work, pkg, *, extra='', diagnoses, linked=False, settings=None):
    for folder in ('capture', 'seam', 'port-out', 'tmp'):
        (work / folder).mkdir()
    capture = work / 'capture'
    env = dict(PATH='/usr/bin:/bin', CC=f'{cc}{extra}', HOME=str(work), TMPDIR=str(work / 'tmp'),
               RECORD_C_TOOL=str(capture), LC_ALL='C', KOVA_INTERNAL_NO_STD_PACK='1',
               KOVA_INTERNAL_SEAM_FIXTURES=str(work / 'seam'), **checked_env(work))
    env.update(settings or {})
    (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
    ran = subprocess.run([kova, 'build', f'--out-dir={work / "zig-out"}', '.'], cwd=pkg,
                         env=env, capture_output=True)
    launched = (capture / 'link.argv').is_file()
    if (ran.returncode != 1 or ran.stdout or launched != linked
            or not (work / 'seam/core-0.ksc').is_file()
            or any(marker.encode() not in ran.stderr for marker in diagnoses)):
        raise SystemExit(f'{work.name}: expected {diagnoses} (link launch: {linked}): {ran}')
    if linked:
        input_image(work)
    capture.rename(work / 'objects')
    capture.mkdir()
    (work / 'stderr').write_bytes(ran.stderr)


def record_origins(kova, cases, root, cc):
    work, pkg = copy_case(cases, root, 'runtime-origins', 'err_c_name_runtime')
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
    record_failure(kova, cc, work, pkg, extra=' -DLINK_NAMES_WITNESS', diagnoses=(
        'the C name of this export', 'the symbol `c.h` gives `counted`',
        'the C kova compiles to call `c.h`', 'the C source `names.c` defines',
        'the C source `uses.c` uses', 'the symbol `dep@0.1.0/c.h` gives `named_in_dep`',
        'the C source `dep.c` uses'))

    work, pkg = copy_case(cases, root, 'header-definitions', 'err_c_link_twice')
    append(pkg / 'src/twice.kova', '\nfn main() {\n    doubled_bump()\n}\n')
    append(pkg / 'c.h', '\nextern int declared_only;\n')
    for name in ('a.c', 'b.c'):
        append(pkg / 'vendor' / name, '\nint declared_only;\n')
    record_failure(kova, cc, work, pkg, diagnoses=('`c.h` defines `doubled` with a symbol',
          '`c.h` defines `counter` with a symbol', '`c.h` declares it',
          "the C file kova compiles to call `c.h`'s inline functions"))

    work, pkg = copy_case(cases, root, 'export-dependencies', 'err_c_export_std_name')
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
    record_failure(kova, cc, work, pkg, diagnoses=('the C of `std::math`', 'the definition in `mine.c`',
          'would reach this export', 'fix the local package at `local/dep`',
          '`mine.c` defines `shared_count`'))


def make_archive(output, *sources):
    objects = []
    for source in sources:
        obj = output.parent / (source.stem + '.o')
        subprocess.run(['/usr/bin/gcc', '-fPIC', '-c', source, '-o', obj], check=True)
        objects.append(obj)
    subprocess.run(['/usr/bin/ar', 'rcs', output, *objects], check=True)


def record_failed_links(kova, cases, root, cc):
    for key, extra in [('archive-gnu', ''), ('archive-lld', ' -fuse-ld=lld')]:
        if extra and not shutil.which('ld.lld', path='/usr/bin:/bin'):
            continue
        work, pkg = copy_case(cases, root, key, 'err_c_lib_defined_twice')
        append(pkg / 'src/lib_twice.kova', '\n#c(never_blocks)\nfn main() {\n    counted()\n    c::another()\n}\n')
        append(pkg / 'c.h', '\nint another(void);\n')
        libs = pkg / 'libs'
        # tally.o is earlier in the archive, but another.o sorts first by
        # name. Both clashes have the same manifest location.
        other = libs / 'tally/another.c'
        other.write_text('int shared_again = 1; int another(void) { return 1; }\n')
        append(libs / 'more/more.c', '\nint shared_again = 2;\n')
        make_archive(libs / 'libtally.a', libs / 'tally/tally.c', libs / 'tally/spare.c', other)
        make_archive(libs / 'libmore.a', libs / 'more/more.c')
        record_failure(kova, cc, work, pkg, extra=extra, linked=True,
                       settings={'LIBRARY_PATH': str(libs)},
                       diagnoses=('libtally.a(tally.o)', 'libtally.a(another.o)', 'libmore.a(more.o)',
                                  'the C name of this export', '4 errors'))

    work, pkg = copy_case(cases, root, 'undefined-c', 'err_c_link')
    append(pkg / 'src/inline.kova', '\nfn main() {\n    checksum_twice()\n    checksum()\n}\n')
    record_failure(kova, cc, work, pkg, linked=True,
                   diagnoses=('which `c.h` declares', 'which `c.h` defines `inline`', '2 errors'))

    work, pkg = copy_case(cases, root, 'missing-c-libs', 'err_c_lib')
    src = pkg / 'src/absent.kova'
    src.write_text('import dep\n\n' + src.read_text() + '\nfn main() {\n    dep::value()\n}\n')
    manifest = pkg / 'kova.toml'
    manifest.write_text(manifest.read_text().replace('["kova_absent"]', '["kova_absent-long", "kova_absent"]')
                        + '\n[deps]\ndep = { path = "local/dep" }\n')
    dep = pkg / 'local/dep'
    (dep / 'src').mkdir(parents=True)
    (dep / 'kova.toml').write_text('name = "dep"\nversion = "0.1.0"\n\n[c]\nlibs = ["kova_absent"]\n')
    (dep / 'src/value.kova').write_text('pub fn value() i32 {\n    return 1\n}\n')
    record_failure(kova, cc, work, pkg, linked=True,
                   diagnoses=('no C library `kova_absent`', 'no C library `kova_absent-long`',
                              'which the dependency `dep`', '3 errors'))

    work, pkg = copy_case(cases, root, 'partial-link-report', 'err_c_lib')
    append(pkg / 'src/absent.kova', '\nfn main() {}\n')
    # The unlisted library's name extends the listed one. GNU ld says both.
    record_failure(kova, cc, work, pkg, extra=' -lkova_absent-long', linked=True,
                   settings={'LIBRARY_PATH': str(pkg)},
                   diagnoses=('no C library `kova_absent`', 'linker output:', 'cannot find -lkova_absent-long'))

    work, pkg = copy_case(cases, root, 'linker-stdout', 'err_c_lib')
    append(pkg / 'src/absent.kova', '\nfn main() {}\n')
    # Even fully explained stderr cannot hide bytes the driver sends to stdout.
    driver = work / 'driver'
    driver.write_text(f'''#!/bin/sh
for arg do
    if [ "$arg" = -pie ]; then printf 'driver stdout before failure\\n'; break; fi
done
exec "{cc}" "$@"
''')
    driver.chmod(0o755)
    record_failure(kova, driver, work, pkg, linked=True,
                   diagnoses=('no C library `kova_absent`', 'linker output:', 'driver stdout before failure'))

    work, pkg = copy_case(cases, root, 'raw-link-report', 'err_c_lib')
    append(pkg / 'src/absent.kova', '\nfn main() {}\n')
    record_failure(kova, cc, work, pkg, extra=' -Wl,--unrecognized-kova-link-option', linked=True,
                   diagnoses=('error[c-link]: cannot link the native program', '--unrecognized-kova-link-option'))

    work = root / 'header-link-definition'
    pkg = work / 'package'
    (pkg / 'src').mkdir(parents=True)
    (pkg / 'kova.toml').write_text('name = "link_header"\nversion = "0.1.0"\n\n[c]\nsources = ["body.c"]\n')
    (pkg / 'c.h').write_text('int header_value(void) { return 1; }\nvoid call_body(void);\n')
    (pkg / 'body.c').write_text('#include "c.h"\nvoid call_body(void) {}\n')
    (pkg / 'other.c').write_text('int header_value(void) { return 2; }\n')
    (pkg / 'src/main.kova').write_text('import c\n\n#c(never_blocks)\nfn main() {\n    c::call_body()\n}\n')
    archive = pkg / 'libother.a'
    make_archive(archive, pkg / 'other.c')
    record_failure(kova, cc, work, pkg, extra=f' -Wl,--whole-archive,{archive},--no-whole-archive',
                   linked=True, diagnoses=('the linker finds `header_value` defined more than once', '1 error'))

    work, pkg = copy_case(cases, root, 'report-boundaries', 'err_c_lib_defined_twice')
    append(pkg / 'src/lib_twice.kova', '\n#c(never_blocks)\nfn main() {\n    counted()\n}\n')
    append(pkg / 'c.h', '\nint header_value(void) { return 1; }\n')
    # Controlled linker input: a tab is not LLD archive padding, and a blank
    # line ends the run of context. The first-definition suffix takes priority
    # over an earlier ` in:` when choosing the header's detail text.
    report = work / 'report'
    report.write_text("/usr/bin/ld: multiple definition of `header_value' in: detail; first definition\n"
                      '>>> context for the explained line\n'
                      '\n'
                      '>>> context without an explained line\n'
                      'ld.lld: error: duplicate symbol: bump\n'
                      '>>> tally.o:(.text+0x0) in archive /libtally.a\t\n')
    driver = work / 'driver'
    driver.write_text(f'''#!/bin/sh
for arg do
    if [ "$arg" = -pie ]; then
        "{cc}" "$@" -Wl,--unrecognized-kova-link-option 2>/dev/null && exit 0
        cat "{report}" >&2
        exit 1
    fi
done
exec "{cc}" "$@"
''')
    driver.chmod(0o755)
    record_failure(kova, driver, work, pkg, linked=True,
                   diagnoses=("  the linker: multiple definition of `header_value' in: detail\n",
                              '1 error', 'linker output:', 'context without an explained line'))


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
    slots = Path(__file__).resolve().parent / 'fixtures/source-slots'
    record(kova, slots, root / 'c-dependency-slots', cc, std, checked=True)
    dep_errors = ('local/dep/vendor/y_dep.c', 'local/dep/vendor/b_tail.c')
    record(kova, slots, root / 'root-source-error', cc, std,
           source_errors=('vendor/z_step.S', 'vendor/a_finish.c', *dep_errors))
    record(kova, slots, root / 'dependency-source-error', cc, std, source_errors=dep_errors)
    record_diagnostics(kova, root, cc)
    record_origins(kova, repo / 'tests/cases/c-abi', root, cc)

    record_failed_links(kova, repo / 'tests/cases/c-abi', root, cc)

    record_libraries(kova, root)

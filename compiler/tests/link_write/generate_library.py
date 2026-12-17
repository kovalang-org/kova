"""Reference library products and observations; checked inputs live apart."""
import os
from pathlib import Path
import shutil
import subprocess


CASES = ('library-bridge', 'library-runtime-name', 'library-duplicates',
         'library-header-clash', 'library-side-error')


def record_libraries(kova, root):
    tools = root / 'library-tools'
    tools.mkdir()
    for tool in ('gcc', 'clang', 'ar'):
        path = tools / tool
        shutil.copyfile(Path(__file__).with_name('library_observer.py'), path)
        path.chmod(0o755)
    for key in CASES:
        record_library(kova, root / key, tools, key)


def record_library(kova, work, tools, key):
    pkg = work / 'package'
    shutil.copytree(Path(__file__).with_name('fixtures') / 'library-bridge', pkg)
    root_c = pkg / 'vendor/root.c'
    dep = pkg / 'local/dep'
    if key in ('library-runtime-name', 'library-duplicates'):
        add(root_c, '\nint two_packages = 1;\nint bridge_value = 2;\n')
        add(dep / 'vendor/step.c', '\nint two_packages = 3;\n')
    if key == 'library-runtime-name':
        add(dep / 'vendor/step.c', 'void kova_panic(void) {}\nvoid kova_load_fail(void) {}\n')
    if key == 'library-header-clash':
        for header in (pkg / 'c.h', dep / 'c.h'):
            add(header, '\nint common_header(void) { return 1; }\n')
    if key == 'library-side-error':
        for header, result in ((pkg / 'c.h', 'root_apply'), (dep / 'c.h', 'dep_wrap')):
            text = header.read_text().replace(f'uint32_t {result}(', f'WRAP_RESULT {result}(')
            header.write_text('''\
#ifdef __ARO_EMULATE__
#define WRAP_RESULT uint32_t
#else
#define WRAP_RESULT int32_t
#endif
''' + text)
        add(dep / 'c.h', '''\
struct dep_sample { uint32_t first, second; };
#ifdef __ARO_EMULATE__
#define dep_field first
#else
#define dep_field second
#endif
''')
        value = dep / 'src/value.kova'
        value.write_text(value.read_text().replace('    return ptr::call(f, n)',
                          '    let sample = c::struct_dep_sample.zero()\n'
                          '    return ptr::call(f, n) +% sample.dep_field'))
        root_c.write_text('unsigned int root_apply(unsigned int (*apply)(unsigned int), unsigned int n) '
                          '{ return apply(n); }\n')
    for folder in ('expected', 'capture', 'seam', 'zig-out', 'port-out', 'products', 'tmp'):
        (work / folder).mkdir()
    cap = work / 'capture'
    seam = work / 'seam'
    # GCC escapes the apostrophe in the macro-field assertion message; Clang
    # prints it verbatim, so the reference recognizes the failure as an assertion.
    driver = 'clang' if key == 'library-side-error' else 'gcc'
    env = dict(PATH=f'{tools}:/usr/bin:/bin', CC=f'{tools}/{driver} -pipe', HOME=str(work),
               TMPDIR=str(work / 'tmp'), LC_ALL='C', LIBRARY_ROWS=str(cap))
    (work / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
    ran = subprocess.run([kova, 'build', f'--out-dir={work / "zig-out"}', '.'], cwd=pkg,
                         env=dict(env, KOVA_INTERNAL_NO_STD_PACK='1', KOVA_INTERNAL_SEAM_FIXTURES=str(seam),
                                  KOVA_INTERNAL_CHECKED_BODIES=str(seam / 'bodies.tsv'),
                                  KOVA_INTERNAL_CORE_GRAPHS=str(seam / 'graphs.tsv'),
                                  KOVA_INTERNAL_CORE_GRAPH_ROWS=str(seam / 'graphs.rows')),
                         capture_output=True)
    if not all((seam / f).is_file() for f in ('core-0.ksc', 'fragments-0.kfr')):
        raise SystemExit(f'{key}: no checked library inputs: {ran}')
    expected = work / 'expected'
    if key == 'library-bridge':
        if ran.returncode or ran.stderr:
            raise SystemExit(f'{key}: no reference library: {ran}')
        (cap / 'member.o').write_bytes(subprocess.check_output(
            ['/usr/bin/ar', 'p', work / 'zig-out/libbridge_witness.a']))
    else:
        kind = {'library-runtime-name': b'c-name', 'library-duplicates': b'c-link',
                'library-header-clash': b'c-link', 'library-side-error': b'c-disagree'}[key]
        if ran.returncode != 1 or ran.stdout or b'error[' + kind + b']' not in ran.stderr:
            raise SystemExit(f'{key}: no reference refusal: {ran}')
        if key == 'library-side-error' and not any(
            line.startswith(b'dep@0.1.0/c.h:') and b'error[c-disagree]' in line and
            b'`dep_field` at offset' in line for line in ran.stderr.splitlines()
        ):
            raise SystemExit(f'{key}: no package-relative macro-field diagnostic: {ran}')
        if (cap / 'reach.argv').exists() or any((work / 'zig-out').iterdir()):
            raise SystemExit(f'{key}: reference reached assembly or wrote a final product')
        (expected / 'stderr').write_bytes(ran.stderr)
    normalize_library_argv(cap, expected)
    for path in cap.iterdir():
        shutil.move(path, expected / path.name)


def normalize_library_argv(cap, expected):
    paths = {p.read_bytes(): b'<' + os.fsencode(p.stem) + b'>' for p in cap.glob('*.path')}
    for stage in ('reach', 'join', 'archive', 'shared'):
        file = cap / f'{stage}.argv'
        if not file.exists():
            continue
        words = file.read_bytes().split(b'\0')
        out = 2 if stage == 'archive' else words.index(b'-o') + 1
        paths[words[out]] = b'<' + os.fsencode(Path(os.fsdecode(words[out])).name) + b'>'
        if stage == 'reach':
            paths[words[out + 1]] = b'<bridge_witness.o>'
        (expected / file.name).write_bytes(b'\0'.join(paths.get(w, w) for w in words))
        file.unlink()


def add(path, text):
    with path.open('a') as f:
        f.write(text)

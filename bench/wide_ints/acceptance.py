"""Check integer diagnostics, target selection and incremental edits. Run with the path to kova."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile


# A narrow subject or field must not silently take only the low word of a wide value.
HIGH = 2**128 + 5
CASES = {
    'pattern': (f'fn f(x: u64) u8 {{ match x {{ {HIGH} => return 1\n_ => return 0 }} }}', 'f(5)', 'literal-range'),
    'endpoint': (f'fn f(x: u64) u8 {{ match x {{ 0..={HIGH} => return 1\n_ => return 0 }} }}', 'f(5)', 'literal-range'),
    'negative': ('', 'u256(-1)', 'literal-range'),
    'narrow': (f'struct Row {{ x: u64 = {HIGH}, }}', 'Row{ .. }.x', 'literal-range'),
    'narrow_sum': (f'struct Row {{ x: u64 = {HIGH} + 1, }}', 'Row{ .. }.x', 'literal-range'),
}


def check(kova, path):
    failed = []
    for name, (decl, expr, diagnostic) in CASES.items():
        path.write_text(f'''import std
import std::stdout
{decl}
fn main(io: std::Io) !std::IoError {{
    try stdout::print("${{{expr}}}\\n", io)
}}
''')
        for args in (['check', '--release'], ['build', '--release', f'--out-dir={path.parent}']):
            result = sp.run([kova, *args, path], capture_output=True, text=True)
            output = result.stdout + result.stderr
            if result.returncode != 1 or f'error[{diagnostic}]' not in output:
                print(name, args[0], result.returncode, output[:240])
                failed.append(name)
    if failed:
        raise SystemExit(f'failed: {failed}')
    print(f'{len(CASES)} refusals checked')


def check_targets(kova, path):
    targets = ('linux-x86_64', 'linux-arm64', 'macos-x86_64', 'macos-arm64', 'windows-x86_64', 'windows-arm64',
               'browser-wasm', 'android-arm64', 'android-x86_64', 'ios-arm64')
    cases = (
        'fn main() { if u256(5) == 3 { panic("unexpected") } }',
        'struct Inner { x: ?u128, }\nstruct Outer { inner: Inner, }',
        'import std::math\nfn main() { if math::mul_div(u64(3), 4, 2) != 6 { panic("unexpected") } }',
        'import std::math\nfn main() { if math::mul_mod(u64(3), 4, 5) != 2 { panic("unexpected") } }',
    )
    for program in cases:
        path.write_text(program + '\n')
        for target in targets:
            sp.run([kova, 'check', f'--target={target}', path], stdout=sp.DEVNULL, check=True)
    print(f'{len(targets) * len(cases)} target checks passed')


def check_incremental(kova, root):
    dep = root / 'local/dep'
    for name, package in [('app', root), ('dep', dep)]:
        (package / 'src').mkdir(parents=True)
        dependencies = '\n[deps]\ndep = { path = "local/dep" }\n' if name == 'app' else ''
        (package / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n{dependencies}')
    main = root / 'src/main.kova'
    lib = dep / 'src/lib.kova'
    main.write_text('import dep\nfn main() { if dep::quotient(dep::number()) != 1 { panic("unexpected") } }\n')
    for ty, value in [('u64', '3'), ('u128', '1 << 100'), ('u64', '3')]:
        lib.write_text(f'''import std
pub fn quotient<T: std::Integer>(a: T) T {{ return a / a }}
pub fn number() {ty} {{ return {value} }}
''')
        for _ in range(2):
            sp.run([kova, 'run', root], check=True)
    # Only change the dependency. A stale caller would accept the wider return or
    # keep reporting an error after the return was narrowed again.
    main.write_text('''import dep

fn main() {
    let x: u64 = dep::number()
    if x != 3 {
        panic("bad")
    }
}
''')
    for ty in ('u64', 'u128', 'u64'):
        lib.write_text(f'pub fn number() {ty} {{\n    return 3\n}}\n')
        result = sp.run([kova, 'check', '--release', root], capture_output=True, text=True)
        output = result.stdout + result.stderr
        if ty == 'u128':
            if result.returncode != 1 or 'src/main.kova:4:18: error[type-mismatch]' not in output:
                raise SystemExit('expected the caller to reject a wide return: ' + output)
        elif result.returncode:
            raise SystemExit(output)
    print('cached calls checked across dependency edits')


def check_body_edits(kova, root):
    (root / 'src').mkdir()
    (root / 'kova.toml').write_text('name = "app"\nversion = "0.1.0"\n')
    (root / 'src/main.kova').write_text('fn main() u8 {\n    return u8(number() - 401)\n}\n')
    path = root / 'src/number.kova'
    env = dict(os.environ, KOVA_INTERNAL_REUSE='yes', KOVA_INTERNAL_REUSE_REPORT='1',
               KOVA_INTERNAL_REUSE_MIN='0', KOVA_INTERNAL_INDEX_DIR=str(root / 'index'),
               XDG_CACHE_HOME=str(root / 'cache'))
    # A second body leaves a hole in the slice and takes the file over the edited-head threshold.
    other = 'fn other() u64 {\n    var x: u64 = 1\n' + '    x += 1\n' * 400 + '    return x\n}\n'
    # Keep the caller fixed and make stale code observable even when the edit only changes the high word.
    for ty, shift, value in [('u64', 0, 21), ('u64', 0, 22), ('u128', 100, 23), ('u128', 100, 24),
                             ('i256', 200, 25), ('u64', 0, 22), ('u64', 0, 21)]:
        path.write_text(f'''fn number() u64 {{
    var a: {ty} = {value} << {shift}
    a /= 1 << {shift}
    return u64.wrap(a) + other()
}}

''' + other)
        result = sp.run([kova, 'run', root], env=env, capture_output=True, text=True)
        output = result.stdout + result.stderr
        if result.returncode != value or 'reuse: fault:' in output:
            raise SystemExit(f'{ty}: expected exit {value}, got {result.returncode}: {output}')
        if shift and 'reuse: slice:' not in output:
            raise SystemExit('expected a sliced edit: ' + output)
    print('sliced body edits checked in both directions')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as work:
        check(sys.argv[1], Path(work) / 'input.kova')
        check_targets(sys.argv[1], Path(work) / 'input.kova')
    with tempfile.TemporaryDirectory() as work:
        check_incremental(sys.argv[1], Path(work))
    with tempfile.TemporaryDirectory() as work:
        check_body_edits(sys.argv[1], Path(work))

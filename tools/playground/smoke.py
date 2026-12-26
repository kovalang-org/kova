"""Build the kit and compare a Worker with the same compiler's command line."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from build import HERE, ROOT, build

sys.path.insert(0, str(ROOT / 'tools'))
import browser


PROGRAMS = {
    'math': '''import std
import std::math
import std::stdout

fn main(io: std::Io) !std::IoError {
    var values = List<f64>.new()
    values->push(math::sin(1.0))
    try stdout::print("${values[0]}\\n", io)
}
''',
    'panic': 'fn fail() { panic("oops") }\nfn main(){fail()}\n',
    'bad': 'fn main() { missing() }\n',
    'warning': 'fn unused() { missing() }\nfn main() {}\n',
    'large': 'import std\nfn first<T: std::Clone>(x: T) T {\n    let a = [140737488355328]T.filled(x)\n'
             '    return a[0].clone()\n}\npub fn large() u64 { return first(u64(1)) }\n',
}


def compare(kova, kit, work):
    files = {'/' + p.name: p.read_bytes() for p in kit.iterdir()}
    files.update({'/broken' + path: data for path, data in files.items()})
    files['/broken/std.bin'] = b'wrong prefix'
    files['/tools/wasm_run.mjs'] = (ROOT / 'tools/wasm_run.mjs').read_bytes()
    files['/lib/runtime/os/browser/tasks.mjs'] = files['/tasks.mjs']
    files['/sync.js'] = b'WebAssembly.Suspending = WebAssembly.promising = undefined; await import("./compiler.js");'
    cases = {}
    source = work / 'main.kova'
    for name, text in PROGRAMS.items():
        source.write_text(text)
        args = [kova, 'check', '--target=browser-wasm', source.name]
        result = subprocess.run(args, cwd=work, capture_output=True, text=True)
        messages = result.stdout + result.stderr
        if (result.returncode != 0) != (name in ('bad', 'large')):
            sys.exit(messages)
        cases[name] = dict(text=text, formatted=source.read_text(), messages=messages)
        if name in ('math', 'panic'):
            subprocess.run([kova, 'build', '--target=browser-wasm', '--internal-wasm-maximum-pages=2048',
                            f'--out-dir={work / name}', source.name], cwd=work, check=True)
            files[f'/{name}.wasm'] = (work / name / 'app.wasm').read_bytes()
    files['/cases.json'] = json.dumps(cases).encode()
    for engine in browser.BROWSERS:
        said = browser.run(browser.find(engine), engine, files, (HERE / 'smoke.mjs').read_text(), 120)
        if said != 'ok':
            sys.exit(f'FAIL: playground in {engine}: {said}')
        print(f'playground in {engine}: ok', flush=True)


if __name__ == '__main__':
    compiler = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        kit = work / 'kit'
        build(compiler, kit)
        compare(compiler, kit, work)
        subprocess.run(['node', HERE / 'size.mjs', kit, '--kit'], check=True)
        print(f'playground compiler: ok in {" and ".join(browser.BROWSERS)}, within size limit')

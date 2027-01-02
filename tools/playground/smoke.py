"""Build the kit and compare a Worker with the same compiler's command line."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from build import HERE, ROOT, build

sys.path.insert(0, str(ROOT / 'tools'))
import browser


# Use the actual editor protocol, not the compiler's internal rows, as the reference.
sys.path.insert(0, str(ROOT / 'tools/lsp'))
from client import editor
from sessions import MAIN, MANIFEST, Session, write


LIST = '// café 🍋\nfn main() {\n    var values = List<u8>.new()\n    if "🍋" != "" { values.{} }\n}\n'
ADD = '// Add two numbers.\nfn add(x: u8, y: u8) u8 { return x + y }\nfn main() { if add(1, 2) > 0 {} }\n'
HELP = [
    ('completion', LIST.replace('{}', '|'), 'error'),
    ('completion', LIST.replace('{}', '|').replace('\n', '\r\n'), 'error'),
    ('completion', LIST.replace('{}', 'pu|sh(1)'), 'error'),
    ('hover', LIST.replace('{}', 'pu').replace('values.', 'val|ues.'), 'error'),
    ('completion', 'fn main() {\n    ascii::|\n}\n', 'error'),
    ('signatureHelp', ADD.replace('1, 2', '1, |2'), 'ok'),
    ('hover', ADD.replace('add(1', 'a|dd(1'), 'ok'),
    ('hover', LIST.replace('{}', 'push(1)').replace('values.', 'val|ues.'), 'error'),
    ('hover', 'import std::math\nfn main() { if math::s|in(1.0) > 0.0 {} }\n', 'ok'),
]


def help_cases(kova, root):
    disk = {'kova.toml': MANIFEST, MAIN: ADD}
    for name, text in disk.items():
        write(root / name, text)
    cases = []
    with editor(kova, root, True, completion=dict(completionItem=dict(snippetSupport=True)),
                hover=dict(contentFormat=['markdown'])) as client:
        session = Session(client, kova, disk)
        session.open(MAIN)
        for method, marked, status in HELP:
            prefix, suffix = marked.split('|')
            text = prefix + suffix
            session.edit(MAIN, text)
            pos = dict(line=prefix.count('\n'), character=len(prefix.split('\n')[-1].encode('utf-16-le')) // 2)
            request = client.request('textDocument/' + method, textDocument=session.doc(MAIN), position=pos)
            client.pump(30, lambda: request in client.answers)
            expected = client.answers.pop(request)['result']
            if not expected:
                raise ValueError(f'no {method} at {marked}')
            cases.append(dict(method=method, text=text, status=status, expected=expected,
                              offset=len(prefix.encode('utf-16-le')) // 2))
    return cases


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
    # Even a valid JSON file containing real docs must be ignored if its digest is wrong.
    files['/stale.js'] = b'''const get = self.fetch;
self.fetch = async path => {
    const response = await get(path);
    return path === 'std.docs.json' ? new Response(await response.text() + ' ') : response;
};
await import('./compiler.js');'''
    files['/tools/wasm_run.mjs'] = (ROOT / 'tools/wasm_run.mjs').read_bytes()
    files['/lib/runtime/os/browser/tasks.mjs'] = files['/tasks.mjs']
    # Hold docs until a compile and a cursor request have both answered. Observe the wasm
    # high-water mark from outside the kit rather than exporting a test API.
    files['/sync.js'] = b'''WebAssembly.Suspending = WebAssembly.promising = undefined;
const get = self.fetch, send = self.postMessage, instantiate = WebAssembly.instantiate;
let release, memory;
const wait = new Promise(resolve => { release = resolve; });
self.fetch = async path => {
    if (path === 'std.docs.json') await wait;
    return get(path);
};
WebAssembly.instantiate = async (...args) => {
    const instance = await instantiate(...args);
    memory = instance.exports.memory;
    return instance;
};
self.postMessage = (reply, transfer) => {
    if (reply.op === 'cursor') release();
    send({...reply, memory: memory?.buffer.byteLength}, transfer);
};
await import('./compiler.js');'''
    files['/missing.js'] = b'''const get = self.fetch;
self.fetch = path => path === 'std.docs.json' ? Promise.reject(Error('missing')) : get(path);
await import('./compiler.js');'''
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
    files['/help.json'] = json.dumps(help_cases(kova, work / 'editor')).encode()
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

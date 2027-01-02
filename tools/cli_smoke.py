#!/usr/bin/env python3
"""One live item per CLI-output consumer, using the same entry points as the lanes."""

import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import random
import re
import shutil
import struct
import subprocess
import sys
import time

import check_docs
import core_check
import core_graphs
import target_cases
from executable import copy_executable
from kova_output import Summary, TestRow, build_output_flags, built_targets, replay_commands, test_report
from no_core_dumps import no_core_dumps

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/gate'))
from chunks import diagnostic_only  # noqa: E402
from extras import benchmark  # noqa: E402


def package(path, source):
    (path / 'src').mkdir(parents=True)
    (path / 'kova.toml').write_text('name = "cli_smoke"\nversion = "0.1.0"\n')
    (path / 'src/smoke.test.kova').write_text(source)
    return path


def mobile_check(kova, work, env):
    root = work / 'phone'
    (root / 'src/device').mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "phone"\nversion = "1.0.0"\ntargets = ["android-arm64"]\n')
    (root / 'src/app.kova').write_text('import phone::device\n\npub fn app() i32 {\n    return device::read()\n}\n')
    device = root / 'src/device/read.kova'
    env = dict(env, ANDROID_HOME=str(work / 'no-sdk'), ANDROID_NDK_HOME='', ANDROID_NDK_ROOT='',
               KOVA_INTERNAL_INDEX_DIR=str(work / 'phone-index'), KOVA_INTERNAL_REUSE_MIN='0',
               KOVA_INTERNAL_REUSE_REPORT='1', KOVA_INTERNAL_REUSE='on')

    def check():
        return subprocess.run([kova, 'check', '.'], cwd=root, env=env, capture_output=True, timeout=30, check=True)

    def cannot_launch(target):
        run = subprocess.run([kova, 'run', f'--target={target}', '.'], cwd=root, env=env,
                             capture_output=True, timeout=30, text=True)
        assert run.returncode == 2 and f"can't start an app for `{target}`" in run.stderr, run

    device.write_text('pub fn read() i32 {\n    return 1\n}\n')
    assert b'index: written' in check().stderr
    cannot_launch('android-arm64')
    device.write_text('import c\n\n#c(never_blocks)\npub fn read() i32 {\n    return c::read()\n}\n')
    # A check that leaves modules out must neither reuse nor publish their old file numbers.
    for header in (b'android/log.h', b'android/log.h', b'android/asset_manager.h'):
        (root / 'c.h').write_bytes(b'#include <' + header + b'>\n')
        result = check()
        assert result.stdout.count(b"aren't checked for android-arm64") == 1, result
        assert b'phone::device: its `c.h` includes <' + header + b'>' in result.stdout, result
        assert b'phone: it imports `phone::device`' in result.stdout, result
        assert b'index: written' not in result.stderr, result
    (root / 'c.h').write_text('int read(void);\n')
    result = check()
    assert not result.stdout and b'2 bodies checked' in result.stderr, result

    # A pure iOS package needs one check. With C the two SDKs keep independent indexes,
    # including when just one header changes or disappears.
    env['PATH'] = '/nonexistent'
    (root / 'kova.toml').write_text('name = "phone"\nversion = "1.0.0"\ntargets = ["ios-arm64"]\n')
    cannot_launch('ios-arm64')
    c_source = device.read_text()
    device.write_text('pub fn read() i32 {\n    return 1\n}\n')
    assert check().stderr.count(b'bodies checked') == 1
    # A link setting alone brings in no C declarations.
    with (root / 'kova.toml').open('a') as f:
        f.write('\n[c]\nlibs = ["z"]\n')
    assert check().stderr.count(b'bodies checked') == 1
    pure = device.read_text()
    device.write_text(c_source)
    (root / 'c.h').write_text('int read(void);\n')
    assert check().stderr.count(b'bodies checked') == 2
    device.write_text(pure)
    assert check().stderr.count(b'bodies checked') == 1
    # Seed both indexes from the C package, not a partial check against the pure package.
    env['KOVA_INTERNAL_INDEX_DIR'] = str(work / 'ios-c-index')
    device.write_text(c_source)
    (root / 'c.h').write_text('#if TARGET_OS_SIMULATOR\n#include "src/sim.h"\n#else\nint read(void);\n#endif\n')
    sim = root / 'src/sim.h'
    sim.write_text('int read(void);\n')
    assert not check().stdout
    assert check().stderr.count(b'0 bodies checked') == 2
    sim.write_text('long read(void);\n')
    result = check()
    assert b'on the iOS simulator' in result.stdout and b'on the iOS device' not in result.stdout, result
    assert re.findall(rb'(\d+) bodies checked', result.stderr) == [b'0', b'1'], result
    sim.write_text('#include <CoreGraphics/CoreGraphics.h>\n')
    for _ in range(2):
        result = check()
        assert b'`iphonesimulator`' in result.stdout and b'`iphoneos`' not in result.stdout, result
        assert b'phone: it imports `phone::device`' in result.stdout, result
    sim.write_text('int read(void);\n')
    assert not check().stdout

    # The editor must wait for a trial even for an edit normally offered without one.
    case = work / 'ios-editor'
    shutil.copytree(ROOT / 'tests/cases/c-abi/err_c_ios', case)
    with (case / 'kova.toml').open('a') as f:
        f.write('targets = ["ios-arm64"]\n')
    request = dict(job='check', target=str(case), open=[])

    def worker(**options):
        return json.loads(subprocess.check_output([kova, '--internal-lsp-worker'], cwd=case, env=env,
                                                 input=json.dumps(dict(request, **options)).encode(), timeout=30))

    errors = worker()['errors']
    assert len(errors) == 7 and [e['name'] for e in errors if e['doubtful']] == ['missing-mut', 'optional-pointer'], errors
    assert not any(e['edits'] for e in errors), errors
    at = dict(path=str(case / 'src/edits.kova'), range=[0, 0, 18, 0])
    fix, = worker(job='fixes', at=at)['fixes']
    assert fix['error'] == 'optional-pointer', fix
    row = json.loads(subprocess.check_output([kova, 'check', '--internal-check-batch', '.'], cwd=case, env=env,
                                             input=b'\n', timeout=30))
    assert row['status'] == 1 and row['codes'] == ['optional-pointer'] and '1 error, 6 warnings' in row['output'], row
    release = subprocess.run([kova, 'check', '--release'], cwd=case, env=env, capture_output=True, timeout=30)
    assert release.returncode == 1 and b'7 errors' in release.stdout, release

    # Reporting a format error must not hide either SDK's proposed type.
    types = work / 'ios-types'
    shutil.copytree(ROOT / 'tests/cases/c-abi/dev_c_ios_types', types)
    source = types / 'src/app.kova'
    options = dict(target=str(types), platform='ios-arm64', names=True)
    errors = worker(**options)['errors']
    assert [e['name'] for e in errors] == ['untyped-local'] * 2 and not any(e['edits'] for e in errors), errors
    at = dict(path=str(source), range=[5, 8, 5, 8])
    text = source.read_text()
    assert worker(**options, at=at, open=[dict(path=str(source), text=text)])['errors'] == errors
    common = text.replace('c::width()', 'c::same()')
    assert not worker(**options, at=at, open=[dict(path=str(source), text=common)])['errors']
    source.write_text(text.replace('let n =', 'let n='))
    release = subprocess.run([kova, 'check', '--target=ios-arm64', '--release'], cwd=types, env=env, capture_output=True, timeout=30)
    assert release.returncode == 1 and release.stdout.count(b'error[untyped-local]') == 2, release


def editor_worker(kova, work, env):
    root = work / 'editor'
    root.mkdir()
    index = work / 'indexes'
    env = dict(env, KOVA_INTERNAL_INDEX_DIR=str(index), KOVA_INTERNAL_REUSE_MIN='0',
               KOVA_INTERNAL_REUSE_REPORT='1', KOVA_INTERNAL_REUSE='on')
    manifest = 'name = "app"\nversion = "1.0.0"\n'
    (root / 'kova.toml').write_text(manifest)
    (root / 'src').mkdir()
    (root / 'src/disk.kova').write_text('pub fn disk() i32 {\n    return 1\n}\n')
    plain = subprocess.run([kova, 'check', '.'], cwd=root, env=env, capture_output=True, timeout=30, check=True)
    assert b'index: written' in plain.stderr, plain
    (root / 'kova.toml').write_text('bad manifest')
    (root / 'c.h').write_text('bad header')
    (root / 'extra.h').write_text('int read_value(int);\n')
    before = {p: p.read_bytes() for p in root.rglob('*') if p.is_file()}
    files = {'kova.toml': manifest, 'src/disk.kova': 'import app::other\npub fn a() i32 {return other::b()}\n',
             'src/other/b.kova': 'pub fn b() i32 {return 1}\n'}

    def ask(job='check', target=root, **kwargs):
        request = dict(job=job, target=str(target), open=[dict(path=str(root / p), text=t) for p, t in files.items()],
                       **kwargs)
        result = subprocess.run([kova, '--internal-lsp-worker'], cwd=root, env=env, input=json.dumps(request).encode(),
                                capture_output=True, timeout=30, check=True)
        return json.loads(result.stdout)

    first = ask()
    assert first['checked'] and not first['errors'] and first['index'] == dict(found=False, written=True), first
    again = ask()
    assert again['index'] == dict(found=True, written=False) and not again['errors'], again
    files['src/other/b.kova'] = 'pub struct Value { pub value: i32, }\n'
    files['c.h'] = 'int read_value(int);\n'
    files['src/disk.kova'] = ('import app::other\nimport c\n#c(never_blocks)\n'
                              'pub fn a(v: other.Value) i32 {return c::read_value(v.value)}\n')
    error, = ask()['errors']
    assert error['name'] == 'module-dot' and error['doubtful'] and not error['edits'], error
    at = dict(path=str(root / 'src/disk.kova'), range=[3, 12, 3, 12])
    fix, = ask('fixes', at=at)['fixes']
    assert fix['error'] == error['name'] and fix['edits'] == [dict(path=at['path'], range=[3, 12, 3, 23],
                                                                  text='other::Value')], fix
    assert not ask('fixes', at=dict(at, range=[0, 0, 0, 0]))['fixes']
    # A second proposal on the same line doesn't belong to this cursor.
    files['src/disk.kova'] = files['src/disk.kova'].replace(') i32', ', w: other.Value) i32')
    assert len([e for e in ask()['errors'] if e['doubtful']]) == 2
    assert ask('fixes', at=at)['fixes'] == [fix]
    files['src/other/b.kova'] = 'pub struct Different {}\n'
    assert not ask('fixes', at=at)['fixes']
    files['src/disk.kova'] = 'import c\n#c(never_blocks)\npub fn a() i32 {return c::read_value(1)}\n'
    files['src/other/b.kova'] = '// ' + 'x' * 65536 + '\n'
    del env['KOVA_INTERNAL_REUSE_MIN']
    assert ask()['index']['written']
    warm = ask()
    assert warm['index'] == dict(found=True, written=False) and not warm['errors'], warm
    files['c.h'] = '\r\n/* 💡 */ bad x;\r\n'
    error, = ask()['errors']
    assert error['path'] == str(root / 'c.h') and error['range'] == [1, 9, 1, 9], error
    files['c.h'] = '\ufeffbad x;\n'
    assert ask()['errors'][0]['range'] == [0, 1, 0, 1]
    files['c.h'] = '\n\n#include "extra.h"\n'
    error, = ask()['errors']
    assert error['name'] == 'c-left-out' and error['range'] == [2, 10, 2, 10], error
    # Opening a linked package header overrides its referent too. Closing it
    # puts the diagnostic back on the disk text, including its leading BOM.
    linked = work / 'with_header'
    linked.mkdir()
    (linked / 'impl.h').write_text('\ufeffbad x;\n')
    (linked / 'c.h').symlink_to('impl.h')
    saved = files
    files = {linked / 'kova.toml': manifest, linked / 'src/a.kova': saved['src/disk.kova'],
             linked / 'c.h': 'int read_value(int);\n'}
    assert not ask(target=linked)['errors']
    del files[linked / 'c.h']
    error, = ask(target=linked)['errors']
    assert error['path'] == str(linked / 'impl.h') and error['range'] == [0, 1, 0, 1], error
    files = saved
    files['kova.toml'] += '\n[deps]\ntiles = { git = "https://git.example/tiles", version = "1.0.0", hash = "b3:' + '1' * 64 + '" }\n'
    missing = ask()
    assert not missing['checked'] and missing['missing_dependency'] and 'cache' in missing['reason'], missing
    files = {'kova.toml': '\r\nname = "💡"\r\nversion = "1.0.0"\r\n'}
    failed = ask()
    assert not failed['checked'] and not failed.get('missing_dependency'), failed
    error, = failed['errors']
    assert error['path'] == str(root / 'kova.toml') and error['range'] == [1, 7, 1, 7], error
    alias = work / 'alias'
    alias.symlink_to(root, target_is_directory=True)
    files = {alias / 'kova.toml': manifest, 'src/../src/disk.kova': 'fn main(){missing()}',
             alias / 'src/testdata/ignored.kova': 'bad', 'cmd/absent/testdata/x.kova': 'bad',
             alias / 'cmd/new/main.kova': 'fn main(){}'}
    error, = ask()['errors']
    assert 'missing' in error['message'], error
    files = {'kova.toml': manifest, 'src/disk.kova': '', 'cmd/new/main.kova': 'fn main(){missing()}'}
    error, = ask(target=alias)['errors']
    assert error['path'] == str(root / 'cmd/new/main.kova'), error
    files = {'kova.toml': manifest, 'src/disk.kova': 'fn main(){}', 'cmd/app/main.windows.kova': 'fn main(){}'}
    assert not ask(platform='linux-x86_64')['errors']
    files['cmd/app/main.linux.kova'] = 'fn main(){}'
    assert [e['name'] for e in ask(platform='linux-x86_64')['errors']] == ['program-name']
    real = root / 'src/disk.kova'
    other = work / 'linked.kova'
    other.symlink_to(real)
    files = {'kova.toml': manifest, other: 'fn main(){missing()}'}
    error, = ask()['errors']
    assert error['path'] == str(other) and 'missing' in error['message'], error
    assert ask('format', at=dict(path=str(real)))['text'] == 'fn main() {\n    missing()\n}\n'
    # Two names for one file can have different unsaved buffers. Never
    # format the link with its referent's text, or the other way round.
    files[real] = 'fn disk(){}'
    assert ask('format', at=dict(path=str(other)))['text'] == 'fn main() {\n    missing()\n}\n'
    assert ask('format', at=dict(path=str(real)))['text'] == 'fn disk() {}\n'
    assert not ask()['checked']
    assert not ask('tidy', at=dict(path=str(other)))['edits']
    folder = work / 'app.kova'
    folder.mkdir()
    files = {folder / 'kova.toml': manifest, folder / 'src/a.kova': 'fn main(){missing()}'}
    error, = ask(target=folder)['errors']
    assert error['path'] == str(folder / 'src/a.kova'), error
    standalone = work / 'alone.kova'
    test = work / 'alone.test.kova'
    files = {standalone: '', test: 'test "a" {\r\n    missing()\r\n}\r\n'}
    error, = ask(target=test)['errors']
    assert error['path'] == str(test) and error['range'] == [1, 4, 1, 4], error
    for text in ('\ufefffn main() {}', 'fn main() {\r\n    missi'):
        files = {standalone: text}
        assert ask(target=standalone)['errors'][0]['range'] == [0, 0, 0, 0]
    files = {standalone: 'fn main(){let a = "💡"; missing()}\n'}
    errors = ask(target=standalone)['errors']
    assert any(e['range'][:2] == [0, 24] and 'missing' in e['message'] for e in errors), errors
    assert errors[0]['edits'][1]['range'] == [0, 22, 0, 24], errors
    files[standalone] = 'fn main(){foo("💡", missing())}\n'
    at = dict(path=str(standalone))
    formatted = ask('format', standalone, at=at)['text']
    assert formatted == 'fn main() {\n    foo("💡", missing())\n}\n', formatted
    for text in (formatted, 'fn broken('):
        files[standalone] = text
        assert ask('format', standalone, at=at)['text'] is None
    # Tidy reads both unsaved texts but changes only the requested one. A
    # check at this same version must not hide the outstanding local types.
    files = {standalone: 'fn grow(xs: mut List<String>) {\n    xs->push("a")\n}\n',
             test: 'test "💡" {\n    var xs = List<String>.new()\n    let x = "x".clone()\n'
                   '    xs.push(x)\n    grow(xs)\n    let n = xs.len()\n    if n == 0 {panic("bad")}\n}\n'}
    here = dict(path=str(test))
    assert ask('tidy', standalone, at=at) == dict(edits=[], left=0)
    assert ask(target=standalone)['errors']
    expected = (files[test].replace('xs.push(x)', 'xs->push(own x)').replace('grow(xs)', 'grow(mut xs)')
                .replace('let x =', 'let x: String =').replace('let n =', 'let n: usize ='))
    tidy = ask('tidy', standalone, at=here)
    assert tidy == dict(edits=[dict(**here, range=[0, 0, 8, 0], text=expected)], left=0), tidy
    files[test] = expected
    assert ask('tidy', standalone, at=here) == dict(edits=[], left=0)
    files[test] = expected.replace('var xs', 'let xs').replace('grow(mut xs)', 'grow(xs)').replace('    xs->push(own x)\n', '')
    assert ask('tidy', standalone, at=here) == dict(edits=[], left=1)
    files[test] = expected.replace('own x', 'x').replace('grow(mut xs)', 'xs->push(own x)')
    assert ask('tidy', standalone, at=here) == dict(edits=[], left=1)
    files[test] = expected.replace('grow(mut xs)', 'grow(own xs)')
    assert not ask('tidy', standalone, at=here)['edits']
    files[test] = expected.replace('grow(mut xs)', 'grow(xs)') + 'fn broken('
    assert not ask('tidy', standalone, at=here)['edits']
    del files[test]
    assert not ask('tidy', standalone, at=here)['edits']
    files = {standalone: 'fn size(s: String) usize {let b = s.bytes()\nreturn b.len()}\n'}
    assert ask('tidy', standalone, at=at)['edits'][0]['text'] == files[standalone].replace('b =', 'b: []u8 =')
    # A join can remember just one move, but neither arm may give x away.
    helpers = ('fn take(_: own String) {}\nfn inspect(f: fn() usize) usize {return f()}\n'
               'fn grow(xs: mut List<String>) {xs->push("ok")}\n')
    files = {standalone: helpers + 'fn read(xs: List<String>) {grow(xs)}\n'}
    assert ask('tidy', standalone, at=at) == dict(edits=[], left=1)
    for body in ('for i in 0..<2 {take(x)}',
                 'take(x)\nif inspect(fn() usize {return x.len()}) == 0 {panic("empty")}',
                 'if b {take(x)} else {take(x)}\ntake(x)',
                 'match x.len() {0 => take(x)\n_ => take(x)}\ntake(x)',
                 'match b {true => take(x)\nfalse => take(x)}\n'
                 'if inspect(fn() usize {return x.len()}) == 0 {panic("empty")}',
                 'if b {take(x)}\ntake(x)'):
        files[standalone] = helpers + 'fn run(b: bool) {\nlet x: String = "a".clone()\n' + body + '\n}\n'
        refused = ask('tidy', standalone, at=at)
        assert not refused['edits'] and refused['left'], (body, refused)
    files[standalone] = helpers + 'fn run(b: bool, x: own String) {if b {take(x)} else {take(x)}}\n'
    assert ask('tidy', standalone, at=at)['edits'][0]['text'] == files[standalone].replace('take(x)', 'take(own x)')
    # The missing mut stopped the call before its second argument. That
    # argument still needs x, even if the first walk couldn't see the read.
    files[standalone] = (helpers + 'fn add(xs: mut List<String>, s: String) {xs->push(s.clone())}\n'
                         'fn run(x: own String) {var xs = List<String>.new()\ntake(x)\nadd(xs, x)}\n')
    partial = ask('tidy', standalone, at=at)
    assert partial['edits'][0]['text'] == files[standalone].replace('add(xs,', 'add(mut xs,') and partial['left'] == 1
    files[standalone] = ('import std\nstruct Res implements std::Cleanup {name: String,}\n'
                         'fn (r: mut Res)->cleanup() {if r.name.len() == 0 {panic("empty")}}\n'
                         + helpers + 'fn run() {let r = Res{name: "x"}\ntake(r.name)}\n')
    assert any(e['name'] == 'move-field' for e in ask(target=standalone)['errors'])
    assert not ask('tidy', standalone, at=at)['edits']
    # Even a chain longer than the pass limit keeps the proven prefix.
    depth = 55
    files[standalone] = ('fn put(xs: mut List<u32>, x: u32) u32 {xs->push(x)\nreturn x}\nfn run() u32 {\n'
                         + ''.join(f'var v{i} = List<u32>.new()\n' for i in range(depth))
                         + 'return ' + ''.join(f'put(v{i}, ' for i in range(depth)) + '1' + ')' * depth + '\n}\n')
    progress = ask('tidy', standalone, at=at)
    assert progress['edits'] and 'put(mut v0,' in progress['edits'][0]['text'], progress
    assert not standalone.exists() and before == {p: p.read_bytes() for p in root.rglob('*') if p.is_file()}

    # Select by signature, not spelling. Calls in separate bodies exercise
    # both prose-only removals and safe edits. A later read needs a decision.
    files = {standalone: """struct Bag { n: u32 }
fn (b: mut Bag)->add() { b.n += 1 }
fn (b: Bag).get() u32 { return b.n }
fn grow(x: mut Bag) { x->add() }
fn read(x: Bag) u32 { return x.n }
fn take(s: own String) String { return s }
fn see(s: String) usize { return s.len() }
fn f(x: mut Bag) u32 { return read(mut x) }
fn g(s: own String) usize { return see(own s) }
fn h(s: own String) String { return take(s) }
fn j(b: Bag) u32 { return b->get() }
fn k(b: Bag) { grow(b) }
fn a() { var b = Bag{ n: 0 }
    grow(b)
    grow(b)
    b.add()
}
fn later(s: own String) usize { let y = take(s)
    return s.len() + y.len()
}
"""}
    for line, expected in enumerate([['->'], ['.'], ['mut ', 'mut '], [''], ['own s'], ['s']], 1):
        selection = dict(at, calls=[str(standalone)], range=[line, 4, line, 4])
        action, = [f for f in ask('fixes', standalone, at=selection)['fixes'] if f['error'] == 'calls']
        assert [e['text'] for e in action['edits']] == expected, action
        assert ('1 left:' in action['title']) == (line in (3, 5)), action

    # A mode is a token, not a fixed distance from the method or argument.
    files[standalone] = files[standalone].replace('b->get()', 'b -> get()').replace('read(mut x)', 'read(mut\tx)')
    for line, mark in [(2, '.'), (4, '')]:
        selection = dict(at, calls=[str(standalone)], range=[line, 4, line, 4])
        action, = [f for f in ask('fixes', standalone, at=selection)['fixes'] if f['error'] == 'calls']
        edit, = action['edits']
        assert edit['text'] == mark, action
    files[standalone] = ('fn grow(x: mut List<u32>) {x->push(1)}\n'
                         + ''.join(f'fn a{i}(x: mut List<u32>) {{grow(x)}}\n' for i in range(300)))
    selection = dict(at, calls=[str(standalone)], range=[1, 30, 1, 30])
    local, bulk = ask('fixes', standalone, at=selection)['fixes']
    assert local['error'] == 'missing-mut' and bulk['title'] == 'Update 300 calls to match'
    assert len(bulk['edits']) == 300

    # Replacing a mark is not the same as deleting it. An owning parameter
    # needs a decision about the borrowed string, not just removal of mut.
    files[standalone] = ('fn take(s: own String) String {return s}\n'
                         'fn change(s: mut String) {s->append("!")}\n'
                         'fn borrow(s: mut String) String {return take(mut s)}\n'
                         'fn move(s: own String) String {return take(s)}\n'
                         'fn update(s: own String) {change(own s)}\n')
    for line, mark in enumerate(['own s', 'mut ']):
        selection = dict(at, calls=[str(standalone)], range=[line, 4, line, 4])
        action, = [f for f in ask('fixes', standalone, at=selection)['fixes'] if f['error'] == 'calls']
        assert [e['text'] for e in action['edits']] == [mark], action
        assert ('1 left: ownership needs review' in action['title']) == (line == 0), action

    # The check can rule out a second check, but not if a local needs its type.
    files[standalone] = 'fn size(s: String) usize {let b = s.bytes()\nreturn b.len()}\n'
    assert not ask(target=standalone, at=at).get('clean')
    files[standalone] = files[standalone].replace('b =', 'b: []u8 =')
    assert ask(target=standalone, at=at)['clean'] == at['path']
    layout = ask('format', standalone, at=at)['text']
    assert layout and ask('tidy', standalone, at=dict(at, format=True))['edits'][0]['text'] == layout

    # A formatted save and a command-line check must leave identical text.
    original = (ROOT / 'tests/cases/tooling/dev_tidy/src/main.kova').read_bytes()
    files[standalone] = (original.decode().replace('xs.len()', 'xs.len() + size("ok")')
                         + '\nfn size(s: String) usize {let b = s.bytes()\nreturn b.len()}\n')
    standalone.write_text(files[standalone])
    saved, = ask('tidy', standalone, at=dict(at, format=True))['edits']
    subprocess.run([kova, 'check', standalone], capture_output=True, env=env, timeout=30, check=True)
    assert standalone.read_bytes() == saved['text'].encode(), saved
    assert all(s in saved['text'] for s in ('xs->push(own s)', 'grow(mut xs)', 'let b: []u8 = s.bytes()'))

    # An explicit selection stays narrow even with automatic marks enabled.
    standalone.write_bytes(original)
    result = subprocess.run([kova, 'check', '--apply=missing-arrow', standalone], capture_output=True,
                            env=env, timeout=30)
    assert standalone.read_bytes() == original.replace(b'xs.push(s)', b'xs->push(s)'), result


def tidy_programs(kova, work, env):
    root = package(work / 'tidy', 'test "growth" {}\n')
    main = root / 'src/main.kova'
    original = (ROOT / 'tests/cases/tooling/dev_tidy/src/main.kova').read_bytes()
    env = dict(env, KOVA_INTERNAL_REUSE_MIN='0', KOVA_TEST_FRESH='0', KOVA_CACHE='1')

    def invoke(command, *args, status=0, target='.'):
        result = subprocess.run([kova, command, *args, target], cwd=root, env=env,
                                capture_output=True, timeout=30)
        assert result.returncode == status, result
        if command == 'run' and status == 0:
            assert not result.stdout, result  # Only the program writes to stdout.
        return result.stdout + result.stderr

    for command in ('check', 'run', 'build', 'test'):
        main.write_bytes(original)
        assert b'missing-arrow' in invoke(command, '--release', status=1)
        assert main.read_bytes() == original
        output = invoke(command)
        if command == 'check':
            expected = main.read_bytes()
            lines = [line for line in output.splitlines() if line.startswith((b'marked  ', b'typed  '))]
            assert len(lines) == 5, output
            assert b'xs->push(own s)' in expected and b'grow(mut xs)' in expected
        assert main.read_bytes() == expected and all(line in output for line in lines), output
        assert b'marked  ' not in invoke(command)

    # An earlier edit on the same line must not displace the remaining error.
    main.write_text('fn main() {var xs = List<String>.new()\nxs.push(42)}\n')
    failure = invoke('check', status=1)
    assert b'src/main.kova:3:14: error[' in failure and b'xs->push(42)' in failure, failure
    assert b'formatted  src/main.kova' in failure and b'marked  src/main.kova' in failure
    assert 'xs->push(42)' in main.read_text()

    # A recovered signature isn't evidence that the writer meant this call.
    main.write_bytes(original + b'\nfn grow(xs: List<String>) {}\n')
    failure = invoke('check', status=1)
    assert b'duplicate-function' in failure and b'marked  ' not in failure, failure
    assert b'grow(xs)' in main.read_bytes()
    main.write_bytes(expected)

    test = root / 'src/smoke.test.kova'
    test.write_text('test "growth" {var xs = List<String>.new()\ngrow(xs)\nif xs.len() != 1 {panic("bad")}}\n')
    assert b'growth' in invoke('test', '--list') and 'grow(xs)' in test.read_text()
    assert b'marked  ' in invoke('test') and 'grow(mut xs)' in test.read_text()
    assert b'cached  ' in invoke('test')
    test.write_text(test.read_text().replace('grow(mut xs)', 'grow(xs)').replace('!= 1', '== 1'))
    assert b'marked  ' in invoke('test', status=1)
    assert 'grow(mut xs)' in test.read_text()
    # A warm build must see both a fresh edit and the new marks in it.
    main.write_bytes(original.replace(b'main() {', b'main() u8 {').rstrip()[:-1] + b'    return 23\n}\n')
    assert b'marked  ' in invoke('run', status=23)
    assert b'marked  ' not in invoke('run', status=23)

    # Stop publication after staging. An editor saves while the compiler waits.
    main.write_bytes(original)
    directory = os.open(main.parent, os.O_RDONLY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        with subprocess.Popen([kova, 'run', '.'], cwd=root, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                deadline = time.monotonic() + 10
                while child.poll() is None and time.monotonic() < deadline:
                    if any(re.fullmatch('kova-rewrite-[0-9a-f]{16}', f.name) for f in main.parent.iterdir()):
                        break
                    time.sleep(.01)
                else:
                    raise AssertionError("did not wait for source lock")
                assert child.poll() is None and main.read_bytes() == original
                main.write_bytes(b'// edited\n')
            finally:
                fcntl.flock(directory, fcntl.LOCK_UN)
            child.communicate(timeout=10)
            assert child.returncode == 1 and main.read_bytes() == b'// edited\n'
    finally:
        os.close(directory)

    main.write_bytes(original)
    (root / 'blocked').write_text('not a directory')
    failure = invoke('build', '--out-dir=blocked', status=1)
    assert main.read_bytes() == expected and all(line in failure for line in lines), failure

    for path in (root / 'cmd/tool/main.kova', work / 'standalone.kova'):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(original)
        target = 'cmd/tool' if path.parent.name == 'tool' else str(path)
        assert b'marked  ' in invoke('run', target=target) and path.read_bytes() == expected

    main.write_bytes(expected.replace(b'grow(mut xs)', b'grow(xs)'))
    applied = invoke('check', '--apply=missing-mut')
    assert b'applied 1' in applied and b'marked  ' not in applied and main.read_bytes() == expected

    for source in (original, b'fn main(){}\n', original.replace(b'xs.push(s)', b'xs->push(own s)').replace(
            b'grow(xs)', b'grow(mut xs)')):
        main.write_bytes(source)
        main.chmod(0o444)
        try:
            assert b'kova run --release' in invoke('run', status=1)
            assert main.read_bytes() == source
        finally:
            main.chmod(0o644)

    dep = root / 'local/dep'
    (dep / 'src').mkdir(parents=True)
    (dep / 'kova.toml').write_text('name = "dep"\nversion = "1.0.0"\n')
    with (root / 'kova.toml').open('a') as manifest:
        manifest.write('\n[deps]\ndep = { path = "./local/dep" }\n')
    foreign = dep / 'src/lib.kova'
    broken = original.replace(b'fn main()', b'pub fn start()')
    foreign.write_bytes(broken)
    main.write_text('import dep\n\nfn main() {\n    dep::start()\n}\n')
    assert b'missing-arrow' in invoke('run', status=1) and foreign.read_bytes() == broken


def scoped_failure(kova, work):
    source = package(work / 'fixture', '''import std

enum Failure implements std::Error {
    Boom,
}

fn leaf() !Failure {
    return Failure.Boom
}

fn middle() !Failure {
    try leaf()
}

test "fails" {
    try middle()
}

test "not selected" {}
''')
    check = core_check.Check(kova, work / 'core')
    argv = [kova, 'test', '--name=fails', source]
    print('CLI smoke:', *argv, flush=True)
    tested = core_check.run_kova(argv, cwd=work, env=check.env, capture_output=True, timeout=30)
    check_failure(tested)
    return tested


def check_failure(tested):
    # Only the scope path and replay command vary. test_report accepts replay
    # only after the failure details, never between trace sites.
    expected = TestRow('FAIL', 'src/smoke.test.kova', 'fails', (
        '      an error left the test through the `try` at src/smoke.test.kova:16:5: Failure.Boom',
        '      error trace:',
        '        src/smoke.test.kova:8:12 in leaf (returned)',
        '        src/smoke.test.kova:12:5 in middle (try)',
        '        src/smoke.test.kova:16:5 in fails (try)',
    ))
    assert tested.returncode == 1 and tested.stderr == b'', tested
    assert tested.stdout.startswith(b'FAIL  ') and len(replay_commands(tested.stdout)) == 1, tested
    counts = Summary(total=1, passed=0, failed=1, cached=0, eligible=2)
    assert test_report(tested.stdout) == (counts, [expected]), tested


def measurement_layout(kova, work, env):
    source = work / 'layout.kova'
    source.write_text('pub fn main() u8 {\n    return 17\n}\n')
    exe = work / 'layout'
    clean = {k: v for k, v in env.items() if k != 'KOVA_INTERNAL_LAYOUT_SEED'}

    def build(**options):
        return subprocess.run([kova, 'build', '--out-dir=.', source], cwd=work, env=dict(clean, **options),
                              capture_output=True, timeout=30)

    build().check_returncode()
    plain = exe.read_bytes()
    build(KOVA_INTERNAL_LAYOUT_SEED='0').check_returncode()
    assert exe.read_bytes() == plain
    build(KOVA_INTERNAL_LAYOUT_SEED='1').check_returncode()
    assert exe.read_bytes() != plain
    assert subprocess.run([exe], cwd=work, timeout=10).returncode == 17
    bad = build(KOVA_INTERNAL_BRANCH_SEED='oops')
    assert bad.returncode == 1 and bad.stderr == b'error: KOVA_INTERNAL_BRANCH_SEED: `oops` is not a whole number\n', bad
    bad = build(KOVA_INTERNAL_LAYOUT_SEED='oops')
    assert bad.returncode == 1 and bad.stderr == b'error: KOVA_INTERNAL_LAYOUT_SEED: `oops` is not a whole number\n', bad
    order = work / 'order'
    order.write_text('gone\nmain\n')
    build(KOVA_INTERNAL_FUNCTION_ORDER=str(order)).check_returncode()
    assert subprocess.run([exe], cwd=work, timeout=10).returncode == 17
    bad_order = build(KOVA_INTERNAL_FUNCTION_ORDER=str(work / 'no-order'))
    assert bad_order.returncode == 1 and bad_order.stderr.startswith(b'error: KOVA_INTERNAL_FUNCTION_ORDER: '), bad_order
    source.write_text('pub export c fn answer() u8 {\n    return 17\n}\n')
    library = build(KOVA_INTERNAL_LAYOUT_SEED='oops')
    assert library.returncode == 1 and library.stderr == bad.stderr, library


PARTED = '''import std
import std::stdout

enum Refused implements std::Error {
    Odd,
}

fn halved(n: u32) u32!Refused {
    if n % 2 == 1 {
        return Refused.Odd
    }
    return n / 2
}

fn step(op: u32, x: u32) u32 {
    match op {
        0 => return x +% 7
        1 => return x *% 31
        2 => return x ^ 0x5a5a
        3 => return x >> 3
        4 => return x -% 1000
        5 => return x << 5
        6 => return x | 0x0101
        7 => {
            let half: u32!Refused = halved(x)
            if half.error != null {
                return 1
            }
            return half
        }
        _ => return x
    }
}

fn main(args: []String, io: std::Io) !std::IoError {
    var seen = Map<u32, u32>.new()
    var x: u32 = 1
    for k in 0..<4000 {
        x = step((x ^ u32(k)) % 9, x)
        if x % 5 == 0 {
            seen->put(x % 97, u32(k))
        }
    }
    var sum: u32 = 0
    for e in seen.entries() {
        sum +%= e.key * e.value
    }
    try stdout::print("${x} ${seen.len()} ${sum}\\n", io)
    if args.len() > 100 {
        return
    }
    let past: usize = seen.len() + args.len() + 1000
    try stdout::print("${[_]u32([1, 2, 3])[past]}\\n", io)
}
'''


def layout_profile(kova, work, env):
    """Counts can change how a program is compiled, never its behaviour. Kova's linker and the system's both take the parts."""
    work.mkdir()
    exported = '\npub export c fn smoke_exported() u32 {\n    return step(3, 99)\n}\n'
    # A development install on a Mac links for the Mac alone.
    cross = ['linux-arm64'] if sys.platform == 'linux' else []
    for name, source, targets in [('own', PARTED, [None, *cross]), ('system', PARTED + exported, [None])]:
        (work / f'{name}.kova').write_text(source)
        for target in targets:
            flags = ['--release', f'--out-dir={name}', *([f'--target={target}'] if target else [])]
            exe = work / name / name

            def build(**options):
                result = subprocess.run([kova, 'build', *flags, f'{name}.kova'], cwd=work, env=dict(env, **options),
                                        capture_output=True, text=True, timeout=60)
                assert result.returncode == 0, result
                return exe.read_bytes(), result.stderr

            def ran():
                result = subprocess.run([exe], cwd=work, capture_output=True, timeout=10)
                assert result.returncode != 0 and result.stdout.count(b'\n') == 1 and b'out of range' in result.stderr, result
                return result

            plain, quiet = build()
            behaviour = None if target else ran()
            blocks = work / 'blocks'
            assert build(KOVA_INTERNAL_BLOCK_MAP=str(blocks)) == (plain, quiet), 'the block map changed the build'
            rows = [line.split('\t') for line in blocks.read_text().splitlines()]
            assert any(row[0].endswith('::main') for row in rows), rows
            head = 'kova count profile 2\n'

            def profiled(text):
                (work / 'profile').write_bytes(text if isinstance(text, bytes) else text.encode())
                return build(KOVA_INTERNAL_LAYOUT_PROFILE=str(work / 'profile'))

            # Nothing but each entry is hot, then blocks taken at random.
            for seed in range(3):
                draw = random.Random(seed)
                draw.shuffle(rows)

                def hot(blocks):
                    return '0:10' + ''.join(f',{b}:{draw.randint(1, 40)}' for b in range(1, blocks)
                                             if seed and draw.random() < 0.5)

                text = head + ''.join(f'{row[0]}\t{row[1]}\t{hot(int(row[2]))}\n' for row in rows)
                moved, said = profiled(text)
                assert moved != plain and f'{len(rows)} of {len(rows)} functions' in said, said
                assert profiled(text)[0] == moved, 'one profile made two programs'
                if not target:
                    after = ran()
                    assert (after.returncode, after.stdout, after.stderr) == (
                        behaviour.returncode, behaviour.stdout, behaviour.stderr), after
            # No profile, a damaged one, one of a later form and one of another program.
            for text in ['', b'\xff\xfe\x00', text[1:], text.replace('profile 2', 'profile 1'),
                         text.replace('profile 2', 'profile 3'), head,
                         head + 'gone::f\t00000000000000aa\t0-9:1\n', head + text.replace('\t', ' ')]:
                assert profiled(text)[0] == plain, text[:100]
            assert build(KOVA_INTERNAL_LAYOUT_PROFILE=str(work / 'none'))[0] == plain
            # With every row stale, the output must be the unprofiled bytes.
            stale = head + ''.join(f'{row[0]}\t0000000000000000\t0:1\n' for row in rows)
            product, said = profiled(stale)
            assert product == plain and f'0 of {len(rows)} functions' in said, said
            if not target:
                assert ran().stdout == behaviour.stdout


def standalone_install(kova, work, env):
    work.mkdir()
    clean = dict(PATH='/usr/bin', HOME=str(work), TMPDIR=str(work), LC_ALL='C')
    body = '\n'.join(['    if try process::executable(io) == "" {', '        panic("no executable")', '    }'])
    imports = 'import std\nimport std::process\n\n'
    (work / 'app.kova').write_text(imports + 'fn main(io: std::Io) !std::IoError {\n' + body + '\n}\n')
    (work / 'app.test.kova').write_text(imports + 'test "written" (io: std::Io) {\n' + body + '\n}\n')
    (work / 'pure.test.kova').write_text('test "pure" {}\n')
    # A program in the C header compiles its std instances, and links the rest from both packs.
    (work / 'entry.kova').write_text('''import std
import std::stdout

pub export c fn entry() u32 {
    return 3
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${entry()}\\n", io)
}
''')

    def launch(exe, *args, refused=False, options=clean):
        result = subprocess.run([exe, *args], cwd=work, env=options, capture_output=True, timeout=30)
        if refused:
            assert result.returncode == 1 and b'reinstall Kova' in result.stderr, result
            assert b'cached' not in result.stdout, result
        else:
            assert result.returncode == 0, result

    launch(kova, 'build', '--out-dir=out', 'app.kova')
    launch(work / 'out/app')
    launch(kova, 'run', 'app.kova')
    launch(kova, 'test', 'app.test.kova')
    launch(kova, 'test', 'pure.test.kova')
    launch(kova, 'run', 'entry.kova')

    # Keep the original file pins. Never change the shared generation.
    stage = work / 'stage'
    runtime = stage / 'kova-runtime'
    runtime.mkdir(parents=True)
    copy_executable(kova, stage / 'kova')
    for item in kova.with_name('kova-runtime').iterdir():
        (runtime / item.name).symlink_to(item)
    moved = stage.rename(work / 'moved')
    alias = work / 'compiler'
    alias.symlink_to(moved / 'kova')
    # Neither the alias's sibling nor the first compiler on PATH owns this install.
    (work / 'kova-runtime').symlink_to(kova.with_name('kova-runtime'))
    clean['PATH'] = f'{kova.parent}:/usr/bin'
    moved.chmod(0o555)
    try:
        launch(alias, 'run', 'app.kova')
        launch(alias, 'test', 'pure.test.kova')
    finally:
        moved.chmod(0o755)
    runtime = moved / 'kova-runtime'
    library = next(runtime.glob('libkova-runtime-dev.*'))
    original = library.resolve()
    library.unlink()
    launch(alias, 'test', 'pure.test.kova', refused=True)
    library.write_bytes(original.read_bytes() + b'\0')
    launch(alias, 'test', 'pure.test.kova', refused=True)
    library.unlink()
    library.symlink_to(original)
    snapshot = runtime / 'snapshot'
    published = snapshot.resolve()
    snapshot.unlink()
    snapshot.mkdir()
    for item in published.iterdir():
        if item.name != 'driver':
            (snapshot / item.name).symlink_to(item)
    launch(alias, 'build', 'app.kova', refused=True)
    driver = (published / 'driver').read_bytes()
    for wrong in (bytes(32) + driver[32:], driver[:32] + bytes(32)):
        (snapshot / 'driver').write_bytes(wrong)
        launch(alias, 'build', 'app.kova', refused=True)
    runtime.rename(moved / 'absent')
    launch(alias, 'run', 'app.kova', refused=True)
    # A bare bootstrap compiler accepts an explicit kit. Even a dangling
    # sibling makes this an install instead, not a bootstrap compiler.
    launch(alias, 'run', 'app.kova', options=env)
    runtime.symlink_to('missing')
    launch(alias, 'run', 'app.kova', options=env, refused=True)
    runtime.unlink()
    runtime.symlink_to('absent')
    launch(alias, 'run', 'app.kova', options=env, refused=True)

    # A portable release uses content digests instead of local file pins.
    # Verify both selected and unused files, without touching the shared kit.
    import verify_switch
    release = work / 'release'
    exe = verify_switch.private_release(kova, kova.with_name('kova-runtime'), release)
    assets = exe.with_name('kova-runtime')
    snapshot = assets / 'snapshot'
    launch(exe, 'verify')
    if sys.platform == 'linux' and os.uname().machine == 'x86_64':
        from incremental import link_edits
        link_edits.smoke(work / 'edits', exe)
    # A bare executable may borrow local pins, not a release's trust.
    bare = work / 'bare/kova'
    bare.parent.mkdir()
    copy_executable(exe, bare)
    external = dict(clean, KOVA_SELFHOST_RUNTIME_BIN=str(release),
                    KOVA_SELFHOST_STD_PREFIX=str(assets / 'std-prefix.image'),
                    KOVA_SELFHOST_STD_SNAPSHOT=(snapshot / 'seal').read_text(),
                    KOVA_SELFHOST_RUNTIME_ID=(assets / 'std.inputs').read_bytes()[:32].hex())
    launch(bare, '--version', options=external, refused=True)
    for file in (assets / 'std-prefix.image', assets / 'std-written.pack', assets / 'std-hosted.pack',
                 assets / 'std-release.pack',
                 next(assets.glob('*/runtime-*.idx')), next(assets.glob('*/*.a')),
                 next(assets.glob('libkova-runtime-dev.*')), next(snapshot.rglob('*.kova')),
                 next(assets.rglob('*.h'))):
        original = file.read_bytes()
        file.chmod(0o644)
        file.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
        launch(exe, '--version')
        launch(exe, 'verify', refused=True)
        assert file.read_bytes() != original
        file.write_bytes(original)
    for name in ('snapshot/driver', 'std.inputs', 'std-prefix.image', 'std-written.pack', 'std-release.pack'):
        file = assets / name
        original = file.read_bytes()
        file.chmod(0o644)
        file.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        flags = ['--release'] if name == 'std-release.pack' else []
        launch(exe, 'build', *flags, '--out-dir=out', 'app.kova', refused=True)
        file.write_bytes(original)
    # Layouts are consumed after checking, when constructing the executable.
    # Damage their row checks, not the frame: the source retry must not reuse
    # the failed image or its packs, even if checking already returned them.
    prefix = assets / 'std-prefix.image'
    original = prefix.read_bytes()
    damaged = bytearray(original)
    directory = 40 + 16 * len(list((snapshot / 'lib/std').rglob('c.h')))
    layouts = struct.unpack_from('<I', original, directory + 15 * 4)[0]
    count = struct.unpack_from('<I', original, layouts)[0]
    start = layouts + 4 * (count + 1)
    for i in range(count):
        damaged[start] ^= 1
        start = layouts + struct.unpack_from('<I', original, layouts + 4 * (i + 1))[0]
    prefix.write_bytes(damaged)
    launch(exe, 'build', '--out-dir=retry', 'app.kova', options=dict(clean, XDG_CACHE_HOME=str(work / 'retry-cache')))
    launch(work / 'retry/app')
    prefix.write_bytes(original)
    launch(exe, 'verify')


def release_pack(compiler, work, env):
    """Release builds link the pack made for them, and only where its code is what they would compile: the rest is
    compiled from source, which the count says."""
    program = '''import std
import std::regex
import std::stdout
IMPORT
CODEfn main(io: std::Io) !std::IoError {
    let re = regex::Regex.new("b+")
    try stdout::print("${re.found_in("abc")}\\n", io)
CALL}
'''

    def build(name, *flags, manifest='', c='', code='', call='', runs=True):
        root = work / name
        (root / 'src').mkdir(parents=True, exist_ok=True)
        (root / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n{manifest}')
        text = program.replace('IMPORT', 'import c\n' if c else '').replace('CODE', code).replace('CALL', call)
        (root / 'src/main.kova').write_text(text)
        if c:
            (root / 'c.h').write_text(c)
        result = subprocess.run([compiler, 'build', *flags, '--out-dir=out', '.'], cwd=root, env=env,
                                capture_output=True, timeout=120)
        assert result.returncode == 0, result
        product = root / 'out' / name
        if runs:
            assert subprocess.check_output([product], timeout=10) == b'true\n'
        linked = re.search(rb'^std pack: written linked=(\d+)/', result.stderr, re.M)
        assert linked, result
        return product.read_bytes(), int(linked[1])

    pack = compiler.with_name('kova-runtime') / 'std-release.pack'
    shared = pack.resolve()
    original = shared.read_bytes()
    product, linked = build('plain', '--release')
    assert linked
    pack.unlink()
    assert build('plain', '--release')[1] == 0
    # Development code, another build's stamp, and a file cut short.
    for invalid in (pack.with_name('std-written.pack').read_bytes(), bytes([original[0] ^ 1]) + original[1:],
                    original[:-1]):
        pack.write_bytes(invalid)
        assert build('plain', '--release')[1] == 0
    pack.unlink()
    pack.symlink_to(shared)
    pack.parent.chmod(0o555)
    assert build('plain', '--release') == (product, linked)
    pack.parent.chmod(0o755)
    for flag in ('--internals=std::regex', '--internal-checked-heap', '--internal-verify-lowered'):
        assert build('plain', '--release', flag)[1] == 0, flag

    unchecked = '\n[release]\nchecks = false\n'
    assert build('unchecked', '--release', manifest=unchecked)[1] == 0
    assert build('unchecked', manifest=unchecked)[1]  # A development build keeps its checks.
    assert build('own_c', '--release', c='static inline int two(void) { return 2; }\n',
                 code='#c(never_blocks)\nfn two() i32 {\n    return c::two()\n}\n\n',
                 call='    if two() != 2 {\n        return\n    }\n')[1] == 0
    assert build('c_library', '--release', manifest='\n[c]\nlibs = ["m"]\n')[1] == 0
    other = 'linux-arm64' if target_cases.host_target() != 'linux-arm64' else 'linux-x86_64'
    assert build('elsewhere', '--release', f'--target={other}', runs=False)[1] == 0
    if shutil.which('clang'):
        assert build('sanitized', '--release', '--sanitize')[1] == 0
    assert build('exports', '--release', code='export c fn exports_two() i32 {\n    return 2\n}\n\n',
                 call='    if exports_two() != 2 {\n        return\n    }\n')[1] == 0
    # A release run and its tests link it too.
    (work / 'plain/src/main.test.kova').write_text('''import std::regex
import std::testing

test "a pattern" {
    testing::expect(regex::Regex.new("b+").found_in("abc"))
}
''')
    for command in ('run', 'test'):
        result = subprocess.run([compiler, command, '--release', '.'], cwd=work / 'plain', env=env,
                                capture_output=True, timeout=120)
        assert result.returncode == 0 and re.search(rb'^std pack: \w+ linked=[1-9]', result.stderr, re.M), result
    return lambda: build('plain', '--release')[1]


def installed_pack(kova, work, env):
    # Keep the compiler and source path fixed. Change only the private copy
    # of the installed pack, never the compiler's shared runtime directory.
    runtime = work / 'kova-runtime'
    runtime.mkdir(parents=True)
    compiler = work / 'kova'
    copy_executable(kova, compiler)
    pack = runtime / 'std-written.pack'
    assets = kova.with_name('kova-runtime')
    for asset in assets.iterdir():
        if asset.name != pack.name:
            (runtime / asset.name).symlink_to(asset)
    original = (assets / pack.name).read_bytes()
    pack.write_bytes(original)
    source = work / 'answer.kova'
    options = dict(env, XDG_CACHE_HOME=str(work / 'cache'), KOVA_CACHE='0', KOVA_INTERNAL_STD_PACK_STATS='1',
                   KOVA_INTERNAL_STD_PACK_DIFF='1')
    if 'KOVA_SELFHOST_STD_SNAPSHOT' in env and 'KOVA_SELFHOST_STD_SOURCE' not in env:
        # A launch cannot splice the private copy into the pinned generation,
        # even though its runtime ID and all of its asset bytes match.
        source.write_text('fn main() {}\n')
        foreign = dict(options, KOVA_SELFHOST_RUNTIME_BIN=str(work),
                       KOVA_SELFHOST_STD_PREFIX=str(runtime / 'std-prefix.image'))
        result = subprocess.run([compiler, 'check', source], env=foreign, capture_output=True, timeout=30)
        assert result.returncode == 1 and b'mixed standard library installation' in result.stderr, result
        # Restore the pinned pack, but substitute just one hosted library.
        pack.unlink()
        pack.symlink_to(assets / pack.name)
        target = next(assets.glob('libkova-runtime-dev*'))
        staged = runtime / target.name
        staged.unlink()
        shutil.copy2(target, staged)
        result = subprocess.run([compiler, 'check', source], env=foreign, capture_output=True, timeout=30)
        assert result.returncode == 1 and b'mixed standard library installation' in result.stderr, result
        staged.unlink()
        staged.symlink_to(target)
        pack.unlink()
        pack.write_bytes(original)
        # Editing the pack in place is only supported in mutable mode.
        options['KOVA_SELFHOST_STD_SOURCE'] = str(assets / 'snapshot/lib/std')

    def build(value, scale=2):
        source.write_text(f'''import std
import std::stdout

fn answer() std::Duration {{
    return {value}ns
}}

fn twice() std::Duration {{
    return answer().scaled(2.0)
}}

fn tick(d: std::Duration) std::Duration {{
    return d + 1ns
}}

fn main(io: std::Io) !std::IoError {{
    try stdout::print("${{tick(twice())}}\\n", io)
}}
''')
        result = subprocess.run([compiler, 'build', '--out-dir=out', source.name], cwd=work,
                                env=options, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        product = work / 'out/answer'
        assert subprocess.check_output([product], timeout=10) == f'{value * scale + 1}ns\n'.encode()
        linked = re.search(rb'^std pack: written linked=(\d+)/', result.stderr, re.M)
        assert linked, result
        return product.read_bytes(), int(linked[1]) != 0

    # With STD_PACK_DIFF, code from source is made as the pack's is, so the product is the same bytes wherever its
    # code came from; the count says whether the pack served.
    product, packed = build(22)
    assert packed

    # An unused trailing byte keeps every record intact under the same
    # stamp. A hosted stamp instead forces fallback to source.
    pack.write_bytes(original[:32] + (len(original) + 1).to_bytes(4, 'little') + original[36:] + b'\0')
    assert build(22) == (product, True)
    pack.unlink()
    assert build(22) == (product, False)
    for invalid in ((runtime / 'std-hosted.pack').read_bytes(), original[:-1]):
        pack.write_bytes(invalid)
        assert build(22) == (product, False)
    pack.write_bytes(original)
    assert build(22) == (product, True)

    linked = release_pack(compiler, work / 'release', options)

    # Same function identity and signature, different live implementation.
    # The restored pack may not supply scaled.
    live = work / 'std'
    shutil.copytree(options.get('KOVA_SELFHOST_STD_SOURCE', ROOT / 'lib/std'), live)
    duration = live / 'duration.kova'
    duration.chmod(0o644)
    duration.write_text(duration.read_text().replace('f64(d.nanos) * k', 'f64(d.nanos) * (k + 1.0)'))
    options['KOVA_SELFHOST_STD_SOURCE'] = str(live)
    build(22, scale=3)
    assert linked() == 0


def panic_path(kova, work, env):
    # A plain site must not look like a compact location, even on a byte-oriented filesystem.
    name = b'\xffodd.kova'
    path = work / 'panic-path'
    path.mkdir()
    try:
        (path / os.fsdecode(name)).write_bytes(b'fn main() {\n    panic("odd")\n}\n')
    except OSError as error:
        if error.errno in (errno.EILSEQ, errno.EINVAL):
            return
        raise
    for flags in [[], ['--release'], ['--release', '--internal-checked-heap']]:
        subprocess.run([kova, 'build', *flags, '--out-dir=.', name], cwd=path, env=env,
                       stdout=subprocess.DEVNULL, check=True)
        run = subprocess.run([b'./' + name.removesuffix(b'.kova')], cwd=path, env=env, capture_output=True)
        assert run.returncode and run.stderr.startswith(b'panic: odd at ./' + name + b':2:5\n'), run


def test_selection(kova, work, env):
    # A package directory is not a source file. Even if every command is for a
    # different target, building the package doesn't request any one of them.
    root = work / 'only.browser.kova'
    (root / 'cmd/view').mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "only"\nversion = "1.0.0"\n')
    (root / 'cmd/view/main.browser.kova').write_text('fn main() {}\n')
    result = subprocess.run([kova, 'build', str(root)], env=env, capture_output=True, timeout=30)
    assert not result.returncode and not result.stdout and b'nothing to build' in result.stderr, result
    (root / 'src').mkdir()
    (root / 'kova.toml').write_text('name = "only"\nversion = "1.0.0"\n'
                                    'targets = ["linux-x86_64", "linux-arm64", "macos-arm64", "browser-wasm"]\n')
    (root / 'src/main.browser.kova').write_text('fn main() {}\n')
    result = subprocess.run([kova, 'run', '.'], cwd=root, env=env, capture_output=True, timeout=30)
    assert result.returncode == 1 and b'src/main.browser.kova' in result.stderr, result

    source = package(work / 'selection', 'test "first" {\n    panic("outside selection")\n}\n')
    for name, contents in {
        'src/a/one.test.kova': 'test "first" {}\n\ntest "broken" {\n    panic("selected failure")\n}\n',
        'src/b/two.test.kova': 'test "second" {}\n\ntest "first" {}\n',
        # An unrelated program with no main must not enter a focused catalog.
        'cmd/unfinished/main.test.kova': 'test "first" {}\n',
        'cmd/tool/main.kova': 'fn main() {}\n',
        'cmd/tool/main.test.kova': 'test "first" {}\n',
    }.items():
        (source / name).parent.mkdir(parents=True, exist_ok=True)
        (source / name).write_text(contents)

    def invoke(*args, code=0):
        p = subprocess.run([kova, 'test', *args], cwd=source, env=env, capture_output=True, text=True, timeout=30)
        assert p.returncode == code, p
        return p

    env = dict(env, KOVA_TEST_FRESH='0', KOVA_CACHE='1')
    paths = ['src/b', 'src/a/one.test.kova', 'src/a', 'src/b']
    names = ['--name=second', '--name=first', '--name=first']
    expected = [('src/a/one.test.kova', 'first'), ('src/b/two.test.kova', 'second'), ('src/b/two.test.kova', 'first')]
    assert invoke('--list', *paths, *names).stdout == ''.join(f'{file}: {name}\n' for file, name in expected)
    counts, rows = test_report(invoke(*names, *paths).stdout)
    assert counts.eligible == 4 and [(row.file, row.name) for row in rows] == expected, (counts, rows)
    _, reused = test_report(invoke('cmd/tool', 'src/a', '--name=first').stdout)
    assert {row.file: row.status for row in reused} == {
        'src/a/one.test.kova': 'cached', 'cmd/tool/main.test.kova': 'pass'}, reused
    failure = invoke('--no-cache', *paths, '--name=broken', '--name=second', code=1)
    _, rows = test_report(failure.stdout)
    assert [(row.status, row.file, row.name) for row in rows] == [
        ('FAIL', 'src/a/one.test.kova', 'broken'), ('pass', 'src/b/two.test.kova', 'second')], failure
    assert invoke('cmd/tool', 'src/a', '--list', '--name=first').stdout == (
        'cmd/tool/main.test.kova: first\nsrc/a/one.test.kova: first\n')
    for args, hint in [([*paths, *names, '--name=missing'], 'missing'), (['src/a', 'src/b', '--name=second'], 'src/a'),
                       (['src/a', 'src/missing'], 'src/missing'), (['src/a', '../fixture'], 'same package')]:
        p = invoke('--list', *args, code=1)
        assert not p.stdout and hint in p.stderr, p


def soundness(kova, work, env, tested):
    # Reuse the live scoped failure to exercise the verdict readers, plus a real rejected check.
    sys.path.insert(0, str(ROOT / 'tools/soundness'))
    import driver
    import fuzz
    import packs
    import value_fuzz

    rc, out = tested.returncode, tested.stdout.decode()
    assert driver.run_result(rc, out, '') == 'fail', tested
    label = 'src/smoke.test.kova "fails"'
    assert packs.classify(rc, out, '', [label]) == {label: 'fail'}, tested
    assert fuzz.classify(rc, out) == ('error', False), tested
    assert value_fuzz.signature(rc, out, 'test') == 'error', tested
    rc, codes, out = driver.single_check(kova, work / 'docs', env, 10, driver.Stop(10))
    assert rc == 1 and 'syntax' in codes, (rc, codes, out)


def acceptance(kova, work):
    # The trace lane needs strace; validate its test verdict on hosts without it too.
    sys.path.insert(0, str(ROOT / 'bench'))
    import native_accept

    source = shutil.copytree(native_accept.CASES['hello'], work / 'hello')
    assert not diagnostic_only(source), source
    tests = native_accept.case_tests('hello')
    if tracer := shutil.which('strace'):
        scratch = work / 'acceptance'
        scratch.mkdir()
        suite = native_accept.Acceptance(scratch, kova, tracer, native_accept.executable('readelf'), ())
        suite.action(source, 'test', tests=tests, std_source=os.environ.get('KOVA_SELFHOST_STD_SOURCE', str(ROOT / 'lib/std')))
        assert suite.verdicts == ['pass'], suite.verdicts
    else:
        tested = core_check.run_kova([kova, 'test', source], cwd=work, capture_output=True, timeout=30)
        native_accept.test_labels(tested.returncode, tested.stdout, tested.stderr, tests)


def dump_test_cache(kova, work, env):
    source = work / 'pass-cache.test.kova'
    source.write_text('test "pure" {}\n')
    options = dict(env, KOVA_CACHE='1', KOVA_TEST_FRESH='0', KOVA_INTERNAL_STD_PACK_STATS='1')
    results = {'KOVA_INTERNAL_RESULT_HASHES': str(work / 'pass-results.tsv')}
    pack = {'KOVA_INTERNAL_STD_PACK_DIFF': '1'}
    placement = work / 'pass-placement'
    placement.mkdir()
    switches = (results, {'KOVA_INTERNAL_RESULT_HASHES_ONLY': '1'}, dict(results, **pack),
                {'KOVA_INTERNAL_IMAGE_PLACEMENT': str(placement)})
    for extra in switches:
        for name in extra:
            options.pop(name, None)

    def invoke(cache, extra):
        return subprocess.run([kova, 'test', source.name], cwd=work,
                              env=dict(options, XDG_CACHE_HOME=str(work / cache), **extra),
                              capture_output=True, timeout=30)

    for expected in (b'pass  ', b'cached  '):
        plain = invoke('pass-plain', {})
        assert plain.returncode == 0 and plain.stdout.startswith(expected), plain
        for i, extra in enumerate(switches):
            result = invoke(f'pass-{i}', extra)
            assert (result.returncode, result.stdout, result.stderr) == (plain.returncode, plain.stdout, plain.stderr), (plain, result)
        assert sorted(p.name for p in placement.iterdir()) == (
            ['test-server.tsv'] if expected == b'pass  ' else [])
        for receipt in placement.iterdir():
            receipt.unlink()


def written_test_environment(kova, work, env):
    # Written tests bypass the hosted helper, which normally strips recorders.
    work.mkdir()
    source = work / 'written.test.kova'
    source.write_text('''import std
import std::env
import std::process

test "written environment" (io: std::Io) {
    if try process::executable(io) == "" {
        panic("missing executable")
    }
    if env::get("KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE", io) != "ordinary value" {
        panic("missing user variable")
    }
    if env::get("KOVA_INTERNAL_IMAGE_PLACEMENT", io) != null {
        panic("leaked recorder")
    }
}
''')
    placement = work / 'placement'
    placement.mkdir()
    settings = dict(env, KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE='ordinary value',
                    KOVA_INTERNAL_IMAGE_PLACEMENT=str(placement))
    result = subprocess.run([kova, 'test', source.name], cwd=work, env=settings, capture_output=True, timeout=30)
    assert result.returncode == 0 and result.stdout.startswith(b'pass  '), result
    assert not list(placement.iterdir())


def recorder_environment(kova, work, env):
    work.mkdir()
    placement = work / 'placement'
    placement.mkdir()
    options = {name: env[name] for name in ('PATH', 'TMPDIR', 'XDG_CACHE_HOME')}
    options.update(KOVA_TEST_FRESH='1', LC_ALL='C', KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE='ordinary value')
    recording = dict(options, KOVA_INTERNAL_IMAGE_PLACEMENT=str(placement))
    for route in ('written', 'hosted'):
        imports = 'import std\nimport std::env\n'
        setup = ''
        if route == 'written':
            # Reading its own executable forces a written launch for either command.
            imports += 'import std::process\n'
            setup = '    if try process::executable(io) == "" {\n        panic("missing executable")\n    }\n'
        for cmd in ('run', 'test'):
            name = f'{route}.test.kova' if cmd == 'test' else f'{route}.kova'
            entry = 'test "environment" (io: std::Io)' if cmd == 'test' else 'fn main(io: std::Io) !std::IoError'
            (work / name).write_text(imports + '\n' + entry + ' {\n' + setup + '''    let vars: Map<String, String> = env::all(io)
    for e in vars.entries() {
        let line = "${e.key}=${e.value}"
        debug_print(line)
    }
}
''')
            launches = [([], [])]
            if route == 'hosted':
                launches = [([], ['program.tsv' if cmd == 'run' else 'test-server.tsv'])]
                if cmd == 'test':
                    launches.append((['--internal-test-timeout=30'], ['test-helper']))
            for flags, expected in launches:
                argv = [kova, cmd, *flags, name]
                plain, recorded = [subprocess.run(argv, cwd=work, env=e, capture_output=True, timeout=30)
                                   for e in (options, recording)]
                assert plain.returncode == recorded.returncode == 0, (plain, recorded)
                assert (plain.stdout, plain.stderr) == (recorded.stdout, recorded.stderr), (plain, recorded)
                assert b'KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE=ordinary value' in plain.stdout + plain.stderr, plain
                images = sorted(p.name for p in placement.iterdir())
                if expected == ['test-helper']:
                    assert len(images) == 1 and re.fullmatch(r'test-[0-9a-f]{32}\.tsv', images[0]), images
                else:
                    assert images == expected, images
                for receipt in placement.iterdir():
                    receipt.unlink()


def core_graph_receipts(kova, work, env):
    work.mkdir()
    source = work / 'splice.kova'
    original = """fn first(a: u32, b: u32) u32 {
    return a ^ b
}

fn second(a: u32, b: u32) u32 {
    return a | b
}

fn main() {
    if first(1, 2) == 32 || second(3, 4) == 32 {
        panic("unexpected result")
    }
}
"""
    env = dict(env, SOURCE_DATE_EPOCH='946684800')
    command = [kova, 'build', '--release', '--no-cache', '--out-dir=out', source.name]

    def build(label=None, text=original, opt='simplify.fold,inline,promote'):
        source.write_text(text)
        settings = dict(env, KOVA_INTERNAL_OPT=opt)
        path = work / f'{label}.tsv'
        if label:
            settings['KOVA_INTERNAL_CORE_GRAPHS'] = str(path)
            settings['KOVA_INTERNAL_CORE_GRAPH_ROWS'] = str(path.with_suffix('.cgi'))
        result = subprocess.run(command, cwd=work, env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result.stderr
        return (path.read_bytes() if label else None,
                (result.returncode, result.stdout, result.stderr, (work / 'out/splice').read_bytes()))

    base, output = build('base')
    same, again = build('same')
    assert output == again == build()[1], 'recording changed the command result'
    assert core_graphs.differences(base, same) == []
    raw = (work / 'base.cgi').read_bytes()
    assert core_graphs.row_differences(base, raw, (work / 'same.cgi').read_bytes()) == []
    try:
        core_graphs.row_differences(base, raw, b'CGI3' + raw[4:])
    except ValueError as err:
        assert 'missing CGI4 header' in str(err), err
    else:
        raise AssertionError('CGI3 receipt with a different lane header accepted')
    try:
        core_graphs.row_differences(base, raw, raw[:-1])
    except ValueError as err:
        assert 'incomplete CGI4' in str(err), err
    else:
        raise AssertionError('truncated CGI4 receipt accepted')

    # The literal substitution is an edit between pre-opt and the next pass.
    known, _ = build('known', opt='inline,known-inputs')
    assert b'\tknown-inputs\tedited\t' in known, known
    frames = (work / 'known.cgi').read_bytes()
    assert core_graphs.row_differences(known, frames, frames) == []

    for label, changed in (('opcode', original.replace('a ^ b', 'a & b')),
                           ('operand order', original.replace('a ^ b', 'b ^ a'))):
        receipt, _ = build(label, changed)
        diff = core_graphs.differences(base, receipt)
        assert any('splice.kova[0,' in d and 'stage pre-opt: ops:' in d for d in diff), diff

    receipt, _ = build('constant-bits', original.replace('first(1, 2)', 'first(7, 2)'))
    diff = core_graphs.differences(base, receipt)
    assert any('stage pre-opt: constants:' in d for d in diff), diff

    receipt, _ = build('no-fold', opt='simplify.dead,inline,promote')
    diff = core_graphs.differences(base, receipt)
    assert not any('stage pre-opt:' in d for d in diff), diff
    assert any('stage simplify-after-promote: ops:' in d for d in diff), diff

    # Same admissions, in the wrong order; the graph rows still match.
    rows = base.decode('ascii').splitlines()
    x, y, *_ = [i for i, row in enumerate(rows) if row.startswith('inline-admission\t') and '"admitted"' in row]
    a, b = rows[x].split('\t', 3), rows[y].split('\t', 3)
    a[-1], b[-1] = b[-1], a[-1]
    rows[x], rows[y] = '\t'.join(a), '\t'.join(b)
    diff = core_graphs.differences(base, ('\n'.join(rows) + '\n').encode('ascii'))
    assert len(diff) == 1 and 'tape' in diff[0] and 'inline-admission' in diff[0], diff

    # Swap the two returned operands. After simplify removes the return
    # copies, the operations agree but the blocks return different values.
    branch = """fn choice(a: bool, b: u32, c: u32) u32 {
    if a {
        return %s
    }
    return %s
}

fn main() {
    if choice(false, 3, 4) == 0 {
        panic("unexpected result")
    }
}
"""
    left, _ = build('return-left', branch % ('b', 'c'), opt='simplify')
    right, _ = build('return-right', branch % ('c', 'b'), opt='simplify')
    diff = core_graphs.differences(left, right)
    assert any('splice.kova[0,' in d and 'stage simplify-after-promote: blocks:' in d for d in diff), diff


def graph_recordings(kova, work, env):
    """Recording graphs changes no build, and two recordings are the same."""
    work.mkdir()
    source = work / 'graph.kova'
    source.write_text('''fn double(n: u32) u32 {
    return n + n
}

fn main() {
    if double(3) != 6 {
        panic("bad sum")
    }
}
''')
    def compare_recordings(label):
        receipt = (work / f'on-{label}.tsv').read_bytes()
        raw = (work / f'on-{label}.cgi').read_bytes()
        assert receipt == (work / f'repeat-{label}.tsv').read_bytes()
        assert core_graphs.row_differences(receipt, raw, (work / f'repeat-{label}.cgi').read_bytes()) == []
        return core_graphs.read(receipt)

    settings = dict(env, SOURCE_DATE_EPOCH='946684800', KOVA_CACHE='0')
    for mode in ('off', 'on', 'repeat'):
        if mode != 'off':
            tsv, rows = work / f'{mode}-dev.tsv', work / f'{mode}-dev.cgi'
            settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(tsv), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(rows))
        result = subprocess.run([kova, 'build', '--out-dir=out', source.name], cwd=work,
                                env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        observed = result.stdout, result.stderr, source.read_bytes(), (work / 'out/graph').read_bytes()
        shutil.rmtree(work / 'out')
        if mode == 'off':
            baseline = observed
        else:
            assert observed == baseline, 'recording changed the development build'
    (_, graphs, _, _), = compare_recordings('dev')
    assert sum(k[0] != '-' and k[-1] == 'pre-opt' for k in graphs) == 2, graphs

    # Release demand suspends the caller, transports the receiver and
    # instantiates the generic. Only the surviving body reaches emission.
    source.write_text('''struct Pair {
    x: u32,
    y: u32,
}

fn identity<T>(value: own T) T {
    return value
}

fn (p: Pair).sum() u32 {
    return p.x + p.y
}

fn main() {
    if identity(Pair{ x: 3, y: 4 }.sum()) != 7 {
        panic("bad sum")
    }
}
''')
    settings = dict(env, SOURCE_DATE_EPOCH='946684800')
    for mode in ('off', 'on', 'repeat', 'collision'):
        if mode in ('on', 'repeat'):
            tsv, rows = work / f'{mode}-release.tsv', work / f'{mode}-release.cgi'
            settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(tsv), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(rows))
        elif mode == 'collision':
            settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(source), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(work / 'unused'))
        result = subprocess.run([kova, 'build', '--release', '--no-cache', '--out-dir=out', source.name],
                                cwd=work, env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        observed = result.stdout, result.stderr, source.read_bytes(), (work / 'out/graph').read_bytes()
        shutil.rmtree(work / 'out')
        if mode == 'off':
            baseline = observed
        else:
            assert observed == baseline, 'recording changed the release build'
    assert not (work / 'unused').exists(), 'published rows without the corresponding tape'
    (_, graphs, tape, _), = compare_recordings('release')
    assert any(k[5].startswith('concrete') and k[-1] == 'pre-opt' for k in graphs), graphs
    for stage, status in [('translated', 'unchecked'), ('transport', 'verified')]:
        assert [v[-1] for k, v in graphs.items() if k[-1] == stage] == [status, status], graphs
    assert sum(k[-1] == 'inline' and v[-1] == 'edited' for k, v in graphs.items()) == 1, graphs
    assert [kind for kind, _, _ in tape if kind.startswith('held-')] == [
        'held-emitted', 'held-dropped', 'held-dropped'], tape
    assert sum(kind == 'inline-admission' and '"admitted"' in row for kind, _, row in tape) == 2, tape


def main(kova, work):
    print(f'CLI smoke: candidate={kova}', flush=True)
    no_core_dumps()
    work.mkdir()
    os.environ['TMPDIR'] = str(work)
    env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_TEST_FRESH='1')
    subprocess.run([sys.executable, '-B', ROOT / 'tools/difftest.py', kova,
                    '--seeds=0..0', '--output', work / 'difftest'], check=True, env=env, timeout=60)
    mobile_check(kova, work, env)
    editor_worker(kova, work, env)
    tidy_programs(kova, work, env)
    tested = scoped_failure(kova, work)
    panic_path(kova, work, env)
    test_selection(kova, work, env)
    measurement_layout(kova, work, env)
    layout_profile(kova, work / 'layout-profile', env)
    if 'KOVA_SELFHOST_STD_SNAPSHOT' in env:
        standalone_install(kova, work / 'standalone', env)
    installed_pack(kova, work / 'packed', env)
    assert build_output_flags(kova) == ('--out-dir=.',), 'build output flag missing from CLI help'
    benchmark('lox', kova, work / 'bench', verify_lowered=False)
    subprocess.run(['bash', ROOT / 'tests/probes/checked-heap/probe.sh', kova, '', '', '--smoke'],
                   check=True, env=env, timeout=30)
    block = check_docs.CodeBlock('cli smoke', 1, 1, 'fn broken(\n', 'syntax')
    failure = check_docs.check_block(kova, block, work / 'docs', env)
    assert failure is None, failure
    assert check_docs.runs_here(kova), f'this machine\'s target missing from `kova build --help`: {built_targets(kova)}'
    soundness(kova, work, env, tested)
    acceptance(kova, work)
    graph_recordings(kova, work / 'graph-recordings', env)
    written_test_environment(kova, work / 'written-env', env)
    dump_test_cache(kova, work, env)
    recorder_environment(kova, work / 'recorder-env', env)
    core_graph_receipts(kova, work / 'core-graphs', env)
    print(f'CLI smoke: candidate={kova} passed', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('work', type=Path)
    args = parser.parse_args()
    main(args.kova.resolve(), args.work.resolve())

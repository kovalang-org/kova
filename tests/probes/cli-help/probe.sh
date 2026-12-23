#!/usr/bin/env bash
# needs: python3
set -eu
exec python3 -EB - "$1" <<'PY'
import subprocess
import sys

kova = sys.argv[1]


def invoke(*args, code):
    p = subprocess.run([kova, *args], capture_output=True, text=True, timeout=10)
    assert p.returncode == code, (args, p)
    return p.stdout, p.stderr


general, err = invoke('--help', code=0)
assert general.startswith('usage: kova <command>') and not err, (general, err)
doc, err = invoke('doc', '--help', code=0)
assert doc.startswith('usage: kova doc ') and not err, (doc, err)
for flag in ('--help', '-h', 'help'):
    assert invoke(flag, code=0) == (general, '')
    assert invoke(flag, 'test', code=0) == (general, '')
    assert invoke(flag, 'doc', code=0) == (doc, '')
for cmd in ('init', 'check', 'test', 'run', 'version', '--version'):
    assert invoke(cmd, '--help', code=0) == (general, '')
# `build` has its own usage, which lists the targets `--target` takes here.
build, err = invoke('build', '--help', code=0)
assert build.startswith('usage: kova build ') and '--target=OS-ARCH' in build and 'macos-arm64' in build and not err, (build, err)
for flag in ('--help', '-h', 'help'):
    assert invoke(flag, 'build', code=0) == (build, '')
add, err = invoke('add', '--help', code=0)
assert add.startswith('usage: kova add ') and not err, (add, err)
for flag in ('--help', '-h', 'help'):
    assert invoke(flag, 'add', code=0) == (add, '')
assert '--target=OS-ARCH' in general
assert invoke('test', '-h', code=0) == (general, '')
assert invoke(code=2) == ('', general)


def bad(args, hint, usage=general):
    out, err = invoke(*args, code=2)
    assert not out and hint in err.removesuffix(usage) and err.endswith(usage), (args, out, err)


for word, hint in (
    ('not-a-command', 'unknown command'),
    ('new', 'kova init'),
    ('fmt', 'kova check'),
    ('install', 'kova build --release --out-dir=DIR'),
    ('get', 'kova add'),
    ('update', 'kova add <dep>'),
    ('remove', 'delete its line in `[deps]`'),
    ('hello.kova', 'kova run hello.kova'),
    ('a file.kova', "kova run 'a file.kova'"),
    ('-file.kova', 'kova run ./-file.kova'),
):
    bad((word,), hint)
bad(('help', 'not-a-command'), 'unknown command')
bad(('add',), 'needs a Git URL, a directory path or a listed dependency', add)
bad(('test', '--seed'), 'needs a value')
bad(('doc', '--search'), 'requires search words', doc)
bad(('doc', '-s', ' \t '), 'requires search words', doc)
bad(('doc', '--src'), 'requires a symbol name', doc)
# These get their one line, without the usage.
for args, line in [(args, '`--search`, `--list`, `--json`, `--src`, and `--lint` are mutually exclusive')
                   for flag in ('--list', '--json', '--src')
                   for args in (('-s', 'array', flag), (flag, '--search', 'array'))] + [
                  (('-C', ''), '`kova doc` has no `-C`; change directory before running `kova doc`')]:
    assert invoke('doc', *args, code=2) == ('', f'error: {line}\n'), args
PY

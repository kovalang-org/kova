"""An error in a package whose dependency the build moved says so, and each command the note names works."""
import re
import shutil

from packages import base, dep, git, invoke, major, project, release, repos, work

old = 'pub fn parse(text: String) usize {\n    return text.len()\n}\n'
new = 'pub fn parse(text: String, max: usize) usize {\n    if text.len() > max {\n        return max\n    }\n    return text.len()\n}\n'
uses_old = 'import json\n\npub fn size(text: String) usize {\n    return json::parse(text)\n}\n'
uses_new = uses_old.replace('(text)', '(text, 9)')
program = 'import json\n%s\nfn main() {\n    if json::parse("[]"%s) > 9 {\n        panic("too long")\n    }\n}\n'
caller = 'import %s\n\nfn main() {\n    if %s::size("[]") > 9 {\n        panic("too long")\n    }\n}\n'


def publish(name, version, code, *needs):
    lines = ''.join(dep(*need) + '\n' for need in needs)
    release(repos / name, name, version, code, extra='\n[deps]\n' + lines if lines else '')


def write(folder, code):
    (folder / 'src/app.kova').write_text(code)


def app(name, code, *lines):
    folder = major(name, *lines)
    write(folder, code)
    return folder


def note(folder, *want):
    """Every command shows the note `want` once, also when it runs again, beside one for a package's author; the commands it names."""
    text = '\n'.join(want) + '\n'
    for args in (['check'], ['check'], ['check', '--release'], ['test'], ['test'], ['build'], ['build'], ['run']):
        shown = ''.join(invoke(folder, *args, code=1))
        assert shown.count('  note: `') == text.count('  note: `') and text in shown, (args, shown)
    return re.findall(r'`kova add ([^`]*)`', text)


def silent(folder):
    for args in (['check'], ['test'], ['build'], ['run']):
        shown = ''.join(invoke(folder, *args))
        assert 'asks for' not in shown, shown


publish('json', '0.3.2', old)
publish('json', '0.4.1', new)
publish('left', '1.0.0', uses_old, ('json', '0.3.2'))
publish('right', '1.2.0', uses_new, ('json', '0.4.1'))
publish('outer', '1.0.0', uses_old.replace('json::parse', 'left::size').replace('json', 'left'), ('left', '1.0.0'))
moved = 'asks for `json` 0.3.2, but the build uses 0.4.1 because `right` 1.2.0 asks for it'

# A fetched package, by its name or, where `kova.toml` doesn't list it, by its URL.
for top, word in (('left', 'left'), ('outer', base + 'left')):
    lines = [dep(top, '1.0.0'), dep('right', '1.2.0')]
    want = [f'  note: `left` 1.0.0 {moved}',
            '    if that caused this error:',
            f'    - use a newer `left`, if one asks for `json` 0.4: `kova add {word}` takes the newest',
            '    - or clone `left` beside this package, fix it for `json` 0.4.1, and use the copy: `kova add ../left`']
    broken = app(f'broken_{top}', caller % (top, top), *lines)
    commands = note(broken, *want)
    assert commands == [word, '../left'], commands
    git(work, 'clone', '--quiet', repos / 'left', 'left')
    (work / 'left/src/lib.kova').write_text(uses_new)
    invoke(broken, 'add', commands[1])
    silent(broken)
    shutil.rmtree(work / 'left')
# A newer version that still asks for the old one: `kova add` takes it and warns, and the note then names it.
publish('left', '1.0.1', uses_old, ('json', '0.3.2'))
behind = app('behind', caller % ('left', 'left'), dep('left', '1.0.0'), dep('right', '1.2.0'))
assert 'json 0.4.1 is used where left 1.0.1 asks for 0.3.2' in ''.join(invoke(behind, 'add', 'left'))
note(behind, f'  note: `left` 1.0.1 {moved}')
publish('left', '1.1.0', uses_new, ('json', '0.4.1'))
for top, word in (('left', 'left'), ('outer', base + 'left')):
    newer = app(f'newer_{top}', caller % (top, top), dep(top, '1.0.0'), dep('right', '1.2.0'))
    invoke(newer, 'add', word)
    silent(newer)

# The package being built, whose line catches up; then its errors are its own.
root = app('root', program % ('', ''), dep('json', '0.3.2'), dep('right', '1.2.0'))
[command] = note(root, f'  note: `root` {moved}',
                 '    if that caused this error, update this code for `json` 0.4.1, then run `kova add json@0.4.1`')
write(root, program % ('', ', 9'))
silent(root)
assert invoke(root, 'add', command) == ('json: 0.3.2 → 0.4.1\n', '')
silent(root)
write(root, program % ('', ''))
assert 'note: ' not in invoke(root, 'check', code=1)[0]

# The note comes after the lines an error already has, and on an error in a test file too.
listed = app('listed', 'enum Side {\n    Left,\n    Right,\n}\n\nfn (s: Side).at() u8 {\n    match s {\n        Side.Left => return 1\n    }\n}\n\nfn main() {\n    if Side.Left.at() > 9 {\n        panic("too big")\n    }\n}\n',
             dep('json', '0.3.2'), dep('right', '1.2.0'))
note(listed, '    Side.Right => { … }', f'  note: `listed` {moved}')
write(listed, 'fn main() {}\n')
(listed / 'src/app.test.kova').write_text('import json\n\ntest "size" {\n    if json::parse("[]") > 9 {\n        panic("too long")\n    }\n}\n')
for args in (['check'], ['test'], ['check', 'src/app.test.kova']):
    shown = ''.join(invoke(listed, *args, code=1))
    assert shown.count('  note: ') == 1 and f'  note: `listed` {moved}' in shown, (args, shown)

# A release that got a prerelease, on the major version already asked for: the way out names the version itself.
publish('draw', '2.0.0', old)
publish('draw', '2.1.0-rc.1', new)
publish('shape', '1.0.0', uses_old.replace('json', 'draw'), ('draw', '2.0.0'))
publish('scene', '1.0.0', uses_new.replace('json', 'draw'), ('draw', '2.1.0-rc.1'))
early = 'asks for `draw` 2.0.0, but the build uses 2.1.0-rc.1 because `scene` 1.0.0 asks for it'
ahead = app('ahead', caller % ('shape', 'shape'), dep('shape', '1.0.0'), dep('scene', '1.0.0'))
[command, _] = note(ahead, f'  note: `shape` 1.0.0 {early}',
                    '    if that caused this error:',
                    '    - use a newer `shape`, if one asks for `draw` 2.1.0-rc.1: `kova add shape` takes the newest',
                    '    - or clone `shape` beside this package, fix it for `draw` 2.1.0-rc.1, and use the copy: `kova add ../shape`')
publish('shape', '1.1.0', uses_new.replace('json', 'draw'), ('draw', '2.1.0-rc.1'))
invoke(ahead, 'add', command)
silent(ahead)
draws = app('draws', (program % ('', '')).replace('json', 'draw'), dep('draw', '2.0.0'), dep('scene', '1.0.0'))
[command] = note(draws, f'  note: `draws` {early}',
                 '    if that caused this error, update this code for `draw` 2.1.0-rc.1, then run `kova add draw@2.1.0-rc.1`')
write(draws, (program % ('', ', 9')).replace('json', 'draw'))
invoke(draws, 'add', command)
silent(draws)

# Two dependencies moved, one to 1.x, take one command.
publish('ink', '0.9.0', old)
publish('ink', '1.0.0', old)
publish('pen', '1.0.0', old, ('ink', '1.0.0'))
two = app('two', program % ('', ''), dep('ink', '0.9.0'), dep('json', '0.3.2'), dep('pen', '1.0.0'), dep('right', '1.2.0'))
[command] = note(two, '  note: `two` asks for `ink` 0.9.0, but the build uses 1.0.0 because `pen` 1.0.0 asks for it',
                 f'  note: `two` {moved}',
                 '    if that caused this error, update this code for `ink` 1.0.0 and `json` 0.4.1, then run `kova add ink@1.0.0 json@0.4.1`')
write(two, program % ('', ', 9'))
invoke(two, 'add', *command.split())
silent(two)

# A local package is changed in place, and its own `kova.toml` asks for the new version.
tools = project('tools', '\n[deps]\n' + dep('json', '0.3.2') + '\n')
write(tools, uses_old)
local = app('local', caller % ('tools', 'tools'), 'tools = { path = "../tools" }', dep('right', '1.2.0'))
[command] = note(local, f'  note: `tools` 1.0.0 {moved}',
                 '    if that caused this error, update `tools` for `json` 0.4.1, then run `kova add json@0.4.1` in `../tools`')
write(tools, uses_new)
invoke(tools, 'add', command)
silent(local)

# A local copy of another major version answers the lines for a Git one: each takes the copy.
publish('text', '1.5.0', old)
copy = project('text')
(copy / 'kova.toml').write_text('name = "text"\nversion = "2.0.0"\n')
write(copy, new)
tools2 = project('tools2', '\n[deps]\n' + dep('text', '1.5.0') + '\n')
write(tools2, uses_old.replace('json', 'text'))
beside = app('beside', caller % ('tools2', 'tools2'), 'text = { path = "../text" }', 'tools2 = { path = "../tools2" }')
[command] = note(beside, '  note: `tools2` 1.0.0 asks for `text` 1.5.0, but the build uses the local copy at `../text`, which is 2.0.0',
                 '    if that caused this error, update `tools2` for `text` 2.0.0, then run `kova add ../text` in `../tools2`')
write(tools2, uses_new.replace('json', 'text'))
invoke(tools2, 'add', command)
silent(beside)
publish('user', '1.0.0', uses_old.replace('json', 'text'), ('text', '1.5.0'))
fetched = app('fetched', caller % ('user', 'user'), 'text = { path = "../text" }', dep('user', '1.0.0'))
assert note(fetched, '  note: `user` 1.0.0 asks for `text` 1.5.0, but the build uses the local copy at `../text`, which is 2.0.0',
            '    if that caused this error:',
            '    - use a newer `user`, if one asks for `text` 2.x: `kova add user` takes the newest',
            '    - or clone `user` beside this package, fix it for `text` 2.0.0, and use the copy: `kova add ../user`'
            ) == ['user', '../user']
# tools2 now lists the copy, which answers this package's Git line too.
by_other = app('by_other', (program % ('', '')).replace('json', 'text'), dep('text', '1.5.0'), 'tools2 = { path = "../tools2" }')
[command] = note(by_other, '  note: `by_other` asks for `text` 1.5.0, but the build uses the local copy at `../text`, which is 2.0.0',
                 '    if that caused this error, update this code for `text` 2.0.0, then run `kova add ../text`')
write(by_other, (program % ('', ', 9')).replace('json', 'text'))
invoke(by_other, 'add', command)
silent(by_other)

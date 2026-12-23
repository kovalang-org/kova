"""Upgrade listed dependencies, change several at once, and check what `kova add` says of each."""
import re
import shutil

from packages import base, body, dep, fixed, git, invoke, major, manifest, project, reject, release, repos, work


def publish(name, *versions, needs=(), code=body % 1):
    lines = ''.join(dep(*need) + '\n' for need in needs)
    for version in versions:
        release(repos / name, name, version, code, extra='\n[deps]\n' + lines if lines else '')


def says(folder, *args, out, err='', lines=None):
    assert invoke(folder, 'add', *args) == (out, err)
    if lines is not None:
        text = f'name = "{folder.name}"\nversion = "1.0.0"\n\n[deps]\n' + ''.join(line + '\n' for line in lines)
        assert manifest(folder).decode() == text


# The newest release of the major version, by name or by URL.
publish('json', '1.2.0', '1.3.0', '2.1.0', '2.3.0')
for name, spelling in (('by_name', 'json'), ('by_url', base + 'json')):
    app = major(name, dep('json', '2.1.0'))
    says(app, spelling, out='json: 2.1.0 → 2.3.0\n', lines=[dep('json', '2.3.0')])
    unchanged = (app / 'kova.toml').stat()
    says(app, spelling, out='json: 2.3.0 is the newest version\n')
    assert (app / 'kova.toml').stat().st_mtime_ns == unchanged.st_mtime_ns
    err = reject(app, spelling, f'could not check `{base}json` for versions', offline_mode=True)
    assert '`kova add ' in err and err.count('\n') == 1, err

# A newer major version is named, and the command named takes it.
publish('json', '3.0.0')
newer = 'note: json 3.0.0 is a new major version: kova add json@3.0.0\n'
says(app, 'json', out='json: 2.3.0 is the newest 2.x version\n', err=newer)
ahead = major('ahead', dep('json', '2.1.0'))
says(ahead, 'json', out='json: 2.1.0 → 2.3.0\n', err=newer)
says(ahead, 'json@3.0.0', out='json: 2.3.0 → 3.0.0\n', lines=[dep('json', '3.0.0')])
says(project('new'), base + 'json', out='json@3.0.0\n')

# A release whose tag is gone still beats the lower one that is left.
publish('gone', '1.0.0', '1.1.0')
kept = major('kept', dep('gone', '1.1.0'))
git(repos / 'gone', 'tag', '-d', 'v1.1.0')
says(kept, 'gone', out='gone: 1.1.0 is the newest version\n', lines=[dep('gone', '1.1.0')])

# Only a version accepts files that don't match the hash; a missing one is written.
wrong = re.sub(r'b3:[0-9a-f]{64}', 'b3:' + '0' * 64, dep('json', '3.0.0'))
reject(major('changed', wrong), 'json', 'error[deps-hash]')
says(major('hashless', re.sub(r', hash = "[^"]*"', '', dep('json', '3.0.0'))), 'json',
     out='json: 3.0.0 is the newest version\n', lines=[dep('json', '3.0.0')])

# The build may use a higher version than the line asks for.
publish('text', '1.2.0', '1.3.0', '1.4.0')
publish('right', '1.2.0', needs=[('text', '1.4.0')])
raised = '; the build uses 1.4.0, asked for by right 1.2.0\n'
used = major('used', dep('text', '1.2.0'), dep('right', '1.2.0'))
says(used, 'text@1.3.0', out='text: 1.2.0 → 1.3.0' + raised)
git(repos / 'text', 'tag', '-d', 'v1.4.0')
says(used, 'text', out='text: 1.3.0 is the newest version' + raised)
says(used, 'text@1.3.0', out='text@1.3.0' + raised)
says(major('used_up', dep('text', '1.2.0'), dep('right', '1.2.0')), 'text', out='text: 1.2.0 → 1.3.0' + raised)

# A new dependency that the build already uses stays on that major version, in any order.
publish('left', '1.0.0', '1.1.0', needs=[('json', '1.2.0')])
held = 'note: json 3.0.0 is a new major version, but left 1.1.0 asks for 1.2.0\n'
reached = major('reached', dep('left', '1.1.0'))
says(reached, base + 'json', out='json@1.3.0\n', err=held)
says(reached, 'json', out='json: 1.3.0 is the newest 1.x version\n', err=held)
for i, words in enumerate((('left', 'json'), ('json', 'left'))):
    lines = {'left': 'left@1.1.0\n', 'json': 'json@1.3.0\n'}
    says(project(f'pair_{i}'), *(base + word for word in words), out=''.join(lines[word] for word in words), err=held)

# The URL of a local copy's package takes the copy's major version.
project('json_copy', source=body % 1)
copy = (work / 'json_copy').rename(work / 'json')
(copy / 'kova.toml').write_text('name = "json"\nversion = "2.5.0"\n')
local = major('local', 'json = { path = "../json" }')
says(local, 'json', out='json: ../json\n')
says(local, base + 'json', out='json@2.3.0\n', err=newer, lines=[dep('json', '2.3.0')])
(copy / 'kova.toml').write_text('name = "json"\nversion = "4.0.0"\n')
unreleased = major('unreleased', 'json = { path = "../json" }')
err = reject(unreleased, base + 'json', 'no `vX.Y.Z` tag on the major version of 4.0.0')
assert f'`kova add {base}json@3.0.0`' in err, err
fixed(unreleased, base + 'json@3.0.0')

# A newest version that is refused: no older one is tried, and the message names it.
publish('program', '1.0.0', '1.1.0')
publish('program', '1.2.0', code='fn main() {}\n')
publish('program', '2.0.0')
publish('broken', '1.0.0', '1.1.0')
release(repos / 'broken', 'broken', '1.2.0', body % 1, extra='speed = "high"\n')
publish('clash', '1.0.0', '1.1.0')
publish('clash', '1.2.0', needs=[('json', '3.0.0')])
unchanged = 'note: `kova.toml` is unchanged; `kova add` tried '
for name, hint in (('program', 'program@1.2.0/src/lib.kova:1` declares `main`'),
                   ('broken', 'broken@1.2.0/kova.toml:3'),
                   ('clash', 'run `kova add clash@1.2.0 json@3.0.0`')):
    app = major('refused_' + name, dep('json', '2.1.0'), dep(name, '1.0.0'))
    err = reject(app, name, hint)
    assert f'{unchanged}{name} 1.2.0\n' in err, err
    # Another argument doesn't get in either, and its newer major version is still named.
    err = reject(app, ['json', name], f'{unchanged}json 2.3.0, {name} 1.2.0\n')
    assert newer in err or name == 'clash', err
app = major('refused_new', dep('json', '2.1.0'))
reject(app, base + 'program@1.2.0', 'declares `main`')
fixed(major('both_up', dep('json', '2.1.0'), dep('clash', '1.0.0')), 'clash@1.2.0', 'json@3.0.0')
app = major('refused_later', dep('program', '1.0.0'))
assert 'note: program 2.0.0 is a new major version: kova add program@2.0.0\n' in reject(app, 'program', 'main')

# So is one of an argument that wasn't reached, by URL where `[deps]` has no Git line for it.
app = major('refused_first', dep('program', '1.0.0'), dep('json', '2.1.0'))
assert newer in reject(app, ['program@1.2.0', 'json'], 'main')
app = major('refused_reached', dep('left', '1.1.0'), dep('program', '1.0.0'))
assert held in reject(app, [base + 'json', 'program'], 'main')
(copy / 'kova.toml').write_text('name = "json"\nversion = "2.5.0"\n')
app = major('refused_copy', 'json = { path = "../json" }', dep('clash', '1.0.0'))
err = reject(app, [base + 'json', 'clash'], f'kova add {base}json@3.0.0')
assert f'run `kova add clash@1.2.0 {base}json@3.0.0`' in err and f'version: kova add {base}json@3.0.0\n' in err, err
fixed(app, 'clash@1.2.0', base + 'json@3.0.0')

# The package a refused command would have added isn't in `[deps]`, so the message gives its URL.
app = major('refused_asker', dep('json', '3.0.0'))
err = reject(app, base + 'left@1.1.0', f'one that asks for `json` 3.x: `kova add {base}left@<version>`')
assert f'run `kova add {base}left@1.1.0 json@1.2.0`' in err and 'as `kova add' not in err, err
fixed(app, base + 'left@1.1.0', 'json@1.2.0')

# Names, URLs and paths in one command, each with or without a version.
project('near', source=body % 1)
mixed = major('mixed', dep('text', '1.2.0'), dep('gone', '1.0.0') + '  # keep', 'near = { path = "../near" }')
says(mixed, base + 'left@1.0.0', 'gone', '../near', 'text@1.3.0', base + 'json',
     out='left@1.0.0\ngone: 1.0.0 is the newest version\nnear: ../near\ntext: 1.2.0 → 1.3.0\njson@1.3.0\n',
     err=held.replace('1.1.0', '1.0.0'),
     lines=[dep('text', '1.3.0'), dep('gone', '1.0.0') + '  # keep', 'near = { path = "../near" }',
            dep('left', '1.0.0'), dep('json', '1.3.0')])
invoke(mixed, 'check', '--release')
for words in (['text', 'text@1.3.0'], ['text', base + 'text'], ['near', '../near'], [base + 'right', base + 'right@1.2.0'],
              ['../near', str(work / 'near')]):
    reject(mixed, words, f'`{words[0]}` and `{words[1]}` are the same package', code=2)
reject(mixed, ['text', 'json@v1'], 'is not a version', code=2)
reject(mixed, ['text@1.2.0', 'other'], '`other` is not in `[deps]`')

# Two wrong hashes: each alone leaves the other, one command repairs both, and every error names it.
hashes = [re.sub(r'b3:[0-9a-f]{64}', 'b3:' + '0' * 64, dep(name, version)) for name, version in
          (('text', '1.3.0'), ('gone', '1.0.0'))]
repair = major('repair', *hashes)
assert invoke(repair, 'check', '--release', code=1)[0].count('run `kova add text@1.3.0 gone@1.0.0`') == 2
reject(repair, 'text@1.3.0', 'run `kova add text@1.3.0 gone@1.0.0`')
reject(repair, base + 'right', f'run `kova add {base}right text@1.3.0 gone@1.0.0`')
says(repair, 'text@1.3.0', 'gone@1.0.0', out='text@1.3.0\ngone@1.0.0\n', lines=[dep('text', '1.3.0'), dep('gone', '1.0.0')])

# A 0.x package that the edit moves away from what a package in the build asks for.
publish('ink', '0.3.2', '0.4.0', '0.4.1')
publish('pen', '1.2.0', needs=[('ink', '0.3.2')])
publish('nib', '1.0.0', needs=[('ink', '0.4.0')])
used_where = 'warning: ink 0.4.1 is used where pen 1.2.0 asks for 0.3.2; it may behave differently\n'
zero = major('zero', dep('ink', '0.3.2'), dep('pen', '1.2.0'))
says(zero, 'ink', out='ink: 0.3.2 → 0.4.1\n', err=used_where)
says(zero, 'ink', out='ink: 0.4.1 is the newest version\n')
says(zero, base + 'nib', out='nib@1.0.0\n')
says(major('zero_alone', dep('ink', '0.3.2')), 'ink', out='ink: 0.3.2 → 0.4.1\n',
     err='warning: ink 0.4.1 may behave differently from 0.3.2\n')
says(major('zero_patch', dep('ink', '0.4.0')), 'ink', out='ink: 0.4.0 → 0.4.1\n')
zero = major('zero_by_other', dep('ink', '0.3.2'), dep('pen', '1.2.0'))
says(zero, base + 'nib', out='nib@1.0.0\n', err='warning: ink 0.4.0 is used where zero_by_other asks for 0.3.2, '
     'pen 1.2.0 for 0.3.2; it may behave differently\n')
says(zero, 'ink@0.3.2', out='ink@0.3.2; the build uses 0.4.0, asked for by nib 1.0.0\n')
invoke(zero, 'check', '--release')
assert invoke(zero, 'check')[1] == ''
# Its line catches up with what the build already used: nothing moves.
raised_ink = major('zero_raised', dep('ink', '0.3.2'), dep('nib', '1.0.0'))
says(raised_ink, 'ink', out='ink: 0.3.2 → 0.4.1\n')
publish('ink', '1.0.0')
says(zero, 'ink', out='ink: 0.3.2 → 1.0.0\n', err='warning: ink 1.0.0 is used where pen 1.2.0 asks for 0.3.2, '
     'nib 1.0.0 for 0.4.0; it may behave differently\n')

# With a dependency missing from the cache, the graph before the edit is unknown, not fetched.
zero = major('zero_cold', dep('ink', '0.4.1'), dep('pen', '1.2.0'), dep('text', '1.2.0'))
shutil.rmtree(work / 'cache/kova/deps')
says(zero, 'text@1.3.0', out='text: 1.2.0 → 1.3.0\n', err=used_where)

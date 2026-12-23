"""Add, upgrade and name prerelease versions: one is taken only when asked for."""
import re

from packages import base, body, dep, fixed, git, invoke, major, project, publish, reject, release, repos, says, work


def named(err):
    """The one command that a message gives, as the arguments of `kova add`."""
    (command,) = re.findall(r'kova add ([^`\n]+)', err)
    return command.split()


# A new dependency takes the newest release, and the report names the newest prerelease if that is newer.
publish('json', '1.9.0', '2.0.0-beta.2', '2.0.0-rc.9', '2.0.0-rc.10')
note = 'note: json 2.0.0-rc.10 is a newer prerelease: kova add json@2.0.0-rc.10\n'
app = project('new')
says(app, base + 'json', out='json@1.9.0\n', err=note)
# A listed one is told only of its own major version, as an upgrade is.
says(app, 'json', out='json: 1.9.0 is the newest release\n', lines=[dep('json', '1.9.0')])
says(app, *named(note), out='json: 1.9.0 → 2.0.0-rc.10\n', lines=[dep('json', '2.0.0-rc.10')])
invoke(app, 'check', '--release')

# A line on a prerelease stays until a newer release, and names a newer prerelease.
says(app, 'json', out='json: 2.0.0-rc.10 stays, as no release is newer\n')
early = major('early', dep('json', '2.0.0-beta.2'))
says(early, 'json', out='json: 2.0.0-beta.2 stays, as no release is newer\n', err=note, lines=[dep('json', '2.0.0-beta.2')])
says(early, *named(note), out='json: 2.0.0-beta.2 → 2.0.0-rc.10\n')
publish('json', '2.0.0', '2.1.0-alpha.0')
says(app, 'json', out='json: 2.0.0-rc.10 → 2.0.0\n', lines=[dep('json', '2.0.0')],
     err='note: json 2.1.0-alpha.0 is a newer prerelease: kova add json@2.1.0-alpha.0\n')
ahead = major('ahead', dep('json', '2.1.0-alpha.0'))
says(ahead, 'json', out='json: 2.1.0-alpha.0 stays, as no release is newer\n')
publish('json', '3.0.0')
says(ahead, 'json', out='json: 2.1.0-alpha.0 stays, as no 2.x release is newer\n',
     err='note: json 3.0.0 is a new major version: kova add json@3.0.0\n')
says(app, 'json', out='json: 2.0.0 is the newest 2.x release\n',
     err='note: json 2.1.0-alpha.0 is a newer prerelease: kova add json@2.1.0-alpha.0\n'
         'note: json 3.0.0 is a new major version: kova add json@3.0.0\n')

# 0.x and 1.x are one major version, so a prerelease of 1.0.0 is on the line of 0.9.0.
publish('young', '0.9.0', '1.0.0-rc.1')
grown = major('grown', dep('young', '0.9.0'))
says(grown, 'young', out='young: 0.9.0 is the newest release\n',
     err='note: young 1.0.0-rc.1 is a newer prerelease: kova add young@1.0.0-rc.1\n')
says(grown, 'young@1.0.0-rc.1', out='young: 0.9.0 → 1.0.0-rc.1\n',
     err='warning: young 1.0.0-rc.1 may behave differently from 0.9.0\n')

# A repository with only prereleases is refused, and the command named takes the newest.
publish('soon', '1.0.0-alpha.3', '1.0.0-beta.1')
app = project('only')
err = reject(app, base + 'soon', 'has only prereleases, and one is taken only when asked for; the newest is 1.0.0-beta.1')
assert named(err) == [base + 'soon@1.0.0-beta.1'], err
fixed(app, *named(err))
says(app, 'soon', out='soon: 1.0.0-beta.1 stays, as no release is newer\n')

# So is a new dependency that the build uses at a prerelease, with no release on that major version.
publish('text', '1.0.0', '2.0.0-rc.1')
publish('left', '1.0.0', needs=[('text', '2.0.0-rc.1')])
app = major('reached', dep('left', '1.0.0'))
err = reject(app, base + 'text', 'has only prereleases on the major version of 2.0.0-rc.1, which the build uses')
assert named(err) == [base + 'text@2.0.0-rc.1'], err
publish('text', '2.0.0-rc.2')
err = reject(app, base + 'text', 'the newest is 2.0.0-rc.2')
fixed(app, *named(err))
publish('text', '2.0.0', '2.1.0-rc.1', '2.1.0-rc.2')
says(major('reached_release', dep('left', '1.0.0')), base + 'text', out='text@2.0.0\n',
     err='note: text 2.1.0-rc.2 is a newer prerelease: kova add text@2.1.0-rc.2\n')
# The release may be lower than the prerelease in use, whose asker is named; the build's own newer one isn't.
publish('later', '1.0.0', needs=[('text', '2.1.0-rc.2')])
says(major('reached_lower', dep('later', '1.0.0')), base + 'text',
     out='text@2.0.0; the build uses 2.1.0-rc.2, asked for by later 1.0.0\n',
     err='warning: text 2.1.0-rc.2 is used where reached_lower asks for 2.0.0; it may behave differently\n')

# Nor does the URL of a local copy's package take one.
copied = project('soon_copy', source=body % 1).rename(work / 'soon')
(copied / 'kova.toml').write_text('name = "soon"\nversion = "1.0.0-rc.1"\n')
app = major('copied', 'soon = { path = "../soon" }')
err = reject(app, base + 'soon', 'the newest is 1.0.0-beta.1')
fixed(app, *named(err))
(copied / 'kova.toml').write_text('name = "young"\nversion = "2.0.0-rc.1"\n')
publish('young', '2.0.0-alpha.1')
app = major('copied_ahead', 'young = { path = "../soon" }')
err = reject(app, base + 'young', 'has only prereleases on the major version of 2.0.0-rc.1, which the build uses')
assert f'`kova add {base}young@2.0.0-alpha.1`' in err, err
fixed(app, base + 'young@2.0.0-alpha.1')

# A request for a release that the edit gives a prerelease is reported, as a move of a 0.x version is.
publish('right', '1.2.0', needs=[('text', '2.0.0')])
moved = major('moved', dep('right', '1.2.0'), dep('text', '2.0.0'))
says(moved, 'text@2.1.0-rc.1', out='text: 2.0.0 → 2.1.0-rc.1\n',
     err='warning: text 2.1.0-rc.1 is used where right 1.2.0 asks for 2.0.0; it may behave differently\n')
says(moved, 'text@2.1.0-rc.2', out='text: 2.1.0-rc.1 → 2.1.0-rc.2\n',
     err='warning: text 2.1.0-rc.2 is used where right 1.2.0 asks for 2.0.0; it may behave differently\n')
says(moved, 'text', out='text: 2.1.0-rc.2 stays, as no release is newer\n')
says(major('moved_by_other', dep('right', '1.2.0')), base + 'later', out='later@1.0.0\n',
     err='warning: text 2.1.0-rc.2 is used where right 1.2.0 asks for 2.0.0; it may behave differently\n')
says(major('moved_alone', dep('text', '2.0.0')), 'text@2.1.0-rc.1', out='text: 2.0.0 → 2.1.0-rc.1\n',
     err='warning: text 2.1.0-rc.1 may behave differently from 2.0.0\n')
# To the release of the prerelease asked for is what a prerelease is for.
says(major('released', dep('left', '1.0.0'), dep('text', '2.0.0-rc.1')), 'text', out='text: 2.0.0-rc.1 → 2.0.0\n',
     err='note: text 2.1.0-rc.2 is a newer prerelease: kova add text@2.1.0-rc.2\n')

# Another argument's request holds the package to its major version, so no prerelease of the next is named.
publish('wide', '1.0.0', '1.1.0', '2.0.0-rc.1')
publish('narrow', '1.0.0', needs=[('wide', '1.0.0')])
says(project('together'), base + 'wide', base + 'narrow', out='wide@1.1.0\nnarrow@1.0.0\n')

# A refused command names it too, by URL while `[deps]` has no line for it.
publish('program', '1.0.0')
publish('program', '1.1.0', code='fn main() {}\n')
publish('program', '1.2.0-rc.1')
app = project('refused')
err = reject(app, base + 'program', 'declares `main`')
assert f'program 1.2.0-rc.1 is a newer prerelease: kova add {base}program@1.2.0-rc.1\n' in err, err
fixed(app, *named(err))

# The tag of a prerelease whose `kova.toml` gives the release's version.
release(repos / 'untold', 'untold', '1.0.0', body % 1, tag=False)
git(repos / 'untold', 'tag', 'v1.0.0-rc.1')
reject(project('told'), base + 'untold@1.0.0-rc.1', 'at the tag `v1.0.0-rc.1` is version 1.0.0')

# Each refused spelling gives the version it may mean.
ends = 'a prerelease ends in `-alpha.N`, `-beta.N` or `-rc.N`'
app = major('spelled', dep('json', '1.9.0'))
for word, rule, meant in (
        ('2.0.0-rc10', ends, '2.0.0-rc.10'), ('2.0.0-RC.10', ends, '2.0.0-rc.10'), ('2.0.0-beta', ends, '2.0.0-beta.0'),
        ('2.0.0rc10', ends, '2.0.0-rc.10'), ('2.0.0-rc.010', 'a version\'s numbers are written with no leading zeros', '2.0.0-rc.10'),
        ('2.0-rc.10', 'a version is three numbers joined by dots', '2.0.0-rc.10'),
        ('v2.0.0-rc.10', 'a version is written without the `v` of its tag', '2.0.0-rc.10'),
        ('^2.0.0-rc.10', 'a version has no sign before its numbers', '2.0.0-rc.10'),
        ('2.0.0-rc.10+linux.5', 'a version has no `+` part', '2.0.0-rc.10')):
    err = reject(app, f'json@{word}', f'`{word}` is not a version: {rule}; use `json@{meant}`\n', code=2)
for word in ('preview.1', 'experimental.1', 'dev1'):
    reject(app, f'json@2.0.0-{word}', f'`2.0.0-{word}` is not a version: {ends}; '
           'use `json@2.0.0-alpha.1`, `json@2.0.0-beta.1` or `json@2.0.0-rc.1`\n', code=2)
fixed(app, 'json@2.0.0-rc.10')

"""Add dependencies from local repositories, and check the manifest and cache on disk."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
from itertools import permutations
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

from packages import (base, body, dep, dep_line, env, fixed, git, invoke, kova, major, manifest, offline, project, reject,
                      release, repos, work)

lib_url = base + 'download-name'
mid_url = 'git@git.example:middle'
lib = repos / 'download-name'
release(lib, 'tools_lib', '1.9.0', body % 9, cmd=True)
release(lib, 'tools_lib', '1.10.0', body % 10, cmd=True)
for tag in ('latest', 'v9.0.0-beta', 'v01.99.0', 'v20.0'):
    git(lib, 'tag', tag)
git(lib, 'branch', 'v1.9.0')  # The same-named branch points to the wrong commit.
git(lib, 'branch', 'v99.0.0')  # A branch is not a version.

auto = project('auto')
original = manifest(auto)
usage = invoke(auto, 'add', '--help')[0]
assert 'upgrade to the newest release' in usage and 'all of them, or none' in usage
assert invoke(auto, 'add', code=2)[1].endswith(usage)
assert invoke(auto / 'src', 'add', lib_url) == ('tools_lib@1.10.0\n', f'package auto at {auto}\n')
assert re.fullmatch(re.escape(original + b'\n[deps]\n') + dep_line('tools_lib', lib_url, '1.10.0') + b'\n', manifest(auto))
newest_line = manifest(auto).splitlines()[-1].decode()
assert not (work / 'unintended').exists()
reject(auto, '../lib', 'does not lead to a directory')
for word, meant in (('v1.9.0', '1.9.0'), ('1.9', '1.9.0'), ('01.9.0', '1.9.0'), ('v1.9.0-rc1', '1.9.0-rc.1'),
                    ('^1.9.0', '1.9.0'), ('>=1.9', '1.9.0')):
    reject(auto, f'tools_lib@{word}', f'`{word}` is not a version: ', code=2)
    reject(auto, f'tools_lib@{word}', f'; use `tools_lib@{meant}`\n', code=2)
reject(auto, lib_url + '@latest', 'is not a version: a version is three numbers joined by dots, as in `1.2.0`', code=2)
reject(auto, 'not_listed', 'add it by its Git URL')

# A path is relative to the caller when adding, and to kova.toml when read.
# Neither the first local build nor following edits populate the dependency cache.
local = project('local_dev', source=body % 21)
app = project('path_app', '\n[deps] # keep\n', source='''import local_dev

fn main() u8 {
    return local_dev::value()
}
''')
local_cache = work / 'local-only-cache'
local_env = dict(offline, XDG_CACHE_HOME=str(local_cache))

def local_run(cwd, *args, code=0, env=local_env):
    p = subprocess.run([kova, *args], cwd=cwd, env=env, text=True, capture_output=True, timeout=30)
    assert p.returncode == code, (args, p)
    return p

original = manifest(app)
assert local_run(app / 'src', 'add', '../../local_dev').stdout == 'local_dev: ../local_dev\n'
with_path = original + b'local_dev = { path = "../local_dev" }\n'
assert manifest(app) == with_path
assert local_run(app, 'add', '../local_dev').stdout == 'local_dev: ../local_dev\n'
assert local_run(app, 'add', 'local_dev').stdout == 'local_dev: ../local_dev\n'
assert manifest(app) == with_path
reject(app, 'local_dev@1.0.0', 'has no requested version')
# Build from outside the package, and change only the dependency between runs.
local_run(work, 'run', '--release', str(app), code=21)
(local / 'src/app.kova').write_text(body % 22)
local_run(work, 'run', '--release', str(app), code=22)
assert not (local_cache / 'kova/deps').exists()

# Even on a machine with no git, a file URL should point the writer to the path form.
file_url_app = project('file_url')
file_url = local.as_uri() + '@1.0.0'
reject(file_url_app, file_url, 'use `kova add ../dir`', offline_mode=True)
original = manifest(file_url_app)
no_git = local_run(file_url_app, 'add', file_url, code=1, env=dict(local_env, PATH=str(work)))
assert 'use `kova add ../dir`' in no_git.stderr, no_git.stderr
assert manifest(file_url_app) == original

# Git quotes the missing path in its error. Its name isn't a transport refusal.
missing = (repos / "fatal: transport 'file' not allowed").as_uri()
reject(file_url_app, missing, f'could not check `{missing}` for versions; for local development, use `kova add ../dir`')

# Without a version, git needs permission to list tags before it can fetch one.
tagged = repos / 'tagged'
release(tagged, 'tagged', '0.1.0', body % 1)
reject(file_url_app, tagged.as_uri(), 'for a trusted local Git repository, rerun with `GIT_ALLOW_PROTOCOL=file`',
       offline_mode=True)
assert invoke(file_url_app, 'add', tagged.as_uri()) == ('tagged@0.1.0\n', '')

# A symlink to a local directory is valid; a link back to the root is still a cycle.
(work / 'local_link').symlink_to(local, target_is_directory=True)
assert local_run(app, 'add', str(work / 'local_link')).stdout == 'local_dev: ../local_dev\n'
assert manifest(app) == with_path
(work / 'path_app_link').symlink_to(app, target_is_directory=True)
(local / 'kova.toml').write_text(manifest(local).decode() + '\n[deps]\npath_app = { path = "../path_app_link" }\n')
cycle = local_run(app, 'check', '--release', code=1)
assert 'error[deps-path-cycle]' in cycle.stdout and 'path = "../path_app_link"' in cycle.stdout, cycle
(local / 'kova.toml').write_bytes(manifest(local).split(b'\n[deps]')[0])

# Adding a local tree may not write a dependency on a program, even indirectly.
project('path_program')
project('path_relay', '\n[deps]\npath_program = { path = "../path_program" }\n', source=body % 2)
reject(app, '../path_program', '`../path_program/src/app.kova:1` declares `main`')
reject(app, '../path_relay', '`../path_program/src/app.kova:1` declares `main`')

# A fetched package can't be repaired by adding a path line to its manifest.
git_import = project('git_import', '\n[deps]\nlocal_dev = { path = "../local_dev" }\n')
release(repos / 'git_consumer', 'git_consumer', '1.0.0', 'import local_dev\n\npub fn value() u8 {\n    return local_dev::value()\n}\n')
invoke(git_import, 'add', base + 'git_consumer@1.0.0')
out, _ = invoke(git_import, 'check', '--release', code=1)
assert 'git_consumer@1.0.0/src/lib.kova:1:8: error[not-a-dependency]' in out, out
assert 'the Git package must list `local_dev` from Git, not by local path' in out, out

# A local copy reached through another local path also replaces Git requests
# encountered before it, including requests from Git packages. One notice per build.
bridge_url = base + 'bridge'
release(repos / 'bridge', 'bridge', '1.0.0', 'import tools_lib\n\npub fn value() u8 {\n    return tools_lib::value()\n}\n',
        extra='\n[deps]\n' + newest_line + '\n')
override = project('override', source='''import bridge
import tools_lib
import std::testing

test "both callers see the local copy" {
    testing::expect(bridge::value() == 42 && tools_lib::value() == 42)
}
''')
(override / 'src/app.kova').rename(override / 'src/app.test.kova')
invoke(override, 'add', bridge_url + '@1.0.0')
invoke(override, 'add', lib_url + '@1.10.0')
project('tools_lib', source=body % 42)
project('relay_local', '\n[deps]\ntools_lib = { path = "../tools_lib" }\n', source=body % 2)
notice = 'note: using `tools_lib` at `../tools_lib` instead of the Git dependency\n'
git_hash = newest_line.split('b3:', 1)[1][:64]
git_copy, = (work / 'cache/kova/deps').glob('b3-' + git_hash + '-*')
backup = work / 'held-git-copy'
git_copy.rename(backup)
try:
    assert invoke(override, 'add', '../relay_local', offline_mode=True)[1] == notice
    assert invoke(override, 'test', '--release', offline_mode=True)[1] == notice
    assert invoke(override, 'test', '--release', '--name=both callers see the local copy', offline_mode=True)[1] == notice

    # Focused runs and multi-program builds use the same selection. A multi-program
    # build reports the override once, not once for each program it compiles.
    names = ('query', 'verify')
    for name in names:
        cmd = override / 'cmd' / name
        cmd.mkdir(parents=True)
        (cmd / 'main.kova').write_text('''import bridge
import tools_lib

fn main() u8 {
    return bridge::value() + tools_lib::value()
}
''')
    out, err = invoke(override, 'run', '--release', 'cmd/query', code=84, offline_mode=True)
    assert not out and err == notice, (out, err)
    for target in [('cmd',), ()]:
        out, err = invoke(override, 'build', '--release', *target, offline_mode=True)
        assert err == notice, (target, out, err)
        for name in names:
            exe = override / 'kova-out/release' / name
            assert subprocess.run([exe], timeout=30).returncode == 84
finally:
    backup.rename(git_copy)
shutil.copytree(work / 'tools_lib', work / 'other_tools_lib')
reject(override, '../other_tools_lib', 'a build has one copy of each package', offline_mode=True)
# Adding the path can replace a listed Git line, and an explicit Git URL switches it back.
assert invoke(override, 'add', '../tools_lib', offline_mode=True)[0] == 'tools_lib: ../tools_lib\n'
assert b'tools_lib = { path = "../tools_lib" }' in manifest(override)
invoke(override, 'add', lib_url + '@1.10.0', offline_mode=True)
assert newest_line.encode() in manifest(override)

# Append to a table with a comment on its header, before a later table. A missing
# terminal newline, CRLF, inline comments and other tables are not reformatted.
comments = project('comments', '\n[deps] # keep header\n\n# keep c section\n[c]\nlibs = [] # keep tail')
cp = comments / 'kova.toml'
cp.write_bytes(manifest(comments).replace(b'\n', b'\r\n'))
before, after = manifest(comments).split(b'\r\n\r\n# keep c section', maxsplit=1)
after = b'\r\n# keep c section' + after
assert invoke(comments, 'add', lib_url + '@1.9.0') == ('tools_lib@1.9.0\n', '')
assert re.fullmatch(re.escape(before + b'\r\n') + dep_line('tools_lib', lib_url, '1.9.0') + b'\r\n' + re.escape(after), manifest(comments))
cp.write_bytes(manifest(comments).replace(b'tools_lib = ', b'  tools_lib  =\t').replace(b' }\r\n', b' }  # keep pin\r\n'))
assert invoke(comments, 'add', 'tools_lib@1.10.0') == ('tools_lib: 1.9.0 → 1.10.0\n', '')
assert manifest(comments) == before + b'\r\n  tools_lib  =\t' + newest_line.split(' = ', 1)[1].encode() + b'  # keep pin\r\n' + after
unchanged = cp.stat()
assert invoke(comments, 'add', 'tools_lib@1.10.0', offline_mode=True) == ('tools_lib@1.10.0\n', '')
assert cp.stat().st_mtime_ns == unchanged.st_mtime_ns and cp.stat().st_ino == unchanged.st_ino

# The requested minimum and the version selected through another package differ.
release(repos / 'middle', 'middle', '2.0.0', body % 0, extra='\n[deps]\n' + newest_line + '\n')
app = project('app', source='import tools_lib\n\nfn main() u8 {\n    return tools_lib::value()\n}\n')
assert invoke(app, 'add', lib_url + '@1.9.0', offline_mode=True) == ('tools_lib@1.9.0\n', '')
assert invoke(app, 'add', mid_url + '@2.0.0') == ('middle@2.0.0\n', '')
assert invoke(app, 'add', 'tools_lib@1.9.0', offline_mode=True) == (
    'tools_lib@1.9.0; the build uses 1.10.0, asked for by middle 2.0.0\n', '')
assert invoke(app, 'run', code=10, offline_mode=True) == ('', '')

fresh = project('fresh')
reject(fresh, lib_url, f'could not check `{lib_url}` for versions; check the URL and connection', offline_mode=True)
reject(fresh, lib_url + '@99.0.0', 'refs/tags/v99.0.0')  # Only a branch has this name.
reject(fresh, lib_url + '@8.0.0', 'at the tag `v8.0.0`', offline_mode=True)
release(repos / 'program', 'program', '1.0.0', 'fn main() {}\n')
reject(fresh, base + 'program', 'program@1.0.0/src/lib.kova:1` declares `main`')
assert invoke(fresh, 'add', mid_url) == ('middle@2.0.0\n', '')
release(repos / 'fork', 'tools_lib', '1.9.0', body % 19)
reject(fresh, base + 'fork@1.9.0', 'error[deps-source]')
assert invoke(fresh, 'add', lib_url + '@1.9.0') == (
    'tools_lib@1.9.0; the build uses 1.10.0, asked for by middle 2.0.0\n', '')
reject(fresh, base + 'fork@1.9.0', 'already fetched from')

repair = project('repair', f'\n[deps]\nmiddle = {{ git = "{mid_url}", version = "2.0.0" }}\n'
                 f'tools_lib = {{ git = "{lib_url}", version = "1.10.0" }} # keep this\n')
assert 'run `kova add tools_lib@1.10.0`' in invoke(repair, 'check', code=1, offline_mode=True)[0]
assert invoke(repair, 'add', 'tools_lib@1.10.0', offline_mode=True) == ('tools_lib@1.10.0\n', '')
assert manifest(repair).endswith((newest_line + ' # keep this\n').encode())
assert invoke(repair, 'add', 'middle@2.0.0', offline_mode=True) == ('middle@2.0.0\n', '')
assert invoke(repair, 'check', offline_mode=True) == ('', '')

# The next build repairs changed content, and the repaired entry works offline.
hash_ = newest_line.split('b3:', 1)[1][:64]
cache = work / 'cache/kova/deps'
entry, = cache.glob('b3-' + hash_ + '-*')
source = entry / 'src/lib.kova'

# Cold adds/builds can share the cache, and two adds to one package keep both lines.
shutil.rmtree(entry)
parallel = project('parallel')
alias = project('alias') / 'kova.toml'
alias.unlink()
alias.symlink_to(parallel / 'kova.toml')
with ThreadPoolExecutor() as pool:
    add_lib = pool.submit(invoke, parallel, 'add', lib_url + '@1.10.0')
    add_mid = pool.submit(invoke, alias.parent, 'add', mid_url + '@2.0.0')
    run_app = pool.submit(invoke, app, 'run', code=10)
    assert add_lib.result() == ('tools_lib@1.10.0\n', '')
    assert add_mid.result() == ('middle@2.0.0\n', '')
    assert run_app.result() == ('', '')
assert newest_line.encode() in manifest(parallel) and b'\nmiddle = ' in manifest(parallel)
assert alias.is_symlink()
assert invoke(parallel, 'check', offline_mode=True) == ('', '')

source.write_text(body % 99)

# A build that pinned the old directory before the change still uses its paths.
# The repair must leave that directory in place until the pin is released.
fd = os.open(entry, os.O_RDONLY | os.O_DIRECTORY)
try:
    fcntl.flock(fd, fcntl.LOCK_SH)
    repair_attempt = subprocess.run([kova, 'check'], cwd=app, env=env, text=True,
                                    capture_output=True, timeout=30)
    pinned = source.read_text() == body % 99 and os.fstat(fd).st_ino == entry.stat().st_ino
finally:
    os.close(fd)
assert invoke(app, 'run', code=10) == ('', '')
assert source.read_text() == body % 10
assert invoke(app, 'run', code=10, offline_mode=True) == ('', '')

# A changed tag is not allowed to satisfy the manifest hash, even when repairing a cache.
release(lib, 'tools_lib', '1.10.0', body % 11, cmd=True, tag=False)
git(lib, 'tag', '-f', 'v1.10.0')
source.unlink()
entries = set(cache.iterdir())
out, err = invoke(app, 'check', code=1)
assert 'error[deps-hash]' in out and hash_ in out and not err, (out, err)
regressions = []
if not pinned or repair_attempt.returncode != 1 or 'retry after' not in repair_attempt.stdout:
    regressions.append(f'repair touched a pinned entry or failed to name the fix: {repair_attempt}')
if set(cache.iterdir()) != entries:
    regressions.append(f'failed hash verification published: {set(cache.iterdir()) - entries}')
# SHA-256 repositories are valid Git dependencies too. A dependency fetch must
# not run the user's Git checkout hooks.
sha = repos / 'sha_repo'
(sha / 'src').mkdir(parents=True)
git(sha, 'init', '--quiet', '--object-format=sha256')
(sha / '.gitattributes').write_text('*.kova text eol=crlf\n')
release(sha, 'sha_lib', '1.0.0', body % 1)
sha_app = project('sha_app')
sha_add = subprocess.run([kova, 'add', base + 'sha_repo@1.0.0'], cwd=sha_app, env=env,
                         text=True, capture_output=True, timeout=30)
if sha_add.returncode != 0 or sha_add.stdout != 'sha_lib@1.0.0\n':
    regressions.append(f'SHA-256 dependency did not fetch: {sha_add}')
else:
    sha_hash = manifest(sha_app).split(b'b3:', 1)[1][:64].decode()
    sha_entry, = cache.glob('b3-' + sha_hash + '-*')
    assert (sha_entry / 'src/lib.kova').read_bytes() == (body % 1).encode()

# One hook for a checkout, and one for the refs a clone makes, from the configuration and from a template.
templates = work / 'templates'
hooks = templates / 'hooks'
hooks.mkdir(parents=True)
marker = work / 'hook-ran'
for name in ('post-checkout', 'reference-transaction'):
    hook = hooks / name
    hook.write_text(f'#!{sys.executable}\nfrom pathlib import Path\nPath({str(marker)!r}).touch()\n')
    hook.chmod(0o755)
for number, given in enumerate((dict(GIT_CONFIG_COUNT='3', GIT_CONFIG_KEY_2='core.hooksPath', GIT_CONFIG_VALUE_2=str(hooks)),
                                dict(GIT_TEMPLATE_DIR=str(templates)))):
    hook_add = subprocess.run([kova, 'add', lib_url + '@1.10.0'], cwd=project(f'hook_app_{number}'),
                              env=dict(env, **given, XDG_CACHE_HOME=str(work / f'hook-cache-{number}')),
                              text=True, capture_output=True, timeout=30)
    if hook_add.returncode != 0 or marker.exists():
        regressions.append(f'dependency fetch ran a hook or failed to fetch: {hook_add}')
        marker.unlink(missing_ok=True)

# `git~1` is another name of `.git` on Windows. Git refuses it, though the machine's configuration
# lets it through, and the error says what to do.
short = repos / 'short_name'
release(short, 'short_name', '1.0.0', body % 1, tag=False)
(short / 'git~1').write_text('x')
git(short, '-c', 'core.protectNTFS=false', 'add', '.')
git(short, 'commit', '--quiet', '-m', 'short')
git(short, 'tag', 'v1.0.0')
off = dict(env, GIT_CONFIG_COUNT='3', GIT_CONFIG_KEY_2='core.protectNTFS', GIT_CONFIG_VALUE_2='false')
short_add = subprocess.run([kova, 'add', base + 'short_name@1.0.0'], cwd=project('short_app'), env=off,
                           text=True, capture_output=True, timeout=30)
if short_add.returncode != 1 or not all(part in short_add.stderr for part in
                                        ("invalid path 'git~1'", 'depend on a version without the file')):
    regressions.append(f'a name git refuses was taken or not explained: {short_add}')

assert not regressions, '\n'.join(regressions)
assert invoke(auto, 'add', 'tools_lib@1.10.0') == ('tools_lib@1.10.0\n', '')
assert manifest(auto).splitlines()[-1].decode() != newest_line
assert invoke(auto, 'check', offline_mode=True) == ('', '')

# Simulate an editor saving the manifest while add is blocked in Git.
edit_app = project('edit_app')
edit_manifest = edit_app / 'kova.toml'
original = edit_manifest.read_bytes()
comment = b'# new comment added while fetching\n'
wrapper = work / 'git-wrapper/git'
wrapper.parent.mkdir()
wrapper.write_text(f'#!{sys.executable}\n'
                   'import os, sys\n'
                   'if "clone" in sys.argv[1:]:\n'
                   f'    with open({str(edit_manifest)!r}, "ab") as file: file.write({comment!r})\n'
                   f'os.execv({shutil.which("git")!r}, ["git", *sys.argv[1:]])\n')
wrapper.chmod(0o755)
edit_add = subprocess.run([kova, 'add', lib_url + '@1.10.0'], cwd=edit_app,
                          env=dict(env, PATH=str(wrapper.parent) + os.pathsep + env['PATH'],
                                   XDG_CACHE_HOME=str(work / 'edit-cache')),
                          text=True, capture_output=True, timeout=30)
assert edit_add.returncode == 1 and 'run `kova add` again' in edit_add.stderr, edit_add
assert edit_manifest.read_bytes() == original + comment

# Two major versions of one package are refused, and the ways out that the error names work.
json_url, low_url = base + 'json', base + 'low'
release(repos / 'json', 'json', '1.5.0', body % 1)
release(repos / 'json', 'json', '2.0.0', body % 2)


def on_json(name, version, json_version):
    release(repos / name, name, version, 'import json\n\npub fn value() u8 {\n    return json::value()\n}\n',
            extra=f'\n[deps]\n{dep("json", json_version)}\n')


for name in ('left', 'low'):
    on_json(name, '1.0.0', '1.5.0')
    on_json(name, '1.1.0', '2.0.0')
on_json('left', '2.0.0', '2.0.0')
on_json('right', '1.0.0', '2.0.0')
for version in ('1.0.0', '1.1.0'):
    release(repos / 'mid', 'mid', version, body % 0, extra=f'\n[deps]\n{dep("low", version)}\n')


def refused(folder):
    out, _ = invoke(folder, 'check', '--release', code=1)
    assert 'error[deps-major]' in out, out
    return out


# Neither of two dependencies that share `json` can move alone; the command the error names moves both.
both = major('both', dep('json', '1.5.0'), dep('left', '1.0.0'))
reject(both, 'json@2.0.0', 'one that asks for `json` 2.x: `kova add json@2.0.0 left@<version>`')
reject(both, 'left@2.0.0', 'run `kova add left@2.0.0 json@2.0.0`')
assert invoke(both, 'add', 'left@2.0.0', 'json@2.0.0') == ('left: 1.0.0 → 2.0.0\njson: 1.5.0 → 2.0.0\n', '')
invoke(both, 'check', '--release')
assert manifest(both).endswith(f'{dep("json", "2.0.0")}\n{dep("left", "2.0.0")}\n'.encode())

# A new dependency waits for the one line in its way. Every command the error names adds it too:
# the refused one wrote nothing.
wait = major('wait', dep('json', '1.5.0'))
original = manifest(wait)
err = reject(wait, base + 'right@1.0.0', f'run `kova add {base}right@1.0.0 json@2.0.0`')
assert f'use the copy: `kova add {base}right@1.0.0 ../json`' in err and err.count('`kova add ') == 2, err
assert err.endswith('note: `kova.toml` is unchanged\n'), err
fixed(wait, base + 'right@1.0.0', 'json@2.0.0')
assert 'at once' not in refused(major('checked', dep('json', '1.5.0'), dep('right', '1.0.0')))

# Several requests hold `json` back, one from a package `kova.toml` doesn't list.
several = major('several', dep('json', '2.0.0'), dep('left', '1.0.0'), dep('mid', '1.0.0'))
together = 'so give it every change at once, as `kova add '
assert f'{together}left@<version> {low_url}@<version>`' in refused(several)
reject(several, 'json@2.0.0', f'{together}json@2.0.0 left@<version> {low_url}@<version>`')
reject(several, 'left@1.1.0', f': `kova add left@1.1.0 {low_url}@<version>`')
reject(several, low_url + '@1.1.0', f': `kova add {low_url}@1.1.0 left@<version>`')
fixed(several, 'left@1.1.0', low_url + '@1.1.0')

# One command, for each fix that is one.
for name, lines, command in (
        ('stale', (dep('left', '1.0.0'), dep('right', '1.0.0')), 'left@1.1.0'),
        ('back', (dep('json', '2.0.0'), dep('left', '1.0.0')), 'json@1.5.0'),
        ('ahead', (dep('json', '1.5.0'), dep('right', '1.0.0')), 'json@2.0.0'),
        ('deep', (dep('mid', '1.0.0'), dep('right', '1.0.0')), low_url + '@1.1.0'),
        ('above', (dep('mid', '1.0.0'), dep('right', '1.0.0')), 'mid@1.1.0')):
    folder = major('major_' + name, *lines)
    assert f'`kova add {command.rsplit("@")[0]}@' in refused(folder), (name, command)
    fixed(folder, command)

# The order of the lines changes neither the versions chosen nor the error. `core` 1.1.0 is asked
# for by the `beta` 1.0.0 that `extra` asks for, though the build uses `beta` 1.1.0.
on_json('core', '1.0.0', '1.5.0')
on_json('core', '1.1.0', '2.0.0')
for version, core in (('1.0.0', '1.1.0'), ('1.1.0', '1.0.0')):
    release(repos / 'beta', 'beta', version, body % int(version[2]), extra=f'\n[deps]\n{dep("core", core)}\n')
release(repos / 'extra', 'extra', '1.0.0', body % 0, extra=f'\n[deps]\n{dep("beta", "1.0.0")}\n')
errors = set()
for i, lines in enumerate(permutations((dep('json', '1.5.0'), dep('beta', '1.1.0'), dep('extra', '1.0.0')))):
    errors.add(re.sub(r'kova\.toml:\d+|shuffled_\d', '', refused(major(f'shuffled_{i}', *lines))))
assert len(errors) == 1, errors
assert '`core` 1.1.0 (asked for by `beta` 1.0.0, through `extra` 1.0.0)' in errors.pop()

# `alpha` 1.0.0 asks for `gamma` 1.1.0, which asks for `alpha` 1.1.0.
release(repos / 'gamma', 'gamma', '1.0.0', body % 10)
release(repos / 'alpha', 'alpha', '1.1.0', body % 2)
release(repos / 'gamma', 'gamma', '1.1.0', body % 20, extra=f'\n[deps]\n{dep("alpha", "1.1.0")}\n')
release(repos / 'alpha', 'alpha', '1.0.0', body % 1, extra=f'\n[deps]\n{dep("gamma", "1.1.0")}\n')
source = 'import alpha\nimport gamma\n\nfn main() u8 {\n    return alpha::value() + gamma::value()\n}\n'
for i, lines in enumerate(permutations((dep('alpha', '1.0.0'), dep('gamma', '1.0.0'), dep('extra', '1.0.0')))):
    invoke(project(f'settled_{i}', '\n[deps]\n' + '\n'.join(lines) + '\n', source=source), 'run', '--release', code=22)

# A query of the cache reports no conflict, and shows the higher version.
shape = 'import std::serde\n\npub struct Point implements serde::Serialize {\n    pub %s: u32 #key("size"),\n}\n'
release(repos / 'shape', 'shape', '1.0.0', shape % 'before')
release(repos / 'shape', 'shape', '2.0.0', shape % 'after')
release(repos / 'draw', 'draw', '1.0.0', body % 0, extra=f'\n[deps]\n{dep("shape", "2.0.0")}\n')
queried = major('queried', dep('shape', '1.0.0'), dep('draw', '1.0.0'))
refused(queried)
out, err = invoke(queried, 'doc', '--src', 'shape::Point.serialize', offline_mode=True)
assert 'after' in out and 'before' not in out and not err, (out, err)

# A clone beside the package, of the package that asks or of the one asked for.
clones = work / 'clones'
clones.mkdir()
copied = major('copied', dep('mid', '1.0.0'), dep('right', '1.0.0')).rename(clones / 'copied')
for name in ('low', 'json'):
    git(clones, 'clone', '--quiet', repos / name, name)
git(clones / 'low', 'checkout', '--quiet', 'v1.0.0')
assert '`kova add ../low`' in refused(copied) and '`kova add ../json`' in refused(copied)
original = manifest(copied)
invoke(clones / 'low', 'add', 'json@2.0.0')
fixed(copied, '../low')
(copied / 'kova.toml').write_bytes(original)
fixed(copied, '../json')
note = 'note: using `json` at `../json` instead of the Git dependency; it is 2.0.0, and `low` 1.0.0 asks for 1.5.0\n'
assert invoke(copied, 'check', '--release')[1] == note
(copied / 'kova.toml').write_text(manifest(copied).decode() + dep('left', '1.0.0') + '\n')
note = note.replace('`low` 1.0.0 asks for 1.5.0', '`left` 1.0.0 asks for 1.5.0, `low` 1.0.0 for 1.5.0')
for _ in range(2):
    assert invoke(copied, 'check')[1] == note

# The package being built answers a request for another major version of it too.
release(repos / 'back_user', 'back_user', '1.0.0', body % 4, extra=f'\n[deps]\n{dep("json", "1.5.0")}\n')
newest = project('json_next', f'\n[deps]\n{dep("back_user", "1.0.0")}\n',
                 source='import back_user\n\nfn main() u8 {\n    return back_user::value()\n}\n')
(newest / 'kova.toml').write_bytes(manifest(newest).replace(b'"json_next"', b'"json"').replace(b'"1.0.0"', b'"2.0.0"', 1))
note = ('note: `back_user` 1.0.0 asks for `json` 1.5.0 and this is 2.0.0; '
        'programs that use this version are refused until `back_user` moves\n')
for _ in range(2):
    assert invoke(newest, 'run', code=4) == ('', note)

# A local package's line is changed in its own directory.
project('near', f'\n[deps]\n{dep("json", "1.5.0")}\n', source='import json\n\npub fn value() u8 {\n    return json::value()\n}\n')
nearby = major('nearby', 'near = { path = "../near" }', dep('right', '1.0.0'))
assert 'run `kova add json@2.0.0` in `../near`' in refused(nearby)
fixed(work / 'near', 'json@2.0.0')
invoke(nearby, 'check', '--release')

# A package that moved to a new URL for its new major version.
shutil.copytree(repos / 'json', repos / 'new_json')
moved_line = dep('json', '2.0.0').replace(json_url, base + 'new_json')
release(repos / 'late', 'late', '1.0.0', body % 0, extra=f'\n[deps]\n{moved_line}\n')
moved = major('moved', dep('json', '1.5.0'), dep('late', '1.0.0'))
out, _ = invoke(moved, 'check', '--release', code=1)
assert 'error[deps-source]' in out and 'error[deps-major]' not in out, out
assert f'write `git = "{base}new_json"` and `version = "2.0.0"` there, remove its `hash`' in out, out
text = re.sub(r'(json = .*), hash = "[^"]*"', r'\1', manifest(moved).decode())
(moved / 'kova.toml').write_text(text.replace(json_url, base + 'new_json').replace('1.5.0', '2.0.0'))
fixed(moved, 'json@2.0.0')

# The same by one `kova add`, whose error gives that edit: a line's `git` is changed by hand.
fork = major('fork', dep('json', '1.5.0'))
reject(fork, base + 'new_json@2.0.0', 'remove its `hash`, then run `kova add json@2.0.0`')

# The URL of a fork, where another package brings the original in: `kova.toml` has no line to edit.
release(repos / 'json_fork', 'json', '1.9.0', body % 9)
for name, asker in (('fork_same', 'left'), ('fork_other', 'right')):
    folder = major(name, dep(asker, '1.0.0'))
    err = reject(folder, base + 'json_fork', f'the URL that the rest of the build uses: `kova add {json_url}`')
    assert 'at kova.toml' not in err.split('fix:')[1] and 'use the copy: `kova add ../json`' in err, err
    fixed(folder, json_url)

# A listed fork, and a new package that uses the original: that line is there to edit.
forked = major('forked')
invoke(forked, 'add', base + 'json_fork')
err = reject(forked, base + 'left@1.0.0', f'there, remove its `hash`, then run `kova add {base}left@1.0.0 json@1.5.0`')
assert 'depend on another version of `left`; or:' in err, err
(forked / 'kova.toml').write_text(re.sub(r'json = .*', f'json = {{ git = "{json_url}", version = "1.5.0" }}', manifest(forked).decode()))
fixed(forked, base + 'left@1.0.0', 'json@1.5.0')

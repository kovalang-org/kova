"""Add dependencies from local repositories, and check the manifest and cache on disk."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

kova, work = map(Path, sys.argv[1:])
repos = work / 'repos'
repos.mkdir()
base = 'https://git.example/'
lib_url = base + 'download-name'
mid_url = 'git@git.example:middle'
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), GIT_ALLOW_PROTOCOL='file',
           GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', LC_ALL='C',
           GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.com',
           GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.com',
           GIT_CONFIG_COUNT='2', GIT_CONFIG_KEY_0=f'url.{repos.as_uri()}/.insteadOf',
           GIT_CONFIG_VALUE_0=base, GIT_CONFIG_KEY_1=f'url.{repos.as_uri()}/.insteadOf',
           GIT_CONFIG_VALUE_1='git@git.example:')
offline = dict(env, GIT_ALLOW_PROTOCOL='')


def invoke(project, *args, code=0, offline_mode=False):
    p = subprocess.run([kova, *args], cwd=project,
                       env=dict(offline if offline_mode else env, GIT_DIR=str(work / 'unintended')),
                       text=True, capture_output=True, timeout=30)
    assert p.returncode == code, (args, p)
    return p.stdout, p.stderr


def git(repo, *args):
    subprocess.run(['git', '-C', repo, *args], env=env, check=True, timeout=30, capture_output=True)


def release(repo, name, version, code, *, extra='', cmd=False, tag=True):
    if not repo.exists():
        (repo / 'src').mkdir(parents=True)
        git(repo, 'init', '--quiet')
    (repo / 'kova.toml').write_text(f'name = "{name}"\nversion = "{version}"\n' + extra)
    (repo / 'src/lib.kova').write_text(code)
    if cmd:
        (repo / 'cmd/example').mkdir(parents=True, exist_ok=True)
        (repo / 'cmd/example/main.kova').write_text('fn main() {}\n')
    git(repo, 'add', '.')
    git(repo, 'commit', '--quiet', '-m', version)
    if tag:
        git(repo, 'tag', 'v' + version)


def project(name, extra='', source='fn main() {}\n'):
    folder = work / name
    (folder / 'src').mkdir(parents=True)
    (folder / 'src/app.kova').write_text(source)
    (folder / 'kova.toml').write_bytes(f'name = "{name}"\nversion = "1.0.0"\n'.encode() + extra.encode())
    return folder


def manifest(folder):
    return (folder / 'kova.toml').read_bytes()


def dep_line(name, url, version):
    exact = f'{name} = {{ git = "{url}", version = "{version}", hash = "b3:'.encode()
    return re.escape(exact) + rb'[0-9a-f]{64}" \}'


def reject(folder, arg, hint, *, code=1, offline_mode=False):
    original = manifest(folder)
    out, err = invoke(folder, 'add', arg, code=code, offline_mode=offline_mode)
    assert not out and hint in err, (out, err)
    assert manifest(folder) == original


lib = repos / 'download-name'
body = 'pub fn value() u8 {\n    return %d\n}\n'
release(lib, 'tools_lib', '1.9.0', body % 9, cmd=True)
release(lib, 'tools_lib', '1.10.0', body % 10, cmd=True)
for tag in ('latest', 'v9.0.0-beta', 'v01.99.0', 'v20.0'):
    git(lib, 'tag', tag)
git(lib, 'branch', 'v1.9.0')  # The same-named branch points to the wrong commit.
git(lib, 'branch', 'v99.0.0')  # A branch is not a version.

auto = project('auto')
original = manifest(auto)
assert 'add   <git-url|dep>[@version]' in invoke(auto, 'add', '--help')[0]
assert 'kova add <git-url>' in invoke(auto, 'add', code=2)[1]
assert 'one dependency' in invoke(auto, 'add', 'a', 'b', code=2)[1]
assert invoke(auto / 'src', 'add', lib_url) == ('tools_lib@1.10.0\n', f'package auto at {auto}\n')
assert re.fullmatch(re.escape(original + b'\n[deps]\n') + dep_line('tools_lib', lib_url, '1.10.0') + b'\n', manifest(auto))
newest_line = manifest(auto).splitlines()[-1].decode()
assert not (work / 'unintended').exists()
reject(auto, '../lib', 'does not lead to a directory')
reject(auto, 'tools_lib@v1.9.0', 'three numbers', code=2)
reject(auto, lib_url + '@-1.9.0', 'three numbers', code=2)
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
assert invoke(comments, 'add', 'tools_lib@1.10.0') == ('tools_lib@1.10.0\n', '')
assert manifest(comments) == before + b'\r\n  tools_lib  =\t' + newest_line.split(' = ', 1)[1].encode() + b'  # keep pin\r\n' + after
unchanged = cp.stat()
assert invoke(comments, 'add', 'tools_lib@1.10.0', offline_mode=True) == ('tools_lib@1.10.0\n', '')
assert cp.stat().st_mtime_ns == unchanged.st_mtime_ns and cp.stat().st_ino == unchanged.st_ino

# The requested minimum and the version selected through another package differ.
release(repos / 'middle', 'middle', '2.0.0', body % 0, extra='\n[deps]\n' + newest_line + '\n')
app = project('app', source='import tools_lib\n\nfn main() u8 {\n    return tools_lib::value()\n}\n')
assert invoke(app, 'add', lib_url + '@1.9.0', offline_mode=True) == ('tools_lib@1.9.0\n', '')
assert invoke(app, 'add', mid_url + '@2.0.0') == ('middle@2.0.0\n', '')
original = manifest(app)
for spelling in ('tools_lib', lib_url):
    assert invoke(app, 'add', spelling) == ('tools_lib: requested 1.9.0, selected 1.10.0, newest 1.10.0\n', '')
assert invoke(app, 'add', 'tools_lib', offline_mode=True) == ('tools_lib: requested 1.9.0, selected 1.10.0, newest unknown: offline\n', '')
assert manifest(app) == original
assert invoke(app, 'run', code=10, offline_mode=True) == ('', '')

fresh = project('fresh')
reject(fresh, lib_url, 'could not list tags', offline_mode=True)
reject(fresh, lib_url + '@99.0.0', 'refs/tags/v99.0.0')  # Only a branch has this name.
reject(fresh, lib_url + '@8.0.0', 'at the tag `v8.0.0`', offline_mode=True)
release(repos / 'program', 'program', '1.0.0', 'fn main() {}\n')
reject(fresh, base + 'program', 'program@1.0.0/src/lib.kova:1` declares `main`')
assert invoke(fresh, 'add', mid_url) == ('middle@2.0.0\n', '')
release(repos / 'fork', 'tools_lib', '1.9.0', body % 19)
reject(fresh, base + 'fork@1.9.0', 'error[deps-source]')
assert invoke(fresh, 'add', lib_url + '@1.9.0') == ('tools_lib@1.9.0\n', '')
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

hooks = work / 'hooks'
hooks.mkdir()
marker = work / 'hook-ran'
hook = hooks / 'post-checkout'
hook.write_text(f'#!{sys.executable}\nfrom pathlib import Path\nPath({str(marker)!r}).touch()\n')
hook.chmod(0o755)
with_hooks = dict(env, GIT_CONFIG_COUNT='3', GIT_CONFIG_KEY_2='core.hooksPath', GIT_CONFIG_VALUE_2=str(hooks))
hook_app = project('hook_app')
hook_add = subprocess.run([kova, 'add', lib_url + '@1.10.0'], cwd=hook_app,
                          env=dict(with_hooks, XDG_CACHE_HOME=str(work / 'hook-cache')),
                          text=True, capture_output=True, timeout=30)
if hook_add.returncode != 0 or marker.exists():
    regressions.append(f'dependency fetch ran a checkout hook or failed to fetch: {hook_add}')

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

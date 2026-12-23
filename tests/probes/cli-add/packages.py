"""Packages in local repositories, and projects that depend on them."""
from functools import lru_cache
import os
from pathlib import Path
import re
import subprocess
import sys

kova, work = map(Path, sys.argv[1:])
repos = work / 'repos'
repos.mkdir()
base = 'https://git.example/'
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


def reject(folder, args, hint, *, code=1, offline_mode=False):
    """`kova add` refuses `args`, one word or a list, says `hint` and leaves the manifest alone."""
    original = manifest(folder)
    words = [args] if isinstance(args, str) else args
    out, err = invoke(folder, 'add', *words, code=code, offline_mode=offline_mode)
    assert not out and hint in err, (out, err)
    assert manifest(folder) == original
    return err


body = 'pub fn value() u8 {\n    return %d\n}\n'


@lru_cache
def dep(name, version):
    maker = project(f'line_{name}_{re.sub(r"\W", "_", version)}')
    invoke(maker, 'add', f'{base}{name}@{version}')
    return manifest(maker).splitlines()[-1].decode()


def major(name, *lines):
    return project(name, '\n[deps]\n' + ''.join(line + '\n' for line in lines))


def fixed(folder, *args):
    invoke(folder, 'add', *args)
    invoke(folder, 'check', '--release')


def publish(name, *versions, needs=(), code=body % 1):
    lines = ''.join(dep(*need) + '\n' for need in needs)
    for version in versions:
        release(repos / name, name, version, code, extra='\n[deps]\n' + lines if lines else '')


def says(folder, *args, out, err='', lines=None):
    said = invoke(folder, 'add', *args)
    assert said == (out, err), said
    if lines is not None:
        text = f'name = "{folder.name}"\nversion = "1.0.0"\n\n[deps]\n' + ''.join(line + '\n' for line in lines)
        assert manifest(folder).decode() == text

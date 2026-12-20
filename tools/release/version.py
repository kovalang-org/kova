"""Check the release trigger, compiler package, executable and installed source stamp together."""
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ZON = 'build.zig.zon'
PACKAGE = 'compiler/kova.toml'
DRIVER = 'compiler/src/start.kova'


def trigger(text):
    # Accept only the declaration shape used by the build. In particular, an
    # absent or ambiguous old version must not count as a version change.
    matches = re.findall(r'^ *\.version = "([^"]+)",$', text, re.M)
    if len(matches) != 1 or len(re.findall(r'\.version\s*=', text)) != 1:
        raise ValueError(f'{ZON}: expected one .version')
    version = matches[0]
    if not re.fullmatch(r'(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}', version):
        raise ValueError(f'{ZON}: expected a compiler package version, got {version!r}')
    return version


def checkout(root):
    sha = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'], cwd=root, text=True).strip()
    if not re.fullmatch('[0-9a-f]{40}', sha) or os.environ.get('GITHUB_SHA', sha) != sha:
        raise ValueError(f'expected the full release commit, checked out {sha}')
    if subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=no'], cwd=root):
        raise ValueError(f'expected clean sources at {sha}')
    subprocess.run(['git', 'ls-files', '--error-unmatch', '--', ZON, PACKAGE, DRIVER],
                   cwd=root, stdout=subprocess.DEVNULL, check=True)
    version = trigger((root / ZON).read_text())
    if tomllib.loads((root / PACKAGE).read_text()).get('version') != version:
        raise ValueError(f'{PACKAGE}: expected version {version}')
    if re.findall(r'^const COMPILER_VERSION: String = "(.*)"$', (root / DRIVER).read_text(), re.M) != [version]:
        raise ValueError(f'{DRIVER}: expected COMPILER_VERSION {version}')
    return version, sha


def check_install(prefix, version, sha):
    stamp = prefix / 'bin/kova-runtime/commit'
    if stamp.read_bytes() != f'{sha}\n'.encode():
        raise ValueError(f'{stamp}: expected clean source commit {sha}')
    expected = f'kova {version} (commit {sha[:12]})\n'.encode()
    result = subprocess.run([prefix / 'bin/kova', 'version'], capture_output=True, check=True)
    if result.stdout != expected or result.stderr:
        raise ValueError(f'expected {expected!r}, got {result.stdout!r}, stderr {result.stderr!r}')


if __name__ == '__main__':
    try:
        if len(sys.argv) == 1:
            print(checkout(Path.cwd())[0])
        else:
            print(trigger(subprocess.check_output(['git', 'show', f'{sys.argv[1]}:{ZON}'], text=True)))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'version: {error}')

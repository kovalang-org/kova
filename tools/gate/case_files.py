"""Native case targets, prerequisites and local fixture dependencies."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


sys.path.append(str(Path(__file__).resolve().parents[1]))
from target_cases import host_target  # noqa: E402

HOST = host_target()
TARGETS = {f'{system}-{arch}' for system in ('linux', 'macos', 'windows', 'android') for arch in ('x86_64', 'arm64')} | {'browser-wasm', 'ios-arm64'}


def target(case):
    if (case / 'kova.toml').is_file():
        return '.'
    files = sorted(p.name for p in case.glob('*.kova') if p.is_file() and not p.is_symlink())
    if len(files) == 1:
        return files[0]
    sources = [name for name in files if not name.endswith('.test.kova')]
    if len(files) == 2 and len(sources) == 1 and sources[0][:-5] + '.test.kova' in files:
        return sources[0]
    raise ValueError('expected kova.toml or one standalone file pair')


def case_class(case):
    if (case / 'host.c').is_file():
        return 'host-only'
    for name in ('tests.txt', 'runs.txt'):
        path = case / name
        if not path.is_file():
            continue
        for line in path.read_bytes().split(b'\n'):
            # Fixture words have only single quotes and literal space separators, not shell escapes.
            if line.startswith(b'#') or line.count(b"'") % 2:
                continue
            words = re.findall(rb"(?:[^ ']|'[^']*')+", line)
            flags = []
            for index, word in enumerate(words):
                text = word.replace(b"'", b'')
                if name == 'runs.txt' and not text.startswith(b'--'):
                    # A flag after an environment assignment invalidates the whole line.
                    if re.match(rb"[^ ']+=", word):
                        continue
                    break
                if name == 'runs.txt' and len(flags) != index:
                    flags.clear()
                    break
                flags.append(text)
            if b'--sanitize' in flags or b'--sanitize=thread' in flags:
                return 'sanitizer-only'
    return 'eligible'


def needs(case):
    path = case / 'needs.txt'
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith('#'):
                yield line


def target_skip(line, target=HOST):
    names = line.removeprefix('targets:').strip()
    if not names or set(names.split()) - TARGETS:
        raise ValueError(f'invalid targets: {names}')
    if target not in names.split():
        return f'the build is for `{target}`, not `{names}`'


def missing(case, tmp, cc, target=HOST):
    for line in needs(case):
        if line.startswith('targets:'):
            if reason := target_skip(line, target):
                return reason
        elif line.startswith('cpu:'):
            flags = next((s.split(':')[1].split() for s in Path('/proc/cpuinfo').read_text().splitlines()
                          if s.startswith('flags')), []) if sys.platform.startswith('linux') else []
            for feature in line[4:].split():
                if feature not in flags:
                    return f'the CPU lacks `{feature}`'
        elif line.startswith('tools:'):
            for tool in line[6:].split():
                try:
                    subprocess.run([tool, '--version'], capture_output=True)
                except OSError:
                    return f'there is no `{tool}` on the PATH'
        else:
            probe = tmp / 'needs.c'
            probe.write_text(f'#include <{line}>\n')
            try:
                subprocess.run([*cc, '-E', '-o', '/dev/null', probe], capture_output=True, check=True)
            except (OSError, subprocess.CalledProcessError):
                return f'the C compiler finds no `{line}`'


def directories(path):
    return [p for p in path.glob('*') if p.is_dir() and not p.is_symlink()]


def environment(case, tmp, cc):
    # A case's runs share a cache, and each is to be a whole one: none rests on what the one before it kept of the program.
    env = dict({'KOVA_INTERNAL_REUSE': 'off'} | os.environ, XDG_CACHE_HOME=str(tmp / 'cache'), TMPDIR=str(tmp), LC_ALL='C',
               GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/dev/null', GIT_ALLOW_PROTOCOL='file',
               KOVA_TEST_FRESH='1', KOVA_INTERNAL_TEST_NOTICE_SECONDS='0')

    def run(*args, env=env):
        subprocess.run(args, env=env, check=True, stdout=subprocess.DEVNULL)

    libs = tmp / 'libs' / case.name
    for lib in directories(case / 'libs'):
        objects = libs / lib.name
        objects.mkdir(parents=True)
        for source in lib.glob('*.c'):
            if source.is_symlink() or not source.is_file():
                continue
            run(*cc, '-c', '-o', objects / source.with_suffix('.o').name, source)
        # Apple ar takes deterministic timestamps from the environment, not -D.
        flags = 'rcs' if sys.platform == 'darwin' else 'rcsD'
        run(shutil.which('ar') or 'llvm-ar', flags, libs / f'lib{lib.name}.a', *sorted(objects.glob('*.o')),
            env=dict(env, ZERO_AR_DATE='1'))
    if libs.exists():
        env['LIBRARY_PATH'] = str(libs) + (':' + env['LIBRARY_PATH'] if 'LIBRARY_PATH' in env else '')

    repos = tmp / 'repos' / case.name
    for package in directories(case / 'repos'):
        repo = repos / package.name
        run('git', 'init', '--quiet', repo)
        git = ['git', f'--git-dir={repo}/.git']
        for version in sorted(directories(package)):
            tag = 'v' + version.name
            run(*git, f'--work-tree={version}', 'add', '--all')
            run(*git, '-c', 'user.name=case-runner', '-c', 'user.email=case-runner@git.example',
                'commit', '--quiet', '--allow-empty', '-m', tag)
            run(*git, 'tag', tag)
    protocols = case / 'git-protocols.txt'
    if protocols.exists():
        env['GIT_ALLOW_PROTOCOL'] = protocols.read_text().strip()
    key = f'url.file://{repos}/.insteadOf'
    return dict(env, GIT_CONFIG_COUNT='2', GIT_CONFIG_KEY_0=key, GIT_CONFIG_KEY_1=key,
                GIT_CONFIG_VALUE_0='https://git.example/', GIT_CONFIG_VALUE_1='file://git.example/')


def snapshot_file(case, mode='ordinary', *, host=None):
    """Return the selected file, its preserved prefix and the comparison bytes."""
    base = case / 'expected.txt'
    text = base.read_bytes()
    mac = sys.platform == 'darwin' if host is None else host.startswith('macos-')
    overrides = ['expected-macos.txt' if mac else 'expected-epoll.txt']
    if mode == 'sanitized-runtime':
        overrides.insert(0, 'expected-sanitized-runtime.txt')
    for name in overrides:
        override = case / name
        if not override.exists() and not override.is_symlink():
            continue
        if not override.is_file():
            raise ValueError(f'{override.name} must be a file')
        reason, newline, text = override.read_bytes().partition(b'\n')
        if not newline or not reason.startswith(b'# ') or not reason[2:].strip():
            raise ValueError(f'{override.name} needs a # reason')
        return override, reason + newline, text
    return base, b'', text


def snapshot(case, mode='ordinary'):
    return snapshot_file(case, mode)[2]


def default_section(case, mode='ordinary'):
    text = snapshot(case, mode)
    return re.split(rb'\n(?:test: |run: |library: |format: |doc:\n)', text, maxsplit=1)[0].rstrip(b'\n')

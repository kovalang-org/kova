"""Replay the recorded steps with their original paths in a sandbox."""

from pathlib import Path
from .reference import executable

def sandbox(work, root):
    (work / 'tmp').mkdir(exist_ok=True)
    # Keep the recorded paths instead of patching absolute #includes in C.
    return [executable('bwrap'), '--unshare-net', '--die-with-parent', '--ro-bind', '/usr', '/usr',
            '--symlink', 'usr/bin', '/bin', '--symlink', 'usr/lib', '/lib',
            '--symlink', 'usr/lib64', '/lib64', '--dev', '/dev', '--proc', '/proc',
            '--ro-bind-try', '/etc/alternatives', '/etc/alternatives',
            '--bind', work, root, '--setenv', 'TMPDIR', root / 'tmp']


def replay_steps(variant, work, steps):
    root = Path(variant['root'])
    for step in steps:
        if 'rename' in step:
            src, dst = map(Path, step['rename'])
            (work / dst).parent.mkdir(parents=True, exist_ok=True)
            yield {'rename': [str(root / src), str(root / dst)]}
        else:
            (work / step['cwd']).mkdir(parents=True, exist_ok=True)
            (work / step['output']).parent.mkdir(parents=True, exist_ok=True)
            yield dict(cwd=str(root / step['cwd']), argv=[variant['tools'][step['tool']], *step['argv']])

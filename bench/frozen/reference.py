"""Toolchain and environment for replaying the captured C build."""

from pathlib import Path
import shutil
import subprocess as sp


def executable(name):
    path = shutil.which(name)
    if path is None:
        raise ValueError(f'executable not found: {name}')
    return str(Path(path).absolute())


def command(argv, **kwargs):
    return sp.run(argv, check=True, **kwargs)


def stdout(argv, **kwargs):
    return command(argv, stdout=sp.PIPE, **kwargs).stdout.decode()


def environment(tmp):
    return dict(PATH='/usr/bin:/bin', LC_ALL='C', TZ='UTC', TMPDIR=str(tmp),
                CCACHE_DISABLE='1')


def toolchain(cc, env):
    ld = stdout([cc, '-print-prog-name=ld'], env=env).strip()
    return dict(cc_version=stdout([cc, '--version'], env=env),
                target=stdout([cc, '-dumpmachine'], env=env).strip(),
                libc=stdout(['getconf', 'GNU_LIBC_VERSION'], env=env).strip(),
                linker_version=stdout([ld, '--version'], env=env).splitlines()[0])

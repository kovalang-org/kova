"""PIE members for system links. Hosted and bundled libc are distinct targets."""
from functools import partial
import hashlib
from itertools import chain
import os
from pathlib import Path
import subprocess
import tomllib

import build_runtime as runtime

ENV = dict(PATH='/usr/bin', LC_ALL='C', SOURCE_DATE_EPOCH='0')
FLAGS = ['-O2', '-fstack-clash-protection', '-ffp-contract=off', '-fno-optimize-sibling-calls',
         '-fno-math-errno', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections', '-pthread', '-fPIE']


def key(fields):
    digest = hashlib.sha256()
    for field in fields:
        data = field.encode() if isinstance(field, str) else field
        digest.update(len(data).to_bytes(8, 'little'))
        digest.update(data)
    return digest.digest()


def std_digest(build, sources):
    # store::KeyBuilder followed by sorted, root-relative name/content pairs.
    return key(chain((b'kova store/v2', build, b'std inputs', b'1'), chain.from_iterable(sources.items())))


def jobs(root):
    sources = tomllib.loads((root / 'kova.toml').read_text())['c']['sources']
    for source in sources:
        if Path(source).is_absolute() or '..' in Path(source).parts or source.startswith(('-', '@')):
            raise ValueError(f'invalid std C source: {source}')
        module = source.split('/')[0]
        dirs = dict.fromkeys(str(Path(s).parent) for s in sources if s.startswith(module + '/'))
        dirs[module] = None
        yield [*FLAGS, *(f'-I{d}' for d in dirs), f'--include={module}_names.h', '-w', '-I.', '-c', source]


def targets():
    return [f'{runtime.host_arch()}-linux-gnu', *runtime.PINS]


def build(assets, headers):
    root = Path('lib/std')
    for triple in targets():
        dest = assets.resolve() / 'std-pie' / triple
        dest.mkdir(parents=True)
        if triple in runtime.PINS:
            cc = runtime.musl_cc(assets.resolve(), headers, triple)
            abi = 'bundled-musl'
        else:
            cc = ['clang', '--no-default-config', f'--target={triple}', *runtime.baseline(runtime.host_arch())]
            macros = subprocess.check_output([*cc, '-dM', '-E', '-include', 'features.h', '-x', 'c', '/dev/null'],
                                             env=ENV, text=True)
            defines = dict(row.split()[1:3] for row in macros.splitlines() if len(row.split()) >= 3)
            if defines.get('__GLIBC__') != '2' or int(defines['__GLIBC_MINOR__']) < 34:
                raise ValueError('hosted std objects require glibc 2.34 or later')
            abi = 'glibc-2.' + defines['__GLIBC_MINOR__']
        (dest / 'abi').write_text(abi)

        def compile_one(words):
            output = dest / (words[-1] + '.o')
            output.parent.mkdir(parents=True, exist_ok=True)
            subprocess.run([*cc, *words, '-o', output], cwd=root, env=ENV, check=True)

        runtime.parallel([partial(compile_one, words) for words in jobs(root)])


def receipts(root, dest, digest, abi, shared):
    yield abi
    objects = dest
    if shared:
        yield 'same-as-musl'
        objects = dest.with_name(dest.name.removesuffix('-gnu') + '-musl')
    for words in jobs(root):
        payload = (objects / (words[-1] + '.o')).read_bytes()
        yield key(['kova store/v2', digest, 'std PIE/v1', dest.name, abi, *words, payload]).hex()


def bind(assets, stamp):
    # Bind after C cache materialization: a new compiler can reuse the same C.
    root = Path('lib/std')
    sources = {os.fsencode(p.relative_to(root)): p.read_bytes() for p in sorted(runtime.files(root), key=os.fsencode)}
    digest = std_digest(bytes.fromhex(stamp), sources)
    for triple in targets():
        dest = assets / 'std-pie' / triple
        abi = (dest / 'abi').read_text()
        (dest / 'abi').unlink()
        # Build for both ABIs. Share a batch only when every object matches exactly.
        shared = False
        if triple.endswith('-gnu'):
            musl = dest.with_name(triple.removesuffix('-gnu') + '-musl')
            members = [words[-1] + '.o' for words in jobs(root)]
            shared = all((dest / name).read_bytes() == (musl / name).read_bytes() for name in members)
            if shared:
                for name in members:
                    (dest / name).unlink()
        with (dest / 'receipts').open('x') as out:
            for line in receipts(root, dest, digest, abi, shared):
                print(line, file=out)


def verify(assets):
    # A distribution must supply every job even though a damaged installation
    # can still build from source. Verify the final, relocated generation.
    digest = (assets / 'std.inputs').read_bytes()[32:]
    for triple in targets():
        dest = assets / 'std-pie' / triple
        lines = (dest / 'receipts').read_text().splitlines()
        shared = triple.endswith('-gnu') and lines[1:2] == ['same-as-musl']
        if not lines or lines != list(receipts(assets / 'snapshot/lib/std', dest, digest, lines[0], shared)):
            raise ValueError(f'wrong std PIE receipts: {triple}')

#!/usr/bin/env python3
"""Link against the install and an unsealed copy; diagnose damaged link inputs."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

kova, scratch = (Path(arg) for arg in sys.argv[1:])
bundle = Path('kova-runtime', f'{os.uname().machine}-linux-musl')
copy_bin = scratch / 'copy'
# copytree copies bytes, not fs-verity state. Keep the real install untouched.
shutil.copytree(kova.parent / bundle, copy_bin / bundle)
# Keep the install's source binding so a restored index is eligible again.
binding = kova.parent / 'kova-runtime/std.inputs'
copy_env = os.environ.copy()
if 'KOVA_SELFHOST_STD_SNAPSHOT' in copy_env:
    # The deliberately incomplete copy exercises a mutable sibling bundle.
    copy_env['KOVA_SELFHOST_STD_SOURCE'] = str(binding.parent / 'snapshot/lib/std')
if binding.is_file():
    shutil.copy2(binding, copy_bin / 'kova-runtime')
copy_kova = copy_bin / kova.name
shutil.copy2(kova, copy_kova)
# The target runner may instead be exercising the frozen reference.
reference = False
if digest := os.environ.get('KOVA_PROBE_ZIG_SHA256'):
    with copy_kova.open('rb') as binary:
        reference = hashlib.file_digest(binary, 'sha256').hexdigest() == digest
package = scratch / 'program'
package.mkdir()
source = package / 'program.kova'
source.write_text('fn main() u8 {\n    return 42\n}\n')
out = scratch / 'out'
out.mkdir()
product = out / package.name


def build(compiler, *flags):
    env = dict(copy_env if compiler == copy_kova else os.environ, CC='/dev/null',
               XDG_CACHE_HOME=str(scratch / 'cache'), KOVA_CACHE_MIB='5120')
    return subprocess.run([compiler, 'build', '--out-dir=.', *flags, source], cwd=out,
                          env=env, capture_output=True, timeout=30)


def closures():
    # A hit on the installed index never publishes a per-program runtime closure.
    return {p for p in (scratch / 'cache/kova/store-v1').glob('??/*')
            if p.is_file() and b'KOVARTL' in p.read_bytes()[:64]}


def compiler_id(binary):
    slot, = re.finditer(rb'Kova:compiler:v1Kova:content-id:(.{32})\1', binary.read_bytes(), re.S)
    assert slot.start() % 4096 == 0, 'misaligned compiler ID reservation'
    assert any(slot[1]), 'missing compiler ID'
    return slot[1]


def other_driver():
    # Change actual code in the compiler's C support without changing the
    # version, installed assets or result store. Never patch an installation.
    root = Path(__file__).resolve().parents[3]
    sys.path.insert(0, str(root / 'tools'))
    import cread
    from target_cases import host_target
    deps = cread.release_env(root, host_target())  # the pinned reader: an install carries none
    deps['CC'] += ' -fno-inline -fno-omit-frame-pointer'
    copy_kova.unlink()
    subprocess.run([kova, 'build', '--no-cache', f'--out-dir={copy_bin}', 'compiler/cmd/kova'],
                   cwd=root, env=cread.tool_env(os.environ | deps), check=True, timeout=120)
    assert compiler_id(copy_kova) != compiler_id(kova), 'same ID for different builds'


for flags, fault in (((), 'truncated'), (('--internal-checked-heap',), 'missing'),
                     (('--release', '--internal-checked-heap'), 'stale')):
    before = closures()
    result = build(kova, *flags)
    assert result.returncode == 0, result
    expected = product.read_bytes()
    assert closures() == before, 'installed runtime index missed'
    # Force the general archive path. Even losing just the last byte of the
    # other heap's data must rule out the entire index.
    mode = 'release' if '--release' in flags else 'dev'
    index = copy_bin / bundle / f'runtime-{mode}.idx'
    if fault == 'missing':
        index.unlink()
    elif fault == 'truncated':
        os.truncate(index, index.stat().st_size - 1)
    else:
        data = bytearray(index.read_bytes())
        data[8] ^= 1
        index.write_bytes(data)
    result = build(copy_kova, *flags)
    assert result.returncode == 0, result
    closure, = closures() - before
    assert product.read_bytes() == expected
    assert subprocess.run([product], timeout=10).returncode == 42
    # Restore a usable index. The exact closure must beat the index: the store
    # explicitly refreshes its access time on a hit, even on noatime mounts.
    shutil.copy2(kova.parent / bundle / index.name, index)
    mtime = closure.stat().st_mtime_ns
    os.utime(closure, ns=(mtime + 60_000_000_000, mtime))
    untouched = closure.stat().st_atime_ns
    if not flags and not reference:
        other_driver()
        result = build(copy_kova, *flags)
        assert result.returncode == 0, result
        assert closure.stat().st_atime_ns == untouched, 'hit a foreign runtime closure'
        assert product.read_bytes() == expected
        copy_kova.unlink()
        shutil.copy2(kova, copy_kova)
    result = build(copy_kova, *flags)
    assert result.returncode == 0, result
    assert closure.stat().st_atime_ns != untouched, 'expected an exact runtime closure hit'
    assert product.read_bytes() == expected
    product.unlink()

# InstallFile replaces an input by rename and preserves its source mtime.
# A same-size replacement from an older build cache must invalidate the index.
runtime = copy_bin / bundle / 'libkova-runtime-dev.a'
replacement = runtime.with_suffix('.tmp')
replacement.write_bytes(bytes(runtime.stat().st_size))
shutil.copystat(runtime, replacement)
shutil.copy2(kova.parent / bundle / 'runtime-dev.idx', copy_bin / bundle)
assert build(copy_kova).returncode == 0
product.unlink()
replacement.replace(runtime)
result = build(copy_kova)
assert result.returncode == 1 and b'cannot read the installed static runtime bundle' in result.stderr, result
shutil.copy2(kova.parent / bundle / runtime.name, runtime)

archive = copy_bin / bundle / 'libc.a'
with archive.open('rb') as f:
    prefix = f.read(32)
archive.unlink()
result = build(copy_kova)
assert result.returncode == 125 and b'installed static runtime bundle is missing' in result.stderr, result

written_test = scratch / 'written.test.kova'
written_test.write_text('''import std
import std::process
import std::testing

test "needs an executable on disk" (io: std::Io) {
    let file: String = try process::executable(io)
    testing::expect(file.ends_with("/tests"))
}
''')
result = subprocess.run([copy_kova, 'test', written_test], cwd=out, env=copy_env, capture_output=True, timeout=30)
assert (result.returncode, result.stdout) == (125, b''), result
assert b'native test blocked: the installed static runtime bundle is missing' in result.stderr, result


def expect_bad_archive(diagnostic):
    result = build(copy_kova)
    assert result.returncode == 1 and b'cannot read the installed static runtime bundle' in result.stderr, result
    assert diagnostic in result.stderr and not product.exists(), result


for broken, diagnostic in ((b'', b'UnsupportedObject'), (b'not an archive', b'UnsupportedObject'), (prefix, b'InvalidObject')):
    archive.write_bytes(broken)
    expect_bad_archive(diagnostic)
with archive.open('wb') as f:
    f.truncate(64 * 1024 * 1024)
expect_bad_archive(b'StreamTooLong')

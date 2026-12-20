#!/usr/bin/env python3
"""Link against the install and an unsealed copy; diagnose damaged link inputs."""
import hashlib
import os
from pathlib import Path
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
if binding.is_file():
    shutil.copy2(binding, copy_bin / 'kova-runtime')
copy_kova = copy_bin / kova.name
shutil.copy2(kova, copy_kova)
# Only the Zig reference built by the target runner has a baked-in compiler ID.
# Unidentified compilers must pass the executable-digest check.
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
    return subprocess.run([compiler, 'build', '--out-dir=.', *flags, source], cwd=out,
                          env=dict(os.environ, CC='/dev/null', XDG_CACHE_HOME=str(scratch / 'cache'),
                                   KOVA_CACHE_MIB='5120'), capture_output=True, timeout=30)


def closures():
    # A hit on the installed index never publishes a per-program runtime closure.
    return {p for p in (scratch / 'cache/kova/store-v1').glob('??/*')
            if p.is_file() and b'KOVARTL' in p.read_bytes()[:64]}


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
        # Change an ELF identification padding byte in place. Even with
        # inode, size and mtime unchanged this is a different producer.
        original = copy_kova.stat()
        copy_kova.chmod(0o700)
        with copy_kova.open('r+b') as f:
            f.seek(15)
            padding = f.read(1)
            f.seek(15)
            f.write(bytes([padding[0] ^ 1]))
        shutil.copymode(kova, copy_kova)
        os.utime(copy_kova, ns=(original.st_atime_ns, original.st_mtime_ns))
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
result = subprocess.run([copy_kova, 'test', written_test], cwd=out, capture_output=True, timeout=30)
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

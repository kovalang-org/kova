#!/usr/bin/env python3
"""Link against the install and an unsealed copy; diagnose damaged link inputs."""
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
copy_kova = copy_bin / kova.name
shutil.copy2(kova, copy_kova)
package = scratch / 'program'
package.mkdir()
source = package / 'program.kova'
source.write_text('fn main() u8 {\n    return 42\n}\n')
out = scratch / 'out'
out.mkdir()
product = out / package.name


def build(compiler, *flags):
    return subprocess.run([compiler, 'build', '--out-dir=.', *flags, source], cwd=out,
                          env=dict(os.environ, CC='/dev/null'), capture_output=True, timeout=30)


for flags in ((), ('--release',)):
    result = build(kova, *flags)
    assert result.returncode == 0, result
    expected = product.read_bytes()
    result = build(copy_kova, *flags)
    assert result.returncode == 0, result
    assert product.read_bytes() == expected
    assert subprocess.run([product], timeout=10).returncode == 42
    product.unlink()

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

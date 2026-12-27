#!/usr/bin/env python3
"""Uninstrumented Linux development build differential (ordinary GCC install)."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from executable import copy_executable  # noqa: E402


def exercise(root, compiler):
    # Mutate private copies, including the executable at the same launch path.
    exe = root / 'kova'
    copy_executable(compiler, exe)
    # Only the system's own driver is reused: a compiler cache earlier on the PATH would make every build a full one.
    env = dict(os.environ, XDG_CACHE_HOME=str(root / 'cache'), CC='cc', PATH='/usr/bin:/bin')
    runtime = Path(env.get('KOVA_SELFHOST_RUNTIME_BIN', compiler.parent)) / 'kova-runtime'
    snapshot = 'KOVA_SELFHOST_STD_SOURCE' not in env
    assert not snapshot or 'KOVA_SELFHOST_STD_SNAPSHOT' in env, "an installed std needs its launcher's snapshot settings"
    assets = root / 'kit/kova-runtime' if snapshot else root / 'kova-runtime'
    env.update(KOVA_SELFHOST_RUNTIME_BIN=str(assets.parent), KOVA_SELFHOST_STD_PREFIX=str(assets / 'std-prefix.image'))
    if snapshot:
        if os.uname().machine == 'x86_64':
            # Local inode pins do not allow linking from a saved executable.
            sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'gate'))
            import verify_switch
            import link_edits
            release = verify_switch.private_release(compiler, runtime, root / 'release')
            link_edits.smoke(root / 'edits', release)
        # Preserve the development seal's inode pins. Only the optional PIE
        # batch is unsealed and mutable in this private external install.
        assets.mkdir(parents=True)
        for item in runtime.iterdir():
            if item.name == 'std-pie':
                shutil.copytree(item, assets / item.name)
            else:
                (assets / item.name).symlink_to(item.resolve())
    else:
        shutil.copytree(runtime, assets)
        std = root / 'std'
        shutil.copytree(env['KOVA_SELFHOST_STD_SOURCE'], std)
        env['KOVA_SELFHOST_STD_SOURCE'] = str(std)
    package = root / 'demo'
    env.update(PWD=str(package), LANG='C', SHLVL='1', _='direct')
    source = package / 'src'
    (source / 'value').mkdir(parents=True)
    (package / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    main = source / 'main.kova'
    main.write_text('import demo::value\n\nfn main() u8 {\n    let unused: u8 = 4\n    return value::read()\n}\n')
    value = source / 'value/value.kova'
    value.write_text('pub fn read() u8 {\n    return 7\n}\n')
    product = package / 'kova-out/dev/demo'
    blobs = root / 'cache/kova/store-v1'

    def build(*args, cwd=package, **updates):
        p = subprocess.run([exe, 'build', *args], cwd=cwd, env=env | updates, capture_output=True)
        output = cwd / p.stdout.decode().strip() if p.returncode == 0 else product
        return p.returncode, p.stdout, p.stderr, output.read_bytes() if output.is_file() else None

    def compare(label, *args, **updates):
        got = build(*args, **updates)
        expected = build(*args, KOVA_CACHE='0', **updates)
        assert got == expected, (label, got[:3], expected[:3])
        return got

    def prime():
        time.sleep(.15)  # the installed-asset memo rejects unsettled ctimes
        product.unlink(missing_ok=True)
        expected = compare('prime')
        assert expected[0] == 0 and expected[3], expected[:3]
        # Removing the product forces a fresh receipt. Find it by its trailing
        # length, then prove the hit reads it without replacing either file.
        size = len(expected[3]).to_bytes(4, 'little')
        matches = [p for p in blobs.glob('*/*') if p.read_bytes().endswith(size)]
        assert matches, 'no receipt for the built program'
        receipt = max(matches, key=lambda p: p.stat().st_mtime_ns)
        stamp = receipt.stat().st_mtime_ns
        os.utime(receipt, ns=(1, stamp))
        before = product.stat()
        directory_stamp = product.parent.stat().st_mtime_ns
        assert build() == expected and receipt.stat().st_mtime_ns == stamp
        after = product.stat()
        assert (after.st_ino, after.st_ctime_ns) == (before.st_ino, before.st_ctime_ns)
        assert product.parent.stat().st_mtime_ns == directory_stamp
        assert receipt.stat().st_atime_ns != 1
        return receipt, expected

    if snapshot:
        (package / 'c.h').write_text('#define ARG 1\n')
        main.write_text('import c\nimport std::math\n\nfn main() u8 {\n    return u8(math::acos(f64(c::ARG)))\n}\n')
        receipt, expected = prime()
        index = assets / f'std-pie/{os.uname().machine}-linux-gnu/receipts'
        original = index.read_bytes()
        stamp = receipt.stat().st_mtime_ns
        index.write_bytes(b'invalid\n')
        time.sleep(.15)
        before = set((root / 'cache/kova').rglob('*.deps'))
        assert build()[0] == 0 and receipt.stat().st_mtime_ns == stamp
        assert set((root / 'cache/kova').rglob('*.deps')) - before, 'no source fallback'
        assert compare('PIE fallback')[0] == 0
        index.write_bytes(original)
        assert prime()[1] == expected and receipt.stat().st_mtime_ns != stamp
        return

    receipt, expected = prime()
    assert b'warning[unused-local]' in expected[2]

    # The shell changes its own bookkeeping and exports in a different order.
    before = product.stat()
    reordered = dict(reversed(env.items()))
    reordered['OLDPWD'] = str(root)
    for command in ([exe, 'build'], ['bash', '-ec', '"$@"; :', '--', exe, 'build']):
        run = subprocess.run(command, cwd=package, env=reordered, capture_output=True)
        assert (run.returncode, run.stdout, run.stderr) == expected[:3]
        assert product.stat().st_ctime_ns == before.st_ctime_ns, command

    for name, changed in [('CPATH', str(root)), ('LIBRARY_PATH', str(root)),
                          ('LANG', 'POSIX'), ('PWD', str(root))]:
        os.utime(receipt, ns=(1, receipt.stat().st_mtime_ns))
        assert build(**{name: changed}) == expected
        assert receipt.stat().st_atime_ns == 1, name

    class DuplicateName(dict):
        # subprocess serializes items() directly into execve's environment.
        def items(self):
            yield from super().items()
            yield 'CC', 'cc'

    for _ in range(2):
        before = product.stat()
        run = subprocess.run([exe, 'build'], cwd=package, env=DuplicateName(env), capture_output=True)
        assert (run.returncode, run.stdout, run.stderr) == expected[:3]
        assert product.stat().st_ctime_ns != before.st_ctime_ns, 'duplicate name reused receipt'
    assert receipt.stat().st_atime_ns == 1

    # Stall path reporting after the warning. A second publisher must still
    # be excluded, even though verification has finished.
    reader, writer = os.pipe()
    capacity = fcntl.fcntl(writer, fcntl.F_GETPIPE_SZ)
    assert os.write(writer, bytes(capacity)) == capacity
    with subprocess.Popen([exe, 'build'], cwd=package, env=env, stdout=writer, stderr=subprocess.PIPE) as hit:
        os.close(writer)
        directory = os.open(product.parent, os.O_DIRECTORY)
        try:
            assert hit.stderr.read(len(expected[2])) == expected[2]
            try:
                fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError('publication unlocked before path report')
            assert os.read(reader, capacity) == bytes(capacity)
            assert hit.wait(timeout=10) == 0 and os.read(reader, 4096) == expected[1]
        finally:
            os.close(directory)
            os.close(reader)

    def rebuilt():
        stamp = receipt.stat().st_mtime_ns
        assert build() == expected and os.access(product, os.X_OK)
        assert receipt.stat().st_mtime_ns != stamp

    product.unlink()
    rebuilt()
    # A symlink is not a published executable, even with matching bytes.
    saved = root / 'saved'
    product.rename(saved)
    product.symlink_to(saved)
    rebuilt()
    assert not product.is_symlink() and saved.read_bytes() == expected[3]
    # Same length, inode and mtime, different content.
    stamp = product.stat().st_mtime_ns
    with product.open('r+b') as image:
        image.write(bytes([expected[3][0] ^ 1]))
    os.utime(product, ns=(stamp, stamp))
    rebuilt()
    product.write_bytes(b'truncated')
    rebuilt()
    product.chmod(0o600)
    rebuilt()
    product.chmod(0o111)
    if not os.access(product, os.R_OK):
        rebuilt()
    product.unlink()
    product.mkdir()
    stamp = receipt.stat().st_mtime_ns
    assert build()[0] != 0 and receipt.stat().st_mtime_ns == stamp
    product.rmdir()
    # The rename can succeed but the command still fail reporting the path.
    with open('/dev/full', 'wb') as full:
        failed = subprocess.run([exe, 'build'], cwd=package, env=env, stdout=full, stderr=subprocess.PIPE)
    assert failed.returncode != 0 and product.read_bytes() == expected[3]
    assert receipt.stat().st_mtime_ns == stamp
    product.unlink()
    rebuilt()
    # Same relative invocation, cache and product name, different checkouts.
    other = root / 'other/demo'
    shutil.copytree(package, other, ignore=shutil.ignore_patterns('kova-out'))
    peer = other / value.relative_to(package)
    peer.write_text(value.read_text().replace('7', '9'))
    alternate = build(cwd=other, KOVA_CACHE='0')
    assert alternate[0] == 0 and alternate[3] != expected[3]
    for _ in range(2):
        with ThreadPoolExecutor(2) as pool:
            assert list(pool.map(lambda p: build(cwd=p), [package, other])) == [expected, alternate]
    receipt.write_bytes(receipt.read_bytes()[:-1])
    with ThreadPoolExecutor(2) as pool:
        assert all(result == expected for result in pool.map(lambda _: build(), range(2)))
    assert receipt.read_bytes().endswith(len(expected[3]).to_bytes(4, 'little'))
    # Same argument and whole-package catalog, different selected subtrees.
    # A private module outside the original selection was never read.
    bad = source / 'bad'
    bad.mkdir()
    (bad / 'broken.kova').write_text('bogus\n')
    pick = root / 'pick'
    pick.symlink_to(value.parent)
    assert compare('selected module', '../pick')[0] == 0
    pick.unlink()
    pick.symlink_to(bad)
    assert compare('retargeted selection', '../pick')[0] == 1
    shutil.rmtree(bad)
    manifest = package / 'kova.toml'
    valid = manifest.read_text()
    manifest.write_text(valid + 'bad = true\n')
    assert compare('manifest')[0] == 1
    manifest.write_text(valid)
    original = value.read_text()
    value.write_text(original.replace('7', '8'))
    product.unlink(missing_ok=True)
    product.mkdir()
    stamp = receipt.stat().st_mtime_ns
    assert build()[0] != 0 and receipt.stat().st_mtime_ns == stamp
    product.rmdir()
    assert compare('source')[3] != expected[3]
    value.write_text(original)
    prime()
    # Only whether a module has test files counts: with one, a build stops saying what the module leaves unused.
    helper = 'fn helper() u8 {\n    return 1\n}\n'
    value.write_text(original + '\n' + helper)
    assert b'warning[unused-function]' in compare('unused function')[2]
    tests = source / 'value/value.test.kova'
    tests.write_text('import std::testing\n\ntest "one" {\n    testing::expect(helper() == 1)\n}\n')
    assert b'unused-function' not in compare('first test file')[2]
    receipt, tested = prime()
    for text in ['test "one" {}\n', 'broken\n']:
        tests.write_text(text)
        os.utime(receipt, ns=(1, receipt.stat().st_mtime_ns))
        before = product.stat()
        assert build() == tested and tests.read_text() == text
        assert receipt.stat().st_atime_ns != 1 and product.stat().st_ctime_ns == before.st_ctime_ns
    tests.unlink()
    value.write_text(original)
    prime()
    shadow = source / 'value/shadow.kova'
    shadow.write_text(original)
    assert compare('new declaration in imported module')[0] == 1
    shadow.unlink()
    value.unlink()
    assert compare('removed file')[0] == 1
    value.write_text(original)
    receipt, _ = prime()
    os.utime(receipt, ns=(1, receipt.stat().st_mtime_ns))
    assert compare('flag', '--no-cache') == expected
    assert receipt.stat().st_atime_ns == 1
    other = {'x86_64': 'linux-arm64', 'aarch64': 'linux-x86_64'}[os.uname().machine]
    crossed = compare('target', f'--target={other}')
    assert crossed[0] == 0 and crossed[3] != expected[3], crossed[:3]
    assert receipt.stat().st_atime_ns == 1
    for label, path in [('std', next(p for p in std.rglob('*') if p.is_file())),
                        ('install', assets / 'std-prefix.image'), ('runtime', assets / (os.uname().machine + '-linux-musl/libkova-runtime-dev.a')),
                        ('producer', exe)]:
        # A metadata-only replacement must still take the slow path. The old
        # head must not even be opened, regardless of the resulting bytes.
        receipt, _ = prime()
        os.utime(receipt, ns=(1, receipt.stat().st_mtime_ns))
        if label == 'producer':
            # A new file at the same path: the old one can't be written while anything still holds its last
            # process, as a reader of that process's /proc files does for a moment after it has ended.
            changed = root / 'changed'
            copy_executable(path.read_bytes() + b'new producer', changed)
            changed.replace(path)
        else:
            path.touch()
        compare(label)
        assert receipt.stat().st_atime_ns == 1, label

    library = next(std.rglob('*.kova'))
    original = library.read_bytes()
    library.write_bytes(original + b'\n// changed install\n')
    assert b'installed std does not match' in compare('std contents')[2]
    library.write_bytes(original)

    early, late = root / 'early', root / 'late'
    early.mkdir()
    late.mkdir()
    env['CPATH'] = f'{early}:{late}'
    (package / 'c.h').write_text('#include <width.h>\n')
    main.write_text('import c\n\nfn main() u8 {\n    return c::WIDTH\n}\n')
    header = late / 'width.h'
    header.write_text('#define WIDTH 3\n')
    _, old = prime()
    header.write_text('#define WIDTH 4\n')
    assert compare('header')[3] != old[3]
    _, old = prime()
    (early / 'width.h').write_text('#define WIDTH 5\n')
    assert compare('earlier include candidate')[3] != old[3]
    assert compare('environment', CPATH=str(late)) == old
    manifest.write_text(valid + '\n[c]\nsources = ["answer.c"]\n')
    (package / 'c.h').write_text('unsigned char answer(void);\n')
    main.write_text('import c\n\n#c(never_blocks)\nfn main() u8 {\n    return c::answer()\n}\n')
    c = package / 'answer.c'
    c.write_text('unsigned char answer(void) { return 11; }\n')
    _, old = prime()
    c.write_text('unsigned char answer(void) { return 12; }\n')
    assert compare('C source')[3] != old[3]
    # GCC can resolve helpers relative to its invocation path or in a
    # different working directory. Neither search is a known toolchain.
    alias = root / 'cc'
    alias.symlink_to('/usr/bin/gcc')
    for options in [dict(CC=str(alias)), dict(PATH=':' + env['PATH'])]:
        for _ in range(2):
            before = product.stat()
            assert build(**options)[0] == 0
            assert product.stat().st_ctime_ns != before.st_ctime_ns, options
    # The linker probes the shared library before accepting the archive.
    env['LIBRARY_PATH'] = str(late)
    manifest.write_text(valid + '\n[c]\nsources = ["answer.c"]\nlibs = ["probe"]\n')
    subprocess.run(['ar', 'rcs', late / 'libprobe.a'], check=True)
    receipt, _ = prime()
    shared = late / 'libprobe.so'
    assert os.fsencode(shared) in receipt.read_bytes()
    shared.write_bytes(b'not a library')
    assert compare('earlier link candidate')[0] != 0
    shared.unlink()
    c.unlink()
    assert compare('missing C source')[0] == 1


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        exercise(Path(tmp), Path(sys.argv[1]).resolve())
    std = 'live' if 'KOVA_SELFHOST_STD_SOURCE' in os.environ else 'installed'
    print(f'program pairs: {std} std passed')

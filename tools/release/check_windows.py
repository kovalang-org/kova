"""Exercise install.ps1 against the actual zip on a Windows runner, restoring the user's Path afterwards.

    python tools/release/check_windows.py --target=windows-arm64 DIR COMMIT

DIR has the zip and its SHA256SUMS. Only run on a disposable machine: the test changes the user's Path.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from functools import partial
import hashlib
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import winreg
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import llvm_mingw  # noqa: E402
import pinned  # noqa: E402
from windows_target import TARGETS, native  # noqa: E402

WAIT = '''import std
import std::fs
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("ready\\n", io)
    var input = fs::FileReader.stdin(io)
    let text: String = try input->read_all(32, io)
    try stdout::print(text, io)
}
'''


def x64_shell(tmp):
    shell = Path(shutil.which('pwsh.exe'))
    x64 = TARGETS['windows-x86_64']
    try:
        x64.check_compiler(shell)
    except ValueError:
        archive = pinned.fetch('https://github.com/PowerShell/PowerShell/releases/download/v7.7.1/PowerShell-7.7.1-win-x64.zip',
                               '8f4c3878c8da9a5a599c23294fd585ab3c4269a4ec140cf18b7904cdca132a48', tmp / 'shell.zip')
        folder = tmp / 'x64'
        folder.mkdir()
        subprocess.run(['tar', '-xf', archive, '-C', folder], check=True)
        shell = folder / 'pwsh.exe'
        x64.check_compiler(shell)
    return shell


def programs(kova, target, tmp):
    for other in TARGETS.values():
        subprocess.run([kova, 'build', f'--target={other.name}', f'--out-dir={other.name}', 'hello'], cwd=tmp, check=True)
        other.check_compiler(tmp / other.name / 'hello.exe')
    driver = llvm_mingw.programs() / f'{target.mingw}-clang.exe'
    env = dict(os.environ, CC=str(driver))
    shutil.copytree(ROOT / 'tools/windows_program', tmp / 'route')
    subprocess.run([kova, 'build', '--out-dir=bin', 'route'], cwd=tmp, env=env, check=True)
    target.check_compiler(tmp / 'bin/route.exe')
    if b'length 7.5, of which C counted 7.5' not in subprocess.check_output([tmp / 'bin/route.exe']):
        raise ValueError('wrong result from C')
    shutil.copytree(ROOT / 'tests/cases/c-abi/c_callbacks', tmp / 'callbacks')
    subprocess.run([kova, 'build', '--out-dir=dll', 'callbacks'], cwd=tmp, env=env, check=True)
    dll = tmp / 'dll'
    target.check_compiler(dll / 'cbs.dll')
    subprocess.run([driver, '-I.', '-I', ROOT / 'tools/gate', tmp / 'callbacks/host.c', 'cbs.lib', '-o', 'host.exe'],
                   cwd=dll, check=True)
    target.check_compiler(dll / 'host.exe')
    if b'sorted: 1 2 3 4' not in subprocess.check_output([dll / 'host.exe'], cwd=dll):
        raise ValueError('wrong result from the DLL')


def check(shell, release, commit, url, key, tmp, target):
    print(shell, flush=True)
    root = tmp / 'Kova for 李'
    mirror = tmp / 'downloads'
    mirror.mkdir()
    archive = mirror / f'kova-{target.name}.zip'
    shutil.copy(release / archive.name, archive)
    # Two different distributions of the same version: even a rebuild must leave a running command alone.
    with zipfile.ZipFile(archive, 'a') as z:
        z.comment = b'first build'
    sums = mirror / 'SHA256SUMS'
    sums.write_text(f'{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n')
    initial = '' if shell == 'pwsh.exe' else '%USERPROFILE%\\bin;' * 320
    key_type = winreg.REG_EXPAND_SZ
    winreg.SetValueEx(key, 'Path', 0, key_type, initial)
    env = dict(os.environ, KOVA_INSTALL=str(root), KOVA_DOWNLOAD_URL=str(mirror))

    def install(command='& $env:SCRIPT', error=None, *, exe=shell, **change):
        after = f"if ((kova version) -notlike '*{commit[:12]}*') {{ throw 'wrong version on Path' }}"
        run = subprocess.run([exe, '-NoProfile', '-NonInteractive', '-Command',
                              f"$ErrorActionPreference='Stop'; {command}; {after}"], cwd=tmp,
                             env=dict(env, SCRIPT=str(ROOT / 'install.ps1'), **change),
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
        if error is None and run.returncode or error and (not run.returncode or error not in run.stdout):
            raise ValueError(run.stdout.decode(errors='replace'))
        value, kind = winreg.QueryValueEx(key, 'Path')
        if b'Could not notify Explorer' in run.stdout:
            raise ValueError(run.stdout.decode(errors='replace'))
        folder, separator, rest = value.partition(';')
        if bool(separator) != bool(initial) or rest != initial or kind != key_type or not Path(folder).parent.samefile(root / 'versions'):
            raise ValueError(f'wrong Path after install: {folder!r}, {root!r}, {kind=}, {len(rest)=}, {rest[:64]!r}')
        return Path(folder)

    mark = b'[ZoneTransfer]\r\nZoneId=3\r\n'
    Path(f'{archive}:Zone.Identifier').write_bytes(mark)
    command = f'irm {url}/install.ps1 | iex'
    first = install(command)
    target.check_compiler(first / 'kova.exe')
    if (first / 'kova.exe:Zone.Identifier').read_bytes() != mark:
        raise ValueError('lost Mark of the Web')
    if install(error=b'Expected Kova', KOVA_VERSION='v999.0.0') != first:
        raise ValueError('wrong version changed Path')
    with archive.open('r+b') as file:
        file.truncate(1000)
    if install(error=b'SHA-256') != first:
        raise ValueError('a truncated download changed Path')
    install(error=b'path too long', KOVA_INSTALL=str(root / ('a' * 150)))
    install(error=b'Could not download', KOVA_DOWNLOAD_URL='https://127.0.0.1:1')
    for path, attributes in [('other/file', 0), ('/absolute', 0), ('C:/absolute', 0),
                             (f'{archive.stem}/../escape', 0), (f'{archive.stem}/link', 0o120777 << 16)]:
        with zipfile.ZipFile(archive, 'w') as z:
            entry = zipfile.ZipInfo(path)
            entry.external_attr = attributes
            z.writestr(entry, 'destination')
        sums.write_text(f'{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n')
        if install(error=b'Unexpected zip entry') != first:
            raise ValueError('unexpected zip changed Path')
    shutil.copy(release / archive.name, archive)
    shutil.copy(release / sums.name, sums)
    # Keep the installer out of its critical section and kill it while staging. The next run must work.
    before = winreg.QueryValueEx(key, 'Path')
    with (first.parent / '.install.lock').open('rb'), subprocess.Popen(
            [shell, '-NoProfile', '-File', ROOT / 'install.ps1'], cwd=tmp, env=env) as interrupted:
        try:
            deadline = time.monotonic() + 60
            while not any(first.parent.glob('*/kova-windows-*/kova.exe')):
                if interrupted.poll() is not None or time.monotonic() >= deadline:
                    raise ValueError('no staged executable')
                time.sleep(0.05)
        finally:
            interrupted.kill()
    if winreg.QueryValueEx(key, 'Path') != before:
        raise ValueError('interrupted install changed Path')
    (tmp / 'wait.kova').write_text(WAIT)
    with subprocess.Popen([first / 'kova.exe', 'run', 'wait.kova'], cwd=tmp, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as running:
        if running.stdout.readline().strip() != b'ready':
            raise ValueError('kova run failed to start')
        with ThreadPoolExecutor(2) as pool:
            a, b = pool.submit(install, command, KOVA_DOWNLOAD_URL=str(release)), pool.submit(install)
            new = a.result()
            if new != b.result() or new == first:
                raise ValueError('simultaneous installs did not select one new version')
        output, _ = running.communicate(b'done', timeout=30)
        if running.returncode or output != b'done':
            raise ValueError('the running command lost its input or failed')
    target.check_compiler(new / 'kova.exe')
    subprocess.run([first / 'kova.exe', 'verify'], check=True)
    shutil.copytree(ROOT / 'tests/cases/programs/hello', tmp / 'hello')
    subprocess.run([new / 'kova.exe', 'test', 'hello'], cwd=tmp, check=True)
    subprocess.run([new / 'kova.exe', 'build', '--release', 'hello'], cwd=tmp, check=True)
    hello = tmp / 'hello/kova-out/release/hello.exe'
    target.check_compiler(hello)
    if subprocess.check_output([hello]).strip() != b'hello, world':
        raise ValueError('wrong release program output')
    programs(new / 'kova.exe', target, tmp)
    if shell == 'powershell.exe':
        x86 = Path(os.environ['SystemRoot']) / 'SysWOW64/WindowsPowerShell/v1.0/powershell.exe'
        print('Reinstall from 32-bit Windows PowerShell', flush=True)
        if install(command, exe=x86) != new:
            raise ValueError('32-bit PowerShell selected another version')
    elif target.name == 'windows-arm64':
        print('Reinstall arm64 Kova from x86-64 PowerShell', flush=True)
        if install(exe=x64_shell(tmp)) != new:
            raise ValueError('x86-64 PowerShell selected another version')
    for platform, name, magic in [('linux-x86_64', 'hello', b'\x7fELF'), ('linux-arm64', 'hello', b'\x7fELF'),
                                ('macos-arm64', 'hello', b'\xcf\xfa\xed\xfe'), ('browser-wasm', 'app.wasm', b'\0asm')]:
        subprocess.run([new / 'kova.exe', 'build', f'--target={platform}', f'--out-dir={platform}', 'hello'], cwd=tmp, check=True)
        if not (tmp / platform / name).read_bytes().startswith(magic):
            raise ValueError(f'wrong output for {platform}')
    before = winreg.QueryValueEx(key, 'Path')
    if install() != new or winreg.QueryValueEx(key, 'Path') != before:
        raise ValueError('reinstall changed the version or user Path')
    # Uninstall as documented: remove the one entry and delete the directory.
    winreg.SetValueEx(key, 'Path', 0, key_type, winreg.QueryValueEx(key, 'Path')[0].partition(';')[2])
    shutil.rmtree(root)
    if winreg.QueryValueEx(key, 'Path') != (initial, key_type):
        raise ValueError('uninstall lost other entries')


def main(release, commit, target):
    with tempfile.TemporaryDirectory() as web:
        shutil.copy(ROOT / 'install.ps1', web)
        server = ThreadingHTTPServer(('127.0.0.1', 0), partial(SimpleHTTPRequestHandler, directory=web))
        with server, winreg.CreateKey(winreg.HKEY_CURRENT_USER, 'Environment') as key:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                saved = winreg.QueryValueEx(key, 'Path')
            except FileNotFoundError:
                saved = None
            try:
                for shell in ('powershell.exe', 'pwsh.exe'):
                    with tempfile.TemporaryDirectory() as tmp:
                        check(shell, release, commit, f'http://127.0.0.1:{server.server_port}', key, Path(tmp), target)
            finally:
                if saved is None:
                    winreg.DeleteValue(key, 'Path')
                else:
                    winreg.SetValueEx(key, 'Path', 0, saved[1], saved[0])
                server.shutdown()


if __name__ == '__main__':
    host = native()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', choices=TARGETS, default=host.name)
    parser.add_argument('release', type=Path)
    parser.add_argument('commit')
    args = parser.parse_args()
    if args.target != host.name:
        parser.error(f'expected Python for {args.target}, got {host.name}')
    main(args.release.resolve(), args.commit, host)

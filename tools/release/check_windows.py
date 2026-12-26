"""Exercise install.ps1 against the actual zip on a Windows runner, restoring the user's Path afterwards.

    python tools/release/check_windows.py DIR COMMIT

DIR has the zip and its SHA256SUMS. Only run on a disposable machine: the test changes the user's Path.
"""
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


def check(shell, release, commit, url, key, tmp):
    print(shell, flush=True)
    root = tmp / 'Kova for 李'
    mirror = tmp / 'downloads'
    shutil.copytree(release, mirror)
    archive, = mirror.glob('kova-windows-*.zip')
    # Two different distributions of the same version: even a rebuild must leave a running command alone.
    with zipfile.ZipFile(archive, 'a') as z:
        z.comment = b'first build'
    sums = mirror / 'SHA256SUMS'
    sums.write_text(f'{hashlib.sha256(archive.read_bytes()).hexdigest()}  {archive.name}\n')
    initial = '' if shell == 'pwsh.exe' else '%USERPROFILE%\\bin;' * 320
    key_type = winreg.REG_EXPAND_SZ
    winreg.SetValueEx(key, 'Path', 0, key_type, initial)
    env = dict(os.environ, KOVA_INSTALL=str(root), KOVA_DOWNLOAD_URL=str(mirror))

    def install(command='& $env:SCRIPT', error=None, **change):
        after = f"if ((kova version) -notlike '*{commit[:12]}*') {{ throw 'wrong version on Path' }}"
        run = subprocess.run([shell, '-NoProfile', '-NonInteractive', '-Command',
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
    first = install(f'irm {url}/install.ps1 | iex')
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
            a, b = pool.submit(install), pool.submit(install)
            new = a.result()
            if new != b.result() or new == first:
                raise ValueError('simultaneous installs did not select one new version')
        output, _ = running.communicate(b'done', timeout=30)
        if running.returncode or output != b'done':
            raise ValueError('the running command lost its input or failed')
    subprocess.run([first / 'kova.exe', 'verify'], check=True)
    shutil.copytree(ROOT / 'tests/cases/programs/hello', tmp / 'hello')
    subprocess.run([new / 'kova.exe', 'test', 'hello'], cwd=tmp, check=True)
    subprocess.run([new / 'kova.exe', 'build', '--release', 'hello'], cwd=tmp, check=True)
    if subprocess.check_output([tmp / 'hello/kova-out/release/hello.exe']).strip() != b'hello, world':
        raise ValueError('wrong release program output')
    for target, name, magic in [('linux-x86_64', 'hello', b'\x7fELF'), ('linux-arm64', 'hello', b'\x7fELF'),
                                ('macos-arm64', 'hello', b'\xcf\xfa\xed\xfe'), ('browser-wasm', 'app.wasm', b'\0asm')]:
        subprocess.run([new / 'kova.exe', 'build', f'--target={target}', f'--out-dir={target}', 'hello'], cwd=tmp, check=True)
        if not (tmp / target / name).read_bytes().startswith(magic):
            raise ValueError(f'wrong output for {target}')
    before = winreg.QueryValueEx(key, 'Path')
    if install() != new or winreg.QueryValueEx(key, 'Path') != before:
        raise ValueError('reinstall changed the version or user Path')
    # Uninstall as documented: remove the one entry and delete the directory.
    winreg.SetValueEx(key, 'Path', 0, key_type, winreg.QueryValueEx(key, 'Path')[0].partition(';')[2])
    shutil.rmtree(root)
    if winreg.QueryValueEx(key, 'Path') != (initial, key_type):
        raise ValueError('uninstall lost other entries')


def main(release, commit):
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
                        check(shell, release, commit, f'http://127.0.0.1:{server.server_port}', key, Path(tmp))
            finally:
                if saved is None:
                    winreg.DeleteValue(key, 'Path')
                else:
                    winreg.SetValueEx(key, 'Path', 0, saved[1], saved[0])
                server.shutdown()


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), sys.argv[2])

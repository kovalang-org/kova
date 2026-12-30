"""Build and install a NativeActivity using the public Android library and its generated header."""

import os
from pathlib import Path
import platform
import subprocess
import time
import zipfile

import build_android

SOURCE = Path(__file__).resolve().with_name('android_app')
PACKAGE = 'org.kovalang.devicecheck'


def run(kova, target, triple, tools, scratch):
    default = 'Library/Android/sdk' if platform.system() == 'Darwin' else 'Android/Sdk'
    sdk = Path(os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT') or Path.home() / default)
    build = max((sdk / 'build-tools').glob('[0-9]*'), key=lambda p: p.name)
    platform_jar = max((sdk / 'platforms').glob('android-*/android.jar'), key=lambda p: p.parent.name)
    lib = scratch / 'library'
    abi = build_android.TARGETS[triple]
    apk = scratch / 'check.apk'
    key = scratch / 'test.jks'

    def call(*args):
        subprocess.run(args, check=True, cwd=scratch, timeout=90)

    call(kova, 'build', '--release', f'--target={target}', f'--out-dir={lib}', SOURCE)
    call(*build_android.compiler(tools, triple), '-shared', *build_android.LINK, SOURCE / 'activity.c',
         '-I', lib, lib / 'libdevice.a', '-lm', '-o', 'libactivity.so')
    call(build / 'aapt2', 'link', '-I', platform_jar, '--manifest', SOURCE / 'AndroidManifest.xml', '-o', apk)
    with zipfile.ZipFile(apk, 'a', compression=zipfile.ZIP_DEFLATED) as archive:
        archive.write(scratch / 'libactivity.so', f'lib/{abi}/libactivity.so')
    call('keytool', '-genkeypair', '-keystore', key, '-storepass', 'android', '-alias', 'test',
         '-keyalg', 'RSA', '-dname', 'CN=Android Test')
    call(build / 'apksigner', 'sign', '--ks', key, '--ks-pass', 'pass:android', apk)
    call('adb', 'install', apk)
    try:
        call('adb', 'shell', 'am', 'start', '-n', f'{PACKAGE}/android.app.NativeActivity')
        # Only the app can write this file. The panic follows the successful checks, not just activity creation.
        for _ in range(40):
            result = subprocess.run(['adb', 'shell', 'run-as', PACKAGE, 'cat', 'files/result'], capture_output=True,
                                    text=True, timeout=10)
            if not result.returncode and 'panic:' in result.stdout:
                break
            time.sleep(.5)
        print(result.stdout, result.stderr, flush=True)
        if result.returncode or 'panic: device checks passed' not in result.stdout:
            raise SystemExit('installed app did not reach the expected panic')
    finally:
        call('adb', 'uninstall', PACKAGE)
    print(f'{target} installed app: file, task, child, loopback and panic passed', flush=True)

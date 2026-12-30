"""Run the Swift activity probe on a physical iPhone without a debugger."""

import json
import re
import secrets
import subprocess


CONNECT = ('Connect and unlock one iPhone, trust this Mac, enable Settings → Privacy & Security → '
           'Developer Mode and finish pairing in Xcode → Window → Devices and Simulators.')


def phone(devices):
    phones = []
    for device in devices:
        hardware = device.get('properties', {}).get('hardware') or device['hardwareProperties']
        if hardware.get('deviceType') == 'iPhone' and hardware.get('reality') == 'physical':
            phones.append((hardware['udid'], device.get('deviceProperties', {})))
    if not phones:
        raise SystemExit('No available iPhone. ' + CONNECT)
    if len(phones) != 1:
        raise SystemExit('More than one iPhone available. Disconnect the others (including wireless pairing).')
    udid, props = phones[0]
    if props.get('developerModeStatus') == 'disabled':
        raise SystemExit('Enable Settings → Privacy & Security → Developer Mode, restart and confirm.')
    return udid


def ctl(*args, hint=CONNECT):
    command = ['xcrun', 'devicectl', *args]
    if not subprocess.run(command).returncode:
        return
    if args[:3] == ('device', 'process', 'launch'):
        input('Unlock the phone. If prompted, trust the developer in Settings → General → '
              'VPN & Device Management. Press Return to retry launch. ')
        if not subprocess.run(command).returncode:
            return
    raise SystemExit(f'devicectl {" ".join(args[:3])} failed. {hint}')


def build(work, config, team, device, bundle):
    return ['xcodebuild', '-quiet', '-scheme', 'Guest', '-configuration', config, '-sdk', 'iphoneos',
            '-destination', f'platform=iOS,id={device}', '-allowProvisioningUpdates',
            '-allowProvisioningDeviceRegistration', 'CODE_SIGN_STYLE=Automatic', f'DEVELOPMENT_TEAM={team}',
            f'PRODUCT_BUNDLE_IDENTIFIER={bundle}', f'CONFIGURATION_BUILD_DIR={work / "products"}']


def check(mode, docs, token):
    def read(name):
        path = docs / name
        return path.read_text() if path.is_file() else ''

    state = read('state')
    resumed = state == 'Resumed ' + token
    passed = resumed and bool(re.search(r'(?m)^panic: device checks passed at src/activity\.kova:\d+:\d+$', read('panic')))
    checks = {'HTTPS 200 with body': resumed, 'task file': resumed and read('ready') == 'from a task',
              'background and return': resumed, 'loopback and cancelled read': passed, 'expected panic': passed}
    for name, ok in checks.items():
        print(mode, 'PASS' if ok else 'FAIL', name)
    if not all(checks.values()):
        raise SystemExit(f'{mode}: incomplete checks; state: {state!r}, panic: {read("panic")[:300]!r}')


def run(kova, scratch, team, project):
    if not re.fullmatch('[A-Z0-9]{10}', team or ''):
        raise SystemExit('Sign in to Xcode → Settings → Accounts and supply --team ABCDE12345 '
                         '(your 10-character Team ID from Apple Developer → Membership details).')
    listing = scratch / 'devices.json'
    ctl('list', 'devices', '--quiet', '--filter', 'State IN {"available", "connected"}', '--json-output', listing)
    device = phone(json.loads(listing.read_text())['result']['devices'])
    for mode in ('dev', 'release'):
        work = scratch / mode
        bundle = f'org.kovalang.devicecheck.{team.lower()}.{mode}'
        print(f'Building {mode} for iPhone…', flush=True)
        config = project(kova, work, mode)
        if subprocess.run(build(work, config, team, device, bundle), cwd=work).returncode:
            raise SystemExit('Build failed. For signing errors check the Team ID, Xcode account, agreements and '
                             'permission to register this device and app. ' + CONNECT)
        target = ['--device', device]
        ctl('device', 'install', 'app', *target, work / 'products/Guest.app')
        try:
            token = secrets.token_hex(12)
            ctl('device', 'process', 'launch', *target, '--environment-variables', json.dumps({'PROBE_RUN': token}),
                bundle)
            delay = '10 seconds' if mode == 'dev' else 'one minute'
            input(f'{mode}: When Guest says “HTTPS passed”, open Settings for {delay}, then switch back. '
                  'The app should crash. Do not reopen it. Press Return here after it closes or if it fails. ')
            docs = work / 'results'
            docs.mkdir()
            for name in ('state', 'ready', 'panic'):
                ctl('device', 'copy', 'from', *target, '--domain-type', 'appDataContainer', '--domain-identifier',
                    bundle, '--source', 'Documents/' + name, '--destination', docs / name,
                    hint=f'Keep the phone unlocked. Missing {name}: the app may not have completed its checks.')
            check(mode, docs, token)
        finally:
            ctl('device', 'uninstall', 'app', *target, bundle, hint=f'Remove Guest ({bundle}) manually.')

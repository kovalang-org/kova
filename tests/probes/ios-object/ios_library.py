"""Build Swift and C apps against two static frameworks. Needs both iOS SDKs and a simulator runtime."""
from contextlib import ExitStack
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time

from ios_object import SLICES, output
import ios_names
import ios_https
from runtime_conformance import simulator

HERE = Path(__file__).resolve().parent


def project(work, swift, embed, config, *, activity=False):
    modules = ('probe',) if activity else ('first', 'second')
    if activity:
        shutil.copy(HERE / 'activity.swift', work / 'main.swift')
    else:
        (work / 'main.swift').write_text('''import Kova_first
import Kova_second
if CommandLine.arguments.contains("panic") { _ = first_panic(43) }
precondition(first_number() == 18)
precondition(second_number() == 18)
print("Swift imports passed")
''')
        shutil.copy(HERE / 'host.c', work)
    folder = work / 'Guest.xcodeproj'
    folder.mkdir()
    settings = dict(ALWAYS_SEARCH_USER_PATHS='NO', PRODUCT_NAME='Guest', PRODUCT_BUNDLE_IDENTIFIER='org.kova.Guest', GENERATE_INFOPLIST_FILE='YES',
                    CLANG_ENABLE_MODULES='YES', SWIFT_VERSION='5.0', IPHONEOS_DEPLOYMENT_TARGET='17.4')
    if activity:
        settings.update(SDKROOT='iphoneos', SUPPORTED_PLATFORMS='iphoneos iphonesimulator',
                        INFOPLIST_KEY_UIApplicationSceneManifest_Generation='YES')
    objects = {}

    def add(isa, **fields):
        key = f'{len(objects)+1:024X}'
        objects[key] = dict(isa=isa, **fields)
        return key

    def configurations(values):
        entry = add('XCBuildConfiguration', name=config, buildSettings=values)
        return add('XCConfigurationList', buildConfigurations=[entry], defaultConfigurationName=config)

    refs = []

    def phase(kind, files):
        built = []
        for path, filetype in files:
            ref = add('PBXFileReference', path=path, lastKnownFileType=filetype, sourceTree='<group>')
            refs.append(ref)
            built.append(add('PBXBuildFile', fileRef=ref))
        return add(kind, files=built, buildActionMask='2147483647', runOnlyForDeploymentPostprocessing='0')

    source = ('main.swift', 'sourcecode.swift') if swift else ('host.c', 'sourcecode.c.c')
    phases = [phase('PBXSourcesBuildPhase', [source]),
              phase('PBXFrameworksBuildPhase', [('Kova_'+n+'.xcframework', 'wrapper.xcframework') for n in modules])]
    if embed:
        files = [add('PBXBuildFile', fileRef=ref, settings=dict(ATTRIBUTES=['CodeSignOnCopy', 'RemoveHeadersOnCopy']))
                 for ref in refs[1:]]
        phases.append(add('PBXCopyFilesBuildPhase', name='Embed Frameworks', files=files, dstPath='', dstSubfolderSpec='10',
                          buildActionMask='2147483647', runOnlyForDeploymentPostprocessing='0'))
    product = add('PBXFileReference', path='Guest.app', explicitFileType='wrapper.application', sourceTree='BUILT_PRODUCTS_DIR')
    target = add('PBXNativeTarget', name='Guest', buildPhases=phases, productReference=product,
                 productType='com.apple.product-type.application', buildConfigurationList=configurations(settings))
    group = add('PBXGroup', children=refs+[product], sourceTree='<group>')
    root = add('PBXProject', targets=[target], mainGroup=group, buildConfigurationList=configurations({}),
               compatibilityVersion='Xcode 14.0')
    (folder / 'project.pbxproj').write_bytes(plistlib.dumps(dict(archiveVersion='1', objectVersion='56', objects=objects,
                                                               rootObject=root)))


def incremental(command, pkg, mode):
    # Observe the actual SDK compiler and archiver, including builds where neither should run.
    tools = pkg.parent / 'tools'
    tools.mkdir()
    log = tools / 'log'
    sdk = '/usr/bin/xcrun'
    for name in ('clang', 'libtool'):
        real = output(sdk, '--sdk', 'iphoneos', '--find', name).strip()
        tool = tools / name
        tool.write_text(f'''#!/bin/sh
echo "{name} $*" >> "{log}"
if [ "{name}" = libtool ] && [ -f "{tools}/mismatch" ]; then
    case "$4" in */simulator/*) echo '// different' >> "$(dirname "$4")/../../device/Kova_first.framework/Headers/Kova_first.h";; esac
fi
exec "{real}" "$@"
''')
        tool.chmod(0o755)
    query = tools / 'xcrun'
    query.write_text(f'''#!/bin/sh
case "$*" in
    "--sdk iphonesimulator --find ld") if [ -f "{tools}/missing" ]; then exit 1; fi;;
    *"--find clang"|*"--find libtool") echo "{tools}/$4"; exit 0;;
esac
exec {sdk} "$@"
''')
    query.chmod(0o755)
    env = dict(os.environ, PATH=str(tools)+os.pathsep+os.environ['PATH'], KOVA_INTERNAL_REUSE_REPORT='1',
               XDG_CACHE_HOME=str(tools / 'cache'))
    bundle = pkg / 'kova-out/ios-arm64' / mode / 'Kova_first.xcframework'
    sim = pkg / 'src/sim.h'
    source = pkg / 'src/lib.kova'
    clean = source.read_text()

    def check(slices):
        log.write_text('')
        run = subprocess.run(command, cwd=pkg, env=env, capture_output=True, text=True)
        assert run.returncode == 0, run
        calls = log.read_text().splitlines()
        compiles = [line for line in calls if ' -c src/number.c' in line and ' -###' not in line]
        assert len(compiles) == run.stderr.count('bodies checked') == len(slices), (compiles, run)
        assert sum(line.startswith('libtool ') for line in calls) == len(slices), calls
        for label, _, triple, _ in SLICES:
            assert any('--target='+triple+' ' in line for line in compiles) == (label in slices), calls
            assert (f'reuse: iOS {label} library' in run.stderr) == (label not in slices), run
        assert source.read_text() == clean
        print(mode, 'bodies and C:', ', '.join(slices) or 'none')

    sim.write_text('#define NUMBER 7\n')
    check(['device', 'simulator'])
    device = bundle / 'ios-arm64/Kova_first.framework/Kova_first'
    simulator = bundle / 'ios-arm64-simulator/Kova_first.framework/Kova_first'
    before = device.read_bytes(), simulator.read_bytes()
    sim.write_text('#define NUMBER 9\n')
    check(['simulator'])
    assert device.read_bytes() == before[0] and simulator.read_bytes() != before[1]
    stamp = bundle.stat().st_ino
    check([])
    assert bundle.stat().st_ino == stamp
    # The receipt must not hide a damaged output.
    device.write_bytes(b'bad')
    check([])
    assert device.read_bytes() == before[0]
    stale = device.parent / 'Headers/stale.h'
    stale.write_text('#error stale')
    check([])
    assert not stale.exists()
    stamp = bundle.stat().st_ino
    for marker, message in [('missing', "couldn't find `ld`"), ('mismatch', 'different C headers')]:
        original = clean.replace('return data[1999]', 'return   data[1999]') if mode == 'dev' else clean
        source.write_text(original)
        (tools / marker).touch()
        bad = subprocess.run([*command, '--no-cache'], cwd=pkg, env=env, capture_output=True, text=True)
        (tools / marker).unlink()
        assert bad.returncode == 1 and message in bad.stderr, bad
        assert source.read_text() == original
        source.write_text(clean)
        assert bundle.stat().st_ino == stamp
    print(mode, 'missing simulator linker and mismatched headers refused; previous bundle intact')


def library(kova, work, name, mode):
    pkg = work / name
    (pkg / 'src').mkdir(parents=True)
    (pkg / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n[c]\nsources = ["src/number.c"]\nlibs = ["z"]\n')
    (pkg / 'src/lib.kova').write_text((HERE / 'guest.kova').read_text().replace('guest_', name+'_'))
    (pkg / 'c.h').write_text('''#include <TargetConditionals.h>
#if TARGET_OS_SIMULATOR
#include "src/sim.h"
#else
#define NUMBER 2
#endif
int number(void);
''')
    (pkg / 'src/number.c').write_text('#include "c.h"\n#include <zlib.h>\nint number(void) { return zlibVersion() ? NUMBER : 0; }\n')
    (pkg / 'src/sim.h').write_text('#define NUMBER 9\n')
    command = [kova, 'build', '--target=ios-arm64'] + (['--release'] if mode == 'release' else [])
    if name == 'first':
        incremental(command, pkg, mode)
    else:
        source = pkg / 'src/lib.kova'
        clean = source.read_text()
        if mode == 'dev':
            source.write_text(clean.replace('return data[1999]', 'return   data[1999]').replace('number: i32 =', 'number ='))
        run = subprocess.run(command, cwd=pkg, text=True, capture_output=True)
        assert run.returncode == 0 and source.read_text() == clean, run
        assert run.stderr.count('typed  src/lib.kova:') == int(mode == 'dev'), run
    module = 'Kova_'+name
    bundle = work / (module+'.xcframework')
    shutil.copytree(pkg / 'kova-out/ios-arm64' / mode / bundle.name, bundle)
    headers = []
    for label, sdk, triple, _ in SLICES:
        part = bundle / ('ios-arm64' if label == 'device' else 'ios-arm64-simulator')
        part /= module+'.framework'
        header = (part / 'Headers' / (module+'.h')).read_text()
        assert '-framework Security -framework CoreFoundation -lz' in header and 'C617.1' in header
        headers.append(header)
        links = (part / 'Modules/module.modulemap').read_text()
        assert all('link '+x in links for x in ('framework "Security"', 'framework "CoreFoundation"', '"z"'))
        archive = part / module
        names = ios_names.undefined(sdk, archive)
        assert names - ios_names.public_names(sdk, triple) == {'_zlibVersion'}, names
        exports = [s for s in output('xcrun', 'nm', '-gUj', archive).split() if not s.endswith(':')]
        assert sorted(exports) == sorted('_'+name+'_'+n for n in ('low','number','work','nested','panic')), exports
        version = output('xcrun', '--sdk', sdk, '--show-sdk-version').strip()
        info = output('xcrun', 'otool', '-l', archive)
        fields = re.findall(r'platform\s+(\d+)\s+minos\s+(\S+)\s+sdk\s+(\S+)', info)
        assert fields == [('2' if label == 'device' else '7', '17.4', version)], fields
        print(name, sdk, fields, len(names), 'public imports, exports only')
        if name == 'first':
            flags = header.split('Without modules also link ')[1].splitlines()[0].split()
            output('xcrun', '--sdk', sdk, 'clang', '-target', triple, '-fno-modules', '-F', part.parent,
                   '-framework', module, *flags, '-o', work/'plain-c', '-xc', '-',
                   input='#include <Kova_first/Kova_first.h>\nint main(void) { return first_number(); }')
    assert headers[0] == headers[1]


def module_names(kova, dest):
    # Link as Xcode does. Imports alone miss framework collisions on case-insensitive volumes.
    pkg = dest / 'names'
    (pkg / 'src').mkdir(parents=True)
    search = []
    imports = ['import Foundation', 'import Security', 'print(Date(), SecRandomCopyBytes)']
    for name in ('class', 'kova_class', 'int', 'my_lib', 'security', 'foundation', 'swift', 'darwin'):
        module = 'Kova_'+name
        (pkg / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
        (pkg / 'src/lib.kova').write_text(f'export c fn from_{name}() i32 {{\n    return 1\n}}\n')
        output(kova, 'build', '--target=ios-arm64', cwd=pkg)
        part = pkg / 'kova-out/ios-arm64/dev' / (module+'.xcframework') / 'ios-arm64'
        info = plistlib.loads((part / (module+'.framework') / 'Info.plist').read_bytes())
        assert '_' not in info['CFBundleIdentifier']
        search.extend(['-F', part, '-framework', module])
        imports.append(f'import {module}\nlet value_{name} = from_{name}()')
    output('xcrun', '--sdk', 'iphoneos', 'swiftc', '-target', SLICES[0][2], *search, '-o', dest / 'linked', '-',
           input='\n'.join(imports))


def main(kova, dest):
    # An ordinary development install may have no iOS archives. The build must say which ones.
    runtime = Path(os.getenv('KOVA_SELFHOST_RUNTIME_BIN', kova.parent)) / 'kova-runtime'
    if not (runtime / 'aarch64-ios').exists():
        (dest / 'src').mkdir(parents=True)
        (dest / 'kova.toml').write_text('name = "mathkit"\nversion = "0.1.0"\n')
        (dest / 'src/lib.kova').write_text('export c fn add(a: i32, b: i32) i32 {\n    return a + b\n}\n')
        bad = subprocess.run([kova, 'build', '--target=ios-arm64'], cwd=dest, text=True, capture_output=True)
        assert bad.returncode == 1 and 'build_darwin.py --ios' in bad.stderr and 'aarch64-ios' in bad.stderr, bad
        assert not list(dest.rglob('*.xcframework'))
        print('missing iOS runtime diagnosed; install it to run the app probe')
        return
    module_names(kova, dest)
    with simulator() as device:
        for mode in ('dev', 'release'):
            work = dest / mode
            work.mkdir(parents=True)
            for name in ('first', 'second'):
                library(kova, work, name, mode)
            for swift, embed in [(True, True), (True, False), (False, False)]:
                app_host(work, mode, device, swift, embed)


def app_host(work, mode, device, swift, embed):
    variant = ('Swift' if swift else 'C') + ('-embedded' if embed else '-linked')
    dest = work / variant
    dest.mkdir()
    config = 'Debug' if mode == 'dev' else 'Release'
    project(dest, swift, embed, config)
    for name in ('Kova_first', 'Kova_second'):
        shutil.copytree(work / (name+'.xcframework'), dest / (name+'.xcframework'))
    for _, sdk, *_ in SLICES:
        signing = ['CODE_SIGNING_ALLOWED=NO'] if sdk == 'iphoneos' else []
        subprocess.run(['xcodebuild', '-quiet', '-target', 'Guest', '-configuration', config, '-sdk', sdk,
                        'ARCHS=arm64', *signing, 'SYMROOT='+str(dest/'products')], cwd=dest, check=True)
        app = dest / f'products/{config}-{sdk}/Guest.app'
        linked = output('otool', '-L', app / 'Guest')
        for name in ('Kova_first', 'Kova_second'):
            framework = app / 'Frameworks' / (name+'.framework')
            assert framework.exists() == embed, framework
            assert f'/{name}.framework/' not in linked
            if embed:
                # Xcode may sign a dylib stub in place of the static archive.
                binary = framework / name
                if binary.exists():
                    assert 'DYLIB' in output('otool', '-hv', binary)
                    assert '_'+name.removeprefix('Kova_')+'_number' not in output('nm', '-gUj', binary, stderr=subprocess.DEVNULL)
                assert not (framework / 'PrivacyInfo.xcprivacy').exists()
        print(mode, variant, sdk, 'app linked')
    output('xcrun', 'simctl', 'install', device, app)
    result = output('xcrun', 'simctl', 'launch', '--console', device, 'org.kova.Guest', timeout=60)
    assert ('Swift imports passed' if swift else 'tasks and signals passed') in result, result
    print(mode, variant, result.strip())
    if swift and embed:
        # spawn reports the child's termination signal as well as its diagnostic.
        panic = subprocess.run(['xcrun', 'simctl', 'spawn', device, app / 'Guest', 'panic'],
                               text=True, capture_output=True, timeout=30)
        print(mode, panic.returncode, panic.stderr)
        assert panic.returncode == 134 and 'signal 6' in panic.stderr, panic
        assert re.search(r'panic: index 43 .*length of 3 at src/lib.kova:\d+:\d+\nChild', panic.stderr), panic


def activity_project(kova, work, mode):
    work.mkdir(parents=True)
    config = 'Debug' if mode == 'dev' else 'Release'
    framework = ios_https.library(kova, work, mode, activity=True)
    shutil.copytree(framework, work / framework.name)
    project(work, True, False, config, activity=True)
    return config


def activity(kova, work, device):
    # Use the simulator's own trust store and a loopback server, never a public site in CI.
    root = work / 'root.der'
    root.write_bytes(ios_https.certificate(work, 'root', ca=True))
    ios_https.certificate(work, 'valid', 'root')
    output('xcrun', 'simctl', 'keychain', device, 'add-root-cert', root)
    with ExitStack() as stack:
        hits = []
        url = ios_https.serve(work, stack, 'valid', hits=hits)
        exercise(kova, work, device, url, hits)


def exercise(kova, work, device, url, hits):
    for mode in ('dev', 'release'):
        dest = work / mode
        config = activity_project(kova, dest, mode)
        output('xcodebuild', '-quiet', '-target', 'Guest', '-configuration', config, '-sdk', 'iphonesimulator',
               'ARCHS=arm64', 'SYMROOT='+str(dest/'products'), cwd=dest)
        app = dest / f'products/{config}-iphonesimulator/Guest.app'
        bundle = 'org.kova.Guest'
        output('xcrun', 'simctl', 'install', device, app)
        docs = Path(output('xcrun', 'simctl', 'get_app_container', device, bundle, 'data').strip()) / 'Documents'

        def wait(name, expected):
            path = docs / name
            for _ in range(300):
                if path.exists() and expected in path.read_text():
                    print(mode, path.read_text().strip(), flush=True)
                    return
                time.sleep(.1)
            raise RuntimeError(f'{mode}: missing {expected}: {[(p.name, p.read_text()) for p in docs.iterdir()]}')

        launch = ['xcrun', 'simctl', 'launch', device]
        pid = output(*launch, bundle, env=dict(os.environ, SIMCTL_CHILD_PROBE_URL=url)).strip()
        if not re.fullmatch(re.escape(bundle) + r': [1-9]\d*', pid):
            raise RuntimeError(f'no app PID: {pid!r}')
        wait('state', 'HTTPS passed')
        if hits != ['/']:
            raise RuntimeError(f'expected one HTTPS GET, got {hits}')
        hits.clear()
        wait('ready', 'from a task')
        output(*launch, 'com.apple.Preferences')
        wait('state', 'Background')
        if output(*launch, bundle).strip() != pid:
            raise RuntimeError('app restarted instead of resuming')
        wait('state', 'Resumed')
        wait('panic', 'panic: device checks passed')
        output('xcrun', 'simctl', 'uninstall', device, bundle)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())

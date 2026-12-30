"""Only thin arm64 images, including every object in the static archives."""
import struct
import subprocess
from uuid import UUID

import build_android
import build_darwin
from release import kits
from macos_target import MACOS_MIN
from windows_target import RUNTIMES


def commands(data, name, kind):
    # Reject universal binaries rather than letting a tool pick one slice.
    magic, cpu, subtype, filetype, count, total = struct.unpack_from('<6I', data)
    if (magic, cpu, subtype, filetype) != (0xfeedfacf, 0x100000c, 0, kind):
        raise ValueError(f'{name}: expected thin arm64 Mach-O type {kind}')
    offset = 32
    for _ in range(count):
        cmd, size = struct.unpack_from('<II', data, offset)
        if size < 8 or size % 8 or offset + size > len(data):
            raise ValueError(f'{name}: invalid load command')
        yield cmd, data[offset:offset + size]
        offset += size
    if offset != 32 + total:
        raise ValueError(f'{name}: inconsistent load command sizes')


def inspect(data, name, kind, platform_id=1, floor=MACOS_MIN):
    major, minor = map(int, floor.split('.'))
    versions, links, uuids = [], [], []
    for cmd, body in commands(data, name, kind):
        if cmd == 0x32:  # LC_BUILD_VERSION
            platform, minimum, sdk, tools = struct.unpack_from('<4I', body, 8)
            if len(body) != 24 + 8 * tools:
                raise ValueError(f'{name}: invalid build version tool count')
            versions.append((platform, minimum))
        elif cmd == 0x1b:  # LC_UUID
            uuids.append(UUID(bytes=body[8:]))
        elif cmd in (0xc, 0xd, 0xe):  # load dylib, dylib install name, load dyld
            start, = struct.unpack_from('<I', body, 8)
            if start != (12 if cmd == 0xe else 24) or b'\0' not in body[start:]:
                raise ValueError(f'{name}: invalid dependency name')
            # The SDK's current libSystem version varies. The required ABI is 1.0.
            if cmd == 0xc and struct.unpack_from('<I', body, 20)[0] != 1 << 16:
                raise ValueError(f'{name}: unexpected libSystem compatibility version')
            links.append((cmd, body[start:].split(b'\0')[0].decode()))
        # Segment, symbols, code signature, split info, entry, fixups, data
        # and linker hints. Reject other linking mechanisms (weak, rpath,
        # re-export, upward, linker options) and competing platform commands.
        elif cmd not in (0x19, 0x2, 0xb, 0x1d, 0x1e, 0x26, 0x29, 0x2a, 0x2e,
                         0x80000022, 0x80000028, 0x80000033, 0x80000034):
            raise ValueError(f'{name}: unexpected load command {cmd:#x}')
    if versions != [(platform_id, major << 16 | minor << 8)]:
        raise ValueError(f'{name}: expected one platform {platform_id} version {floor} build version, got {versions}')
    if kind == 1:
        if links:
            raise ValueError(f'{name}: unexpected object dependencies {links}')
        return
    if sdk < minimum:
        raise ValueError(f'{name}: SDK older than the deployment target')
    expected = (0xe, '/usr/lib/dyld') if kind == 2 else (0xd, f'@rpath/{name}')
    if sorted(links) != [(0xc, '/usr/lib/libSystem.B.dylib'), expected] or len(uuids) != 1 or not uuids[0].int:
        raise ValueError(f'{name}: unexpected dependencies or UUID: {links} {uuids}')
    print(f'{name}: macOS {MACOS_MIN} SDK {sdk >> 16}.{sdk >> 8 & 255} UUID {uuids[0]} {links}')


def objects(path, platform_id=1, floor=MACOS_MIN):
    with path.open('rb') as stream:
        if stream.read(8) != b'!<arch>\n':
            raise ValueError(f'{path}: expected a thin archive')
    names = subprocess.check_output(['ar', 't', path], text=True).splitlines()
    if names[:1] in (['__.SYMDEF'], ['__.SYMDEF SORTED']):
        names.pop(0)
    if not names or len(names) != len(set(names)):
        raise ValueError(f'{path}: empty or ambiguous archive')
    for name in names:
        inspect(subprocess.check_output(['ar', 'p', path, name]), f'{path}({name})', 1, platform_id, floor)
    print(f'{path.name}: {len(names)} arm64 objects, platform {platform_id} {floor}')
    return names


def reject_extra_images(directory, checked):
    # A renamed image must not escape the inventory. Only cross inputs
    # may contain other static archives.
    magics = {0xfeedface, 0xfeedfacf, 0xcafebabe, 0xcafebabf}
    headers = {m.to_bytes(4, order) for m in magics for order in ('big', 'little')}
    cross = {directory / 'kova-runtime' / name for name in ('x86_64-linux-musl', 'aarch64-linux-musl', *RUNTIMES,
                                                               *build_android.TARGETS)}
    for path in directory.rglob('*'):
        if path in checked or not path.is_file():
            continue
        with path.open('rb') as stream:
            head = stream.read(8)
        if head[:4] in headers or (head == b'!<arch>\n' and path.parent not in cross):
            raise ValueError(f'unexpected native image: {path}')


def check(directory):
    inspect((directory / 'kova').read_bytes(), 'kova', 2)
    assets = directory / 'kova-runtime'
    archives = sorted((assets / 'aarch64-macos').glob('*.a'))
    libraries = sorted(assets.rglob('*.dylib'))
    if len(archives) != 7 or len(libraries) != 6:
        raise ValueError('incomplete native runtime')
    kits.check_mobile(assets, build_darwin.IOS, 'iOS')
    checked = {directory / 'kova', *archives, *libraries}
    for target, platform_id in [('aarch64-ios', 2), ('aarch64-ios-simulator', 7)]:
        for name in sorted(kits.INSTALL):
            path = assets / target / name
            objects(path, platform_id, '17.4')
            checked.add(path)
    reject_extra_images(directory, checked)
    for path in archives:
        objects(path)
    for path in libraries:
        inspect(path.read_bytes(), path.relative_to(assets).as_posix(), 6)

"""Windows targets shared by the builders and the standalone compiler test runner."""

import platform


class Target:
    """One Windows processor as Clang, MinGW, LLD and the installed compiler name it."""

    def __init__(self, name, arch, machine, pe):
        self.name = name
        self.pe = pe
        self.triple = f'{arch}-pc-windows-msvc'
        self.mingw = f'{arch}-w64-mingw32'
        self.machine = f'/machine:{machine}'
        self.runtime = f'{arch}-windows'

    def check_compiler(self, path):
        # An x86-64 executable can run on arm64 Windows under emulation.
        with path.open('rb') as image:
            image.seek(0x3c)
            image.seek(int.from_bytes(image.read(4), 'little'))
            if image.read(4) != b'PE\0\0':
                raise ValueError(f'{path}: expected a Windows executable for {self.name}')
            machine = int.from_bytes(image.read(2), 'little')
        if machine != self.pe:
            actual = next((t.name for t in TARGETS.values() if t.pe == machine), hex(machine))
            raise ValueError(f'{path}: processor {actual}, expected {self.name}')


DEFAULT = Target('windows-x86_64', 'x86_64', 'x64', 0x8664)
TARGETS = {t.name: t for t in (DEFAULT, Target('windows-arm64', 'aarch64', 'arm64', 0xaa64))}
RUNTIMES = tuple(t.runtime for t in TARGETS.values())


def native():
    machine = platform.machine()
    if machine == 'AMD64':
        return TARGETS['windows-x86_64']
    if machine == 'ARM64':
        return TARGETS['windows-arm64']
    raise ValueError(f'unsupported Windows processor: {machine}')

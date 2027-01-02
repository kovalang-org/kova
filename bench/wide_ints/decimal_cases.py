"""Compare wide decimal text and parsing against Python, including group boundaries. Run with a path to kova."""
from pathlib import Path
import subprocess as sp
import sys
import tempfile


def check(kova, bits, work):
    t = f'u{bits}'
    limit = 2**bits - 1
    values = {0, limit}
    for i in range(len(str(limit))):
        power = 10**i
        values.update([power - 1, power, power + 1])
        for group in (16, 19):
            if i % group == 0:
                values.update([power * 91 + 7, power * (10**group - 1) + 10**(group - 1)])
    good = [str(v) for v in sorted(values) if v <= limit]
    good += ['-0', '-000', '0' * 100 + str(limit)]
    bad = ['', '-', '--0', '-01', '+0', ' 1', '0 ', '1_0', '1.2', '0x10', str(limit + 1),
           '0' * 100 + str(limit + 1), '9' * len(str(limit)), '1' * 100]
    inputs = ','.join(f'"{s}"' for s in good + bad)
    width = len(str(limit)) + 3
    source = work / f'decimal{bits}.kova'
    source.write_text(f'''import std
import std::stdout
fn show(n: ?{t}) String {{return "[${{n}}]"}}
fn main(io: std::Io) !std::IoError {{
    // Test all byte values in each position of one full parse group.
    var bytes = [19]u8.filled('1')
    for i in 0..<19 {{
        for j in 0..<256 {{
            bytes[i] = u8(j)
            let valid: bool = bytes[i] >= '0' && bytes[i] <= '9'
            if ({t}.parse(String.over(bytes)) != null) != valid {{
                panic("byte ${{j}} at ${{i}}")
            }}
        }}
        bytes[i] = '1'
    }}
    let inputs: [_]String = [{inputs}]
    for s in inputs {{
        let x: ?{t} = {t}.parse(s)
        if x == null {{
            try stdout::print("${{show(x)}}\\n", io)
            continue
        }}
        let n: {t} = x
        try stdout::print("${{n}}|${{n:0{width}}}|${{n:*<{width}}}|${{n:>{width}}}|${{n:.^{width}}}|${{n:+}}|${{show(x)}}\\n", io)
    }}
}}
''')
    want = []
    for s in good:
        n = int(s)
        want.append(f'{n}|{n:0{width}}|{n:*<{width}}|{n:>{width}}|{n:.^{width}}|{n:+}|[{n}]\n')
    want += ['[null]\n'] * len(bad)
    for flags in ([], ['--release']):
        sp.run([kova, 'build', *flags, f'--out-dir={work}', source], check=True)
        got = sp.check_output([work / source.stem]).decode().splitlines(keepends=True)
        for s, actual, expected in zip(good + bad, got, want, strict=True):
            if actual != expected:
                raise ValueError(f'{t} {s!r}: {actual!r} != {expected!r}')
    print(f'{t}: {len(good)} spellings, {len(bad)} refusals, {19 * 256} byte tests in both modes')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        for width in (128, 256):
            check(sys.argv[1], width, Path(directory))

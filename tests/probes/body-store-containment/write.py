"""Write a package of many small bodies, each reading generic instances of its own types."""

from pathlib import Path
import sys

TYPES = 50
FUNCTIONS = 200


def main(root):
    (root / 'src').mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "contained"\nversion = "0.1.0"\n')
    out = ['pub struct Crate<T> {\n    pub v: T,\n}\n',
           'pub fn wrap<T>(x: own T) Crate<T> {\n    return Crate<T>{ v: own x }\n}\n']
    out += [f'pub struct S{i} {{\n    pub a: u32,\n}}\n' for i in range(TYPES)]
    for j in range(FUNCTIONS):
        a, b = j % TYPES, j * 7 % TYPES
        out.append(f'''pub fn g{j}(n: u32) u32 {{
    let x = wrap(S{a}{{ a: n }})
    let y = wrap(wrap(S{b}{{ a: n }}))
    var l = List<Crate<S{a}>>.new()
    let k = x.v.a
    l->push(x)
    return k + y.v.v.a + u32(l.len())
}}
''')
    out.append('fn main() {\n    var t: u32 = 0\n' + ''.join(f'    t += g{j}(1)\n' for j in range(FUNCTIONS)) +
               '    if t == 0 {\n        panic("zero")\n    }\n}\n')
    (root / 'src/main.kova').write_text('\n'.join(out))


if __name__ == '__main__':
    main(Path(sys.argv[1]))

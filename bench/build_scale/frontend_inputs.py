"""Generated inputs for written-build checks."""

NAMES = ('plain24k', 'generic300')


def prepare(source, name):
    if name not in NAMES:
        raise ValueError(f'unknown probe: {name}')
    src = source / 'src'
    src.mkdir(parents=True)
    (source / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n', encoding='utf-8')
    if name == 'plain24k':
        (src / 'main.kova').write_text('\n\n'.join(
            [body for i in range(12_000) for body in (
                f'pub fn first{i}(x: u32) u32 {{\n    return x\n}}',
                f'pub fn second{i}(x: u32, _: u32) u32 {{\n    return x\n}}',
            )] + ['fn main() {}']) + '\n')
        return
    # Instantiate the same generic chain with 300 distinct types reached from main.
    with (src / 'main.kova').open('w') as f:
        f.write('import std\nimport std::stdout\n\n')
        f.write('fn collect<T>(item: own T) List<T> {\n'
                '    var list = List<T>.new()\n'
                '    list->push(own item)\n'
                '    return list\n}\n\n')
        for i in range(300):
            f.write(f'struct Item{i} {{\n    value: u64,\n}}\n\n')
        f.write('fn main(io: std::Io) !std::IoError {\n    var total: usize = 0\n')
        for i in range(300):
            f.write(f'    total += collect(Item{i}{{ value: {i} }}).len()\n')
        f.write('    try stdout::print("${total}\\n", io)\n}\n')

#!/usr/bin/env python3
"""Write `local_graph_lib` into the given directory: a program whose local path dependencies form a diamond (the
root and `util` both depend on `shared`), with nested modules, a module no file imports and a test file."""

from pathlib import Path
import sys

FILES = {
    'kova.toml': 'name = "app"\nversion = "1.0.0"\n\n[deps]\nutil = { path = "local/util" }\n'
                 'shared = { path = "local/shared" }\n',
    'src/alpha.kova': 'fn alpha() i64 {\n    return 1\n}\n',
    'src/main.kova': 'import app::text\nimport util\n\nfn main() {\n    let n: i64 = text::count() + util::twice(2)\n'
                     '    if n != 7 {\n        panic("wrong")\n    }\n}\n',
    'src/main.test.kova': 'import std::testing\n\ntest "alpha is one" {\n    testing::expect(alpha() == 1)\n}\n',
    'src/text/words.kova': 'import app::text::deep\n\npub fn count() i64 {\n    return deep::one() + 2\n}\n',
    'src/text/deep/deep.kova': 'pub fn one() i64 {\n    return 1\n}\n',
    'src/zeta/z.kova': 'pub fn z() i64 {\n    return 26\n}\n',
    'local/util/kova.toml': 'name = "util"\nversion = "0.1.0"\n\n[deps]\nshared = { path = "../shared" }\n',
    'local/util/src/util.kova': 'import shared\n\npub fn twice(n: i64) i64 {\n    return shared::id(n) * 2\n}\n',
    'local/util/src/fmt/fmt.kova': 'pub fn width() i64 {\n    return 8\n}\n',
    'local/shared/kova.toml': 'name = "shared"\nversion = "0.1.0"\n',
    'local/shared/src/shared.kova': 'pub fn id(n: i64) i64 {\n    return n\n}\n',
}

for name, text in FILES.items():
    path = Path(sys.argv[1], 'local_graph_lib', name)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

#!/usr/bin/env python3
"""Write the receipt's inputs into the directory IN, from the repository ROOT:

  generate.py IN ROOT

`IN/cc_keep`, a C compiler that keeps what the existing compiler gives its C compiler of a build's side files (see
CC_KEEP), and under `IN/programs/` a copy of each program the receipt builds: the cases below, which hold the side
file's parts between them, and `dependency`, whose dependency's `c.h` has a side file of its own."""

from pathlib import Path
import shutil
import stat
import sys

CASES = [
    'c-abi/c_narrow_args_program',  # integer ABI of parameters and results, through typedefs
    'c-abi/c_records_program',  # record layout, pointer fields, arrays of records
    'c-abi/c_numbers',  # constants (integer, float, string), enums, typedefs
    'c-abi/c_name_public_roles',  # wrappers, names the namespace takes from the C compiler and a C object
    'c-abi/c_name_runtime_spellings',  # kova_ names of the header's table and its asm labels
    'c-abi/c_imported_fn_values',  # pointer calls of functions the header defines, wrapped as adapters
    'c-abi/err_c_disagree',  # a header the C compiler reads otherwise: the build fails on its side file's assertions
]

# Runs the C compiler `KOVA_SIDE_CC` names (else `cc`) on its arguments. Where they compile a side file (`*.check.c`),
# keeps its text in `KOVA_SIDE_KEEP`; where they preprocess one with `-dD`, which reads only the side file's
# prologue, keeps the output, `NAME.E`; where they compile another source to an object, keeps the object's symbol
# names, one a line, `sources/N.syms`, as `nm -P` lists them, without macOS's leading `_`. A C compiler that runs
# cc_keep again, under any name or path, is refused rather than run: it would start itself without end.
CC_KEEP = r'''#!/usr/bin/env python3
import os, shlex, subprocess, sys
from pathlib import Path

if os.environ.get('KOVA_SIDE_KEEPING'):
    sys.exit('cc_keep: the C compiler KOVA_SIDE_CC names runs cc_keep again')
os.environ['KOVA_SIDE_KEEPING'] = '1'
real = shlex.split(os.environ.get('KOVA_SIDE_CC') or 'cc')
keep = Path(os.environ['KOVA_SIDE_KEEP'])
args = sys.argv[1:]
sides = [a for a in args if a.endswith('.check.c')]
if sides and '-E' in args and '-dD' in args:
    ran = subprocess.run(real + args, stdout=subprocess.PIPE)
    keep.mkdir(parents=True, exist_ok=True)
    (keep / (Path(sides[0]).name + '.E')).write_bytes(ran.stdout)
    sys.stdout.buffer.write(ran.stdout)
    sys.exit(ran.returncode)
if sides and '-c' in args:
    keep.mkdir(parents=True, exist_ok=True)
    (keep / Path(sides[0]).name).write_bytes(Path(sides[0]).read_bytes())
ran = subprocess.run(real + args)
if ran.returncode == 0 and not sides and '-c' in args and '-o' in args:
    obj = args[args.index('-o') + 1]
    names = subprocess.run(['nm', '-P', obj], stdout=subprocess.PIPE, check=True).stdout.decode()
    rows = [line.split(' ')[0] for line in names.splitlines() if line and not line.endswith(':')]
    if sys.platform == 'darwin':
        rows = [n[1:] if n.startswith('_') else n for n in rows]
    (keep / 'sources').mkdir(parents=True, exist_ok=True)
    count = len(list((keep / 'sources').iterdir()))
    (keep / 'sources' / f'{count}.syms').write_text(''.join(n + '\n' for n in rows))
sys.exit(ran.returncode)
'''

DEPENDENCY = {
    'kova.toml': 'name = "app"\nversion = "0.1.0"\n\n[deps]\nscales = { path = "local/scales" }\n',
    'c.h': '#define SCALE 3\nstatic inline int twice(int n) { return 2 * n; }\n',
    'src/main.kova': 'import c\nimport scales\n\n#c(never_blocks)\nfn main() {\n'
                     '    let n: i64 = i64(c::twice(c::SCALE)) + scales::weight()\n'
                     '    if n != 13 {\n        panic("wrong")\n    }\n}\n',
    'local/scales/kova.toml': 'name = "scales"\nversion = "1.2.0"\n',
    'local/scales/c.h': '#define WEIGHT 7\nstatic inline long half(long n) { return n / 2; }\n',
    'local/scales/src/scales.kova': 'import c\n\n#c(never_blocks)\npub fn weight() i64 {\n'
                                    '    return c::WEIGHT + i64(c::half(0))\n}\n',
}


def main():
    into, root = Path(sys.argv[1]), Path(sys.argv[2])
    into.mkdir(parents=True, exist_ok=True)
    cc = into / 'cc_keep'
    cc.write_text(CC_KEEP)
    cc.chmod(cc.stat().st_mode | stat.S_IXUSR)
    programs = into / 'programs'
    for case in CASES:
        shutil.copytree(root / 'tests/cases' / case, programs / Path(case).name,
                        ignore=shutil.ignore_patterns('kova-out'))
    for name, text in DEPENDENCY.items():
        path = programs / 'dependency' / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


main()

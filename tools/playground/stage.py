"""The in-memory compiler distribution. Keep module paths and copy files verbatim."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SRC = ROOT / 'src'

# Whole modules, including code the target checker can prove the root never calls.
MODULES = '''abi ast c_table cells checked checker code_store core diag doc identity image
index javascript js lexer link link/wasm llvm mir opt package parser reach reuse seam slice std_assets
store stored_code tables target wasm work'''.split()
FILES = '''browser_headers doc_api doc_search doc_topics graph_recorder lsp/help lsp_completion lsp_outline
native_blocks native_callable native_cleanup native_groups native_keys native_makers
native_order native_packed native_pass native_pipeline native_recipes native_release native_sites native_task
native_test native_verify native_witness native_workers opt_report release_std session std_headers std_suggestions std_templates
stored_image variant_size host/io_failure host/lifeline_words host/names host/precompiled'''.split()
DESKTOP = '''c_table/reader cells/recording checker/facts_output checker/native_stack checker/recording
checker/silent_questions checker/slice_recording checker/slice_units checker/untold_types
code_store/disk index/write parser/native_stack reuse/project reuse/reuse reuse/writer
store/memo tables/native_row_checks tables/native_stack'''.split()
POLICY = '''editor cells/plain checker/bounded_stack checker/recording host/bounded_stack host/machine host/load
native_direct parser/bounded_stack tables/bounded_stack tables/row_checks'''.split()


def shared(path):
    """Also used for deleted files when routing checks."""
    if not path.endswith('.kova') or path.endswith('.test.kova'):
        return False
    name = path[:-5]
    return name in FILES or (name.rpartition('/')[0] in MODULES and name not in DESKTOP)


def sources():
    files = {}
    for module in MODULES:
        if not (SRC / module).is_dir():
            sys.exit(f'src/{module} is missing; update MODULES in tools/playground/stage.py')
        for source in (SRC / module).glob('*.kova'):
            path = source.relative_to(SRC)
            if shared(path.as_posix()):
                files[path] = source
    for group, names, base in [('DESKTOP', DESKTOP, SRC), ('FILES', FILES, SRC), ('POLICY', POLICY, HERE)]:
        for name in names:
            path = Path(name + '.kova')
            source = base / path
            if not source.is_file():
                sys.exit(f'{source.relative_to(ROOT)} is missing; update {group} in tools/playground/stage.py')
            if group != 'DESKTOP':
                if path in files:
                    sys.exit(f'src/{path} already ships in the playground; check {group} in tools/playground/stage.py')
                files[path] = source
    return files


def stage(work):
    compiler = work / 'compiler'
    root = work / 'root'
    files = sources()
    allowed = {'kova_compiler' + ''.join('::' + name for name in p.parent.parts) for p in files}
    for path, source in sorted(files.items()):
        out = compiler / 'src' / path
        out.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, out)
    (compiler / 'kova.toml').write_text('name = "kova_compiler"\nversion = "0.0.0"\npublic = ["diag", "tables"]\n')
    shutil.copytree(HERE / 'root', root, ignore=shutil.ignore_patterns('kova-out'))
    for path in [*files.values(), *(HERE / 'root/src').rglob('*.kova')]:
        for name in re.findall(r'^\s*import\s+([\w:]+)', path.read_text(), re.M):
            if name != 'std' and not name.startswith('std::') and name not in allowed:
                sys.exit(f'{path.relative_to(ROOT)} imports {name}, which the playground compiler cannot use. '
                         'Move desktop code to a separate file or include the shared module in tools/playground/stage.py.')
    return root


def check(kova):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        root = stage(work)
        args = [kova, 'check', '--release', '--target=browser-wasm']
        if subprocess.run([*args, root]).returncode:
            sys.exit('The playground compiler must check without desktop services. If a shared definition moved, '
                     'update the modules or files in tools/playground/stage.py.')
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        root = work / 'root'
        (root / 'src').mkdir(parents=True)
        shutil.copyfile(HERE / 'root/kova.toml', root / 'kova.toml')
        (work / 'compiler/src').mkdir(parents=True)
        (work / 'compiler/kova.toml').write_text('name = "kova_compiler"\nversion = "0.0.0"\n')
        # A dependency may mention files. A root that reaches the same call must fail.
        (work / 'compiler/src/disk.kova').write_text("""import std
import std::fs

pub fn disk(io: std::Io) fs::FileReader!std::IoError {
    return try fs::FileReader.open("example", io)
}
""")
        (root / 'src/disk.kova').write_text("""import std
import kova_compiler

export js fn disk(io: std::Io) bool!std::IoError {
    let reader = try kova_compiler::disk(io)
    return reader.is_tty(io)
}
""")
        bad = subprocess.run([*args, root], capture_output=True, text=True)
        if not bad.returncode or 'error[target-lacks]' not in bad.stdout + bad.stderr:
            sys.exit('expected target-lacks for a reachable file operation\n' + bad.stdout + bad.stderr)


if __name__ == '__main__':
    check(sys.argv[1])

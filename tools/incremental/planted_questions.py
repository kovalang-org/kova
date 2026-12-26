#!/usr/bin/env python3
"""Plant questions in the compiler that no rule of a later check knows, and fail if one isn't stopped.

  python3 tools/incremental/planted_questions.py KOVA

A check by the index leaves a silent body out unless an edit can reach it by what the rule follows (src/slice/stale.kova).
So a new question of the checker, a new fact or a new pass can break it for a program that no lane has. What must stop
whoever adds one is the compiler, or the proof that the lanes ask for with KOVA_INTERNAL_RECORD_TYPES. Each change below
is an ordinary line of the kind, made in a copy of the sources:

  - those of TYPED must not compile, and the error must lead to where the rule is;
  - those of ASKED compile, and are built into one compiler, which asks the one that KOVA_PLANTED names. Its check of a
    small program must stop at each, and at none if none is named.

Neither stops who reads the members of a type for a fact (`TypeStore.list_for`) and concludes something else from them:
only an edit that a lane makes shows that.

An anchor that isn't in its file any more fails too: move it to where the code went. It costs one check and one build of
the compiler, about 7 seconds.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BODY = 'src/checker/check_package.kova'
AFTER_BODY = '        if image.answers != null && image.known != null {\n            let body: JudgeBody = image.answers.body\n'
AFTER_BODIES = '    (own endless_).end()\n'
FILE = 'src/checker/planted.kova'

# What is planted, what the error must say, in which file, and the file, the anchor and what follows it.
TYPED = (
    ('all signatures, with no word of what is looked for', 'argument-count', 'src/checker/planted_signatures.kova', None),
    ('all files, with no word of what is looked for', 'argument-count', 'src/checker/planted_files.kova', None),
    ('a word of it that says nothing', 'private-field', 'src/checker/planted_word.kova', None),
    ('a forged log', 'private-field', 'src/checker/planted_log.kova', None),
    ('a field of `TypeRow`', 'missing-defaults', 'src/tables/natures.kova',
     ('src/tables/type_rows.kova', 'pub struct TypeRow {\n', '    pub planted: bool = false,\n')),
    ('a fact', 'TypeFact.Planted', 'src/tables/natures.kova', ('src/tables/natures.kova', 'pub enum TypeFact {\n', '    Planted,\n')),
    ('a question', 'Question.Planted', 'src/checker/slice_recording.kova',
     ('src/cells/cells.kova', 'pub enum Question implements std::Equality {\n', '    Planted,\n')),
    ('a pass', 'PackagePass.Planted', 'src/checker/slice_recording.kova',
     ('src/cells/cells.kova', 'pub enum PackagePass implements std::Equality {\n', '    Planted,\n')),
    ('a kind of declaration', 'Kind.Planted', 'src/index/index.kova',
     ('src/index/index.kova', 'pub enum Kind implements std::Equality {\n', '    Planted,\n')),
)
UNTYPED = {
    'all signatures, with no word of what is looked for': 'types.sought_signatures().len()',
    'all files, with no word of what is looked for': 'files.sought().len()',
    'a forged log': 'cells::Log{ proves: false }.keep_notes()',
    'a word of it that says nothing': 'files.sought(cells::Sought{ noted: true }).len()',
}

# What the body `take` asks of `low.kova`: an expression that is true for another program.
ASKED = {
    'a type by a name that is not in its text': 'c.hidden() != null',
    'all signatures, for a name': 'c.input.types.sought_signatures(cells::seeks("low::")).len() == 77',
    'all files, for a name': 'c.input.files.sought(cells::seeks("low::")).len() == 77',
    'all files': 'c.input.files.all().len() == 77',
    'another file by its number': 'c.input.files.unit(0).file.decls.len() + c.input.files.unit(1).file.decls.len() == 77',
    'the members of a type that its text names': 'c.input.types.fields((c.input.result ?? checked::ERR).named_index() ?? 0).len() == 77',
}
PASS = 'a pass over the syntax trees after the bodies'

KOVA = '''import kova_compiler::cells

fn (c: Rules).planted() bool {
    match cells::planted() {
%s
        _ => return false
    }
}

fn (c: Rules).hidden() ?u32 {
    let found: ?u32!tables::RowError = c.input.types.type_named("low::Hidden")
    if found.error != null {
        return null
    }
    return found
}
'''

PROGRAM = {
    'kova.toml': 'name = "app"\nversion = "0.1.0"\n',
    'src/low/low.kova': 'pub struct Low {\n    pub n: u32,\n}\n\npub fn make() Low {\n    return Low{ n: 1 }\n}\n',
    'src/user/user.kova': 'import app::low\n\npub fn take() low::Low {\n    let one: low::Low = low::make()\n    return one\n}\n',
    'src/main.kova': 'import app::user\n\nfn main() {\n    if user::take().n == 2 {\n        panic("two")\n    }\n}\n',
}


def copied(to):
    """The sources of the compiler, as they are here."""
    names = subprocess.run(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard', 'src', 'cmd', 'kova.toml', 'c.h'],
                           cwd=ROOT, capture_output=True, check=True).stdout.decode().split('\0')
    for name in filter(None, names):
        if (ROOT / name).is_file():
            (to / name).parent.mkdir(parents=True, exist_ok=True)
            (to / name).write_bytes((ROOT / name).read_bytes())
    (to / 'vendor').symlink_to(ROOT / 'vendor')


def follow(root, name, anchor, text, before=False):
    path = root / name
    source = path.read_text()
    if source.count(anchor) != 1:
        raise SystemExit(f'planted-questions: FAILED: {name} has {source.count(anchor)} times what a change is planted at:\n{anchor}')
    path.write_text(source.replace(anchor, text + anchor if before else anchor + text))


def run(kova, *args, cwd, **env):
    with tempfile.TemporaryDirectory(dir=cwd.parent) as cache:
        return subprocess.run([kova, *args], cwd=cwd, capture_output=True, text=True, errors='replace',
                              env=os.environ | {'XDG_CACHE_HOME': cache} | env)


def with_reader():
    """What a build of the compiler needs to find its C reader."""
    sys.path[:0] = [str(ROOT / 'tools'), str(ROOT / 'tools/gate')]
    import cread
    from target_cases import host_target
    return cread.tool_env(cread.compiler_env(ROOT, host_target(), env=os.environ))


def typed(kova, work):
    root = work / 'typed'
    copied(root)
    for i, (name, _, where, change) in enumerate(TYPED):
        if change:
            follow(root, *change)
        else:
            (root / where).write_text(f'''import kova_compiler::cells
import kova_compiler::tables

fn planted_{i}(files: tables::Files, types: tables::TypeStore) bool {{
    return {UNTYPED[name]} == 77 && files.has(0) && types.is_type(0)
}}
''')
    said = run(kova, 'check', '.', cwd=root)
    # What nothing reaches yet is only warned of until a release.
    found = re.findall(r'^(src/\S+?):\d+:\d+: (?:error|warning)(\[.*)', said.stderr + said.stdout, re.M)
    wrong = [f'{name}: {where} has no error with `{says}`' for name, says, where, _ in TYPED if not any(file == where and says in line for file, line in found)]
    return wrong + ([(said.stdout + said.stderr)[-4000:]] if wrong else [])


def asked(kova, work):
    root = work / 'asked'
    copied(root)
    (root / FILE).write_text(KOVA.replace('::cells\n', '::cells\nimport kova_compiler::checked\nimport kova_compiler::tables\n') % '\n'.join(f'        {i} => return {one}' for i, one in enumerate(ASKED.values(), 1)))
    follow(root, BODY, AFTER_BODY, '''        if job.callee != null && job.callee.short == "take" && workspace.rules.planted() {
            workspace.rules.diags->add(units[job.unit].src, 0, "planted", "planted", null)
        }
''', before=True)
    follow(root, BODY, AFTER_BODIES, f'''    if cells::planted() == {len(ASKED) + 1} {{
        for u in units {{
            if u.file.decls.len() == 2 {{
                diags->add(u.src, 0, "planted", "planted", null)
            }}
        }}
    }}
''')
    follow(root, 'src/cells/notes.h', 'void kovac_notes_said(void);\n', 'int32_t kovac_notes_planted(void);\n')
    follow(root, 'src/cells/notes.c', 'void kovac_notes_lost(void) {\n', '''int32_t kovac_notes_planted(void) {
    const char *which = getenv("KOVA_PLANTED");
    return which ? atoi(which) : 0;
}

''', before=True)
    follow(root, 'src/cells/recording.kova', '#c(never_blocks)\npub fn says(', '#c(never_blocks)\npub fn planted() i32 {\n    return c::kovac_notes_planted()\n}\n\n', before=True)
    built = run(kova, 'build', f'--out-dir={work / "bin"}', 'cmd/kova', cwd=root, **with_reader())
    if built.returncode:
        return ['the compiler with the questions is not built:\n' + (built.stderr + built.stdout)[-3000:]]
    program = work / 'program'
    for name, text in PROGRAM.items():
        (program / name).parent.mkdir(parents=True, exist_ok=True)
        (program / name).write_text(text)
    wrong = []
    for i, name in enumerate(('nothing', *ASKED, PASS)):
        said = run(work / 'bin/kova', 'check', '.', cwd=program, KOVA_PLANTED=str(i), KOVA_INTERNAL_RECORD_READS='1', KOVA_INTERNAL_RECORD_TYPES='1')
        stopped = "wouldn't see an edit" in said.stderr or 'is said by no body' in said.stderr
        if stopped != bool(i) or not i and said.returncode:
            wrong.append(f'{name}: {"stopped" if stopped else "not stopped"}, exit {said.returncode}\n{said.stderr[-1500:]}')
    return wrong


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    args = parser.parse_args(argv)
    with tempfile.TemporaryDirectory(prefix='planted-questions-') as work:
        wrong = typed(args.kova.resolve(), Path(work)) + asked(args.kova.resolve(), Path(work))
    for line in wrong:
        print(f'planted-questions: FAILED: {line}')
    if not wrong:
        print(f'planted-questions: passed: {len(TYPED)} changes that must not compile, {len(ASKED) + 1} that the proof must stop')
    return 1 if wrong else 0


if __name__ == '__main__':
    sys.exit(main())

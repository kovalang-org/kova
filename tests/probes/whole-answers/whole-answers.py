"""An answer is a digest of a whole row: it is written as a literal of the row's type, so the compiler
asks for each field. This asks for the rest: no `..`, and each field given through the digest, but for
those listed here."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[3]

# What an answer says nothing of, and why that is right.
LEFT_OUT = {
    # Given by whoever asks for the row, as `parts_answer`; a question of its own.
    'TypeRow.parts', 'IdentityHeader.table',
    # They follow from what is said of the type and of those it holds; for a pass after the bodies.
    'RowParts.held', 'RowParts.thread', 'RowParts.seen',
    # First positions and payload count are derived entirely from the digested fields and variants in declaration order.
    'RowParts.names', 'RowParts.payloads',
    # Digested on a line before: the item is a number of this build, or one the digest takes otherwise.
    'Callee.kind', 'ConstantRow.value', 'SingleTypeParam.parameter', 'SingleTypeParam.argument',
    'SignatureRow.owner_type_params', 'Array.first', 'Array.count', 'Wrapped.operand', 'Variant.first',
    'Variant.count', 'Record.first', 'Record.count', 'FileImports.c', 'ForeignLayout.header',
    'Export.params', 'ExportParam.mode', 'Qualified.repair', 'KnownHeader.shown', 'KnownHeader.digest',
    # Spoils the answer instead, where there is one.
    'ForeignLayout.callback',
    # For a pass after the bodies: a warning to drop, the C header's text.
    'SingleTypeParam.diagnostic', 'Export.doc', 'Export.at', 'Export.line_text',
    'ExportParam.at',
    # Where something is written or kept: a tree's node, a file, a directory.
    'Const.value', 'Variant.file', 'Record.file', 'Package.dir', 'Package.c_src',
    # The width of an installed scope row, and an index derived from the digested bindings.
    'FileImports.modules', 'FileImports.by_name',
    # Offsets and lines that are plain numbers: of a tree's node, which only its declaration's check reads;
    # for a message about an import or a manifest; and where a folded literal stands, which code names and a
    # check doesn't.
    'Const.start', 'Const.end', 'Const.foreign', 'FileImports.lone_aliases', 'Citem.at', 'Qualified.at', 'Variant.line',
    'Variant.col', 'Record.line', 'Record.col',
    # An empty stand-in for a part the caller has digested.
    'Condition.part',
    # In the key of the file that keeps a record: the target and the library. A program without a manifest has none.
    'Request.build_for', 'Request.std_modules', 'Request.std_headers', 'Request.std_link', 'Request.library',
    # The order in which bodies are checked, after the tables are made.
    'Request.backwards',
}

# Empty ones, which stand for a part that was digested or left out where they are given.
STAND_INS = {('ObjectRef', 'id: 0'), ('ExprRef', 'index: 0'), ('Run', '..'),
             # A request names no row.
             *(('Names', f'{rows}: identity::Rows.new(0, 0)')
               for rows in ('packages', 'files', 'modules', 'types', 'functions', 'constants'))}


def literals(text):
    """Each struct literal of a file: its type's last name, and its fields with their values."""
    for m in re.finditer(r'\b((?:\w+::)?[A-Z]\w*(?:<[^{}\n]*>)?(?:\.[A-Z]\w*)?)\{', text):
        depth, at, parts, start = 1, m.end(), [], m.end()
        while depth:
            c = text[at]
            if c in '({[':
                depth += 1
            elif c in ')}]':
                depth -= 1
            if (c == ',' and depth == 1) or depth == 0:
                parts.append(text[start:at].strip())
                start = at + 1
            at += 1
        yield re.split(r'::|\.', re.sub(r'<.*>', '', m[1]))[-1], [p for p in parts if p]


def faults(text):
    wrong, used = [], set()
    for name, fields in literals(re.sub(r'//.*', '', text)):
        for field in fields:
            if (name, field) in STAND_INS:
                continue
            if field == '..':
                wrong.append(f'{name}{{ .. }} hides the fields it leaves out: name each, and give it through the digest')
                continue
            key, _, value = field.partition(':')
            at = f'{name}.{key}'
            if at in LEFT_OUT:
                used.add(at)
            elif not re.search(rf'(?:\bd->|\bmut d\b).*\.{key}\b', value, re.S):
                wrong.append(f'{at} is not given through the digest: {value.strip()}: write `d->text(r.{key})` or what '
                             'fits its type, or list it in LEFT_OUT with the reason no body can read it')
    return wrong, used


def main():
    files = sorted((ROOT / 'src/tables').glob('answers*.kova'))
    assert files, 'no answers'
    wrong, _ = faults('fn a(d: mut Digest, r: Row) Row {\n    return Row{ a: d->text(r.a), b: r.b, c: d->flag(false), .. }\n}')
    assert len(wrong) == 3, wrong
    wrong, used = [], set()
    for f in files:
        more, seen = faults(f.read_text())
        wrong += [f'{f.name}: {w}' for w in more]
        used |= seen
    wrong += [f'{x} is listed here and no answer leaves it out' for x in sorted(LEFT_OUT - used)]
    # A question reaches the tests of the answers, and a later build, by its place in the list.
    cells = (ROOT / 'src/cells/cells.kova').read_text()
    named = re.search(r'pub enum Question [^{]*{(.*?)\n}', cells, re.S)[1]
    listed = re.search(r'pub const QUESTIONS: [^=]*= \[(.*?)\n\]', cells, re.S)[1]
    asked, code, _ = named.partition('// From here on, what is asked as code is made.')
    assert code, 'cells.kova no longer says where the questions of a check end'
    listed = set(re.findall(r'Question\.(\w+)', listed))
    unlisted = set(re.findall(r'^    (\w+),', asked, re.M)) - listed
    wrong += [f'cells.kova: add Question.{q} to QUESTIONS, at the place of its tag' for q in sorted(unlisted)]
    # The compiler doesn't ask for these, as each has an arm for all the questions of code.
    for name, fn in [('questions', '->tell'), ('questions', '.numbers'), ('identities', '.subject')]:
        text = (ROOT / f'src/tables/{name}.kova').read_text()
        body = re.search(rf'\n(?:pub )?fn \(a: (?:mut )?Answers\){re.escape(fn)}\(.*?\n}}', text, re.S)[0]
        wrong += [f'{name}.kova: give Question.{q} an arm in Answers{fn}, or no check that asks it is left out'
                  for q in sorted(listed - set(re.findall(r'Question\.(\w+)', body)))]
    if wrong:
        sys.exit('whole-answers:\n' + '\n'.join(wrong))
    print(f'whole-answers: {len(files)} files, {len(used)} fields left out')


main()

"""Add missing recursive checker declarations. Never replace a tagged body."""

from collections import Counter
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
DEST = ROOT / 'compiler/src/checker'
SOURCE = ROOT / 'src/checker'
FILES = '''branch_let c_borrow c_callbacks c_names c_structs calls concurrency
    declared_operators embedded expect exprs fact_index facts field_defaults floats
    flow fn_pointers format functions go_forms habits held iterator_captures iterators
    literal_uses loops match members moves numeric operators places pointers ptr_copy
    short_decl slice_length statements twins type_args typed_locals vectors views
    written_types'''.split()


def snake(name):
    return re.sub(r'(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])', '_', name).lower()


def split(text, end):
    """Split outer parameters, skipping inline types and nested calls."""
    depth = 0
    start = 0
    for i, ch in enumerate(text):
        if not depth:
            if ch == end and not (end == '{' and re.search(r'(struct|union|union\(enum\)|enum|error)\s*$', text[:i])):
                yield text[start:i].strip()
                return
            if ch == ',' and end == ')':
                yield text[start:i].strip()
                start = i + 1
        depth += (ch in '([{') - (ch in ')]}')
    raise ValueError(text[:150])


def functions(path):
    text = re.sub(r'//[^\n]*', '', path.read_text())
    if path.stem == 'checker':
        text = text.split('pub const Checker = struct {')[1].split('\n};')[0]
        text = re.sub('^    ', '', text, flags=re.M)
    scopes = {}
    for match in re.finditer(r'^( *)(?:(?:pub|inline|noinline) )*(?:fn (\w+)\(|const (\w+) = (?:extern )?(?:struct|enum|union)\b)', text, re.M):
        indent, name, record = match.groups()
        scopes = {n: v for n, v in scopes.items() if n < len(indent)}
        scope = '.'.join([*scopes.values(), name or record])
        scopes[len(indent)] = name or record
        if name:
            tail = text[match.end():]
            params = list(split(tail, ')'))
            # Locate the matching close even when the last argument has a trailing comma.
            end = match.end()
            for param in params:
                end = text.index(param, end) + len(param)
            result = next(split(text[text.index(')', end)+1:], '{'))
            yield scope, [p.split(':', 1)[1].strip() for p in params if p], result


def sources():
    yield SOURCE.with_suffix('.zig')
    yield from (SOURCE / (name + '.zig') for name in FILES)
    yield from sorted((SOURCE / 'habits').glob('*.zig'))


# Signatures refer to the live stores. No allocator or second checker tree.
TYPES = {
    '?*Checker': 'bool', '?*const Checker': 'bool', 'void': '',
    'ast.Anon.Reported': 'ast::Reported', 'ast.Assign.GoMore': 'ast::GoMore',
    'ast.If.Branch': 'ast::Branch', 'ast.Local.Go.Header': 'ast::GoHeader',
    'ast.Operator.Comparison': 'ast::Comparison', 'C.ExportFn.Param': 'checked::ExportParam',
    'C.Expr.RunItem': 'checked::RunItem', 'C.Function.DispatchSignature': 'checked::DispatchSignature',
    'C.Iterate.Uses': 'checked::Uses', 'F.Boundary.ItemAdaptation': 'checked::ItemAdaptation',
    'F.Storage.Acquisition': 'checked::Acquisition', 'diag.Diagnostic': 'diag::Diagnostic',
    'C.Header': 'checked::HeaderUse', 'c_header.Macro': 'c_table::Macro',
    'c_header.Typedef': 'c_table::Typedef', 'c_header.Record': 'c_table::Record',
    'Types': 'TypeStore', 'types.Types': 'TypeStore', 'checked.Type': 'checked::Type',
    'Types.FuncType': 'FuncShape', 'types.Types.FuncType': 'FuncShape',
    'Note.By': 'NoteBy',
    'TypeArgs': 'ast::TypeArgs',
    'Allocator': '', 'std.mem.Allocator': '', 'Checker': '',
    'Type': 'checked::Type', 'Signature': 'EngineSignature', 'Sink': 'EngineSink',
    'LocalDecl': 'EngineLocal', 'Flow': 'EngineFlow', 'State': 'EngineState',
    'Note': 'EngineNote', 'Move': 'EngineMove', 'PartMove': 'EnginePartMove',
    'Path': 'EnginePath', 'Within': 'EnginePath', 'Change': 'EngineChange',
    'Borrowing': 'EngineBorrow', 'Guard': 'EngineGuard', 'Edit': 'EngineEdit',
    'Fix': 'EngineFix', 'Rename': 'EngineRename', 'GenericUse': 'EngineGenericUse',
    'ResolveOptions': 'EngineResolveOptions', 'NameDiagnostics': 'EngineNameDiagnostics',
    'Arguments': 'checked::Id<EngineArguments>', 'Prepared': 'checked::Id<EnginePrepared>',
    'FnType': 'EngineFnTypeKey', 'Record': 'EngineRecordKey', 'Folded': 'EngineFolded', 'FoldTypes': 'EngineFoldTypes', 'Settled': 'Settled', 'Unset': 'Unset', 'Leave': 'Leave',
    'Shape': 'HabitShape', 'Snapshot': 'EngineSnapshot', 'Walk': 'usize',
    'Proof': 'usize', 'Init': 'usize', 'Signature.Param': 'u32',
    'diag.Source': 'diag::Source', 'diag.List': 'diag::DiagnosticList',
    'diag.Piece': 'diag::Piece', 'TypeInfo': 'checked::Type',
    'C.Expr.Kind': 'checked::ExprKind', 'C.Range': 'checked::RangeLoop',
    'C.CArg': 'checked::ForeignArg', 'C.Mode': 'checked::ParamMode',
    'C.CRecord': 'checked::ForeignRecordId', 'C.CRecord.Member': 'checked::Member',
    'F.Point.Role': 'checked::PointRole', 'C.Export.Param': 'checked::ExportParam',
    'C.Export.Ret': 'checked::ExportRet', 'CType': 'c_table::TypeId',
    'c_header.Table': 'c_table::Table', 'c_header.Function': 'c_table::Function',
    'c_header.FnType': 'c_table::Signature', 'ast.Expr': 'ast::ExprRef',
    'ast.Stmt': 'ast::Ref<ast::Stmt>', 'ast.Pattern.Range': 'ast::PatternRange',
    'ast.For.Range': 'ast::Range', 'ast.For.Each': 'ast::Each', 'ast.Local.Go': 'ast::Go',
    'ast.Match.Arm': 'ast::Arm', '[]const ast.Stmt': 'ast::Stmts',
    '[]const u8': 'String', '[]u8': 'String', '[]const []const u8': 'checked::Run<checked::Text>',
    '[]const *C.Expr': 'checked::ExprRun', '[]*C.Expr': 'checked::ExprRun',
    'i128': 'checked::Int128', '[]Flow': 'checked::Run<checked::Id<EngineFlow>>',
}
for module, prefixes in [('ast', ['ast']), ('checked', ['C', 'F'])]:
    for file in (DEST.parent / module).glob('*.kova'):
        for t in re.findall(r'^pub (?:type|enum|struct) (\w+)', file.read_text(), re.M):
            for prefix in prefixes:
                TYPES.setdefault(prefix + '.' + t, module + '::' + t)


def pascal(text):
    return ''.join(word[:1].upper() + word[1:] for word in re.findall('[a-zA-Z0-9]+', text))


# Stable names disambiguate inline Zig records and file-local homonyms.
PACKETS = {
    'I256': 'EngineI256', 'TypeInfoFieldDefault': 'ObjectRef',
    'FieldTypeAstExprKindPathCall': 'ast::ExprRef', 'FieldTypeCexprKindFunc': 'checked::ExprId',
    **{name: 'Engine' + name for name in (
        'TryAt GuardTry Operand Tests Tested Cond Via Ender CaptureRead Reach '
        'PlaceOrigin WritablePlace Words Unlimited Narrowing Known'
    ).split()},
    'CheckerStateBlock': 'EngineIteratorBlock', 'WriterExit': 'EngineWriterExit',
    'NamedArg1': 'EngineSignature',
    'DeclareArg4': 'EngineDeclareKind', 'GuardLeaveArg2': 'EngineGuardLeave',
    'ChannelKindResult': 'EngineChannelKind', 'EndField': 'checked::Id<EngineEndField>',
    'EndHold': 'EngineEndHold',
    'FallOff': 'FallOff',
    'Said': 'EngineSaid', 'TypeText': 'EngineTypeText', 'Mode': 'checked::Mode',
    'Branches': 'checked::Id<EngineBranches>', 'After': 'NoteAfter',
    'TestRootHead': 'EngineTestHead', 'FieldTypeExitWay': 'EngineExitWay',
    'NoteInLoop': 'EngineInLoop', 'Assigns': 'mut List<ast::ExprRef>',
    'Calls': 'mut ?ast::ExprRef', 'LeadTryResult': 'EngineLeadTry',
    'StatementsPlaceOfResult': 'EnginePlace', 'WrapFixResult': 'EngineWrapFix',
    'BorrowedNarrowedArg5': 'EngineNarrowedBy', 'ResultTextArg1': 'EngineSignature',
    'FieldPathAtResult': 'EngineFieldPath', 'CheckOwnCallResult': 'EngineOwnCall',
    'CalledFnResult': 'EngineCalledFn', 'CallsArgsAloneResult': 'EngineArgsAlone',
    'BorrowFixKindResult': 'EngineBorrowFix', 'OtherModuleArg2': 'EngineLookup',
    'FreedByResult': 'EngineFreedBy',
}
FILE_PACKETS = {
    'operators': {'Range': 'Range', 'Step': 'mut ?Over', 'I256': 'Exact'},
    'exprs': {
        'StdMathCompareOperator': 'EngineComparison', 'Type': 'checked::Type',
        'ConstParts': 'EngineConstParts', 'ConstFormArg3': 'EngineConstContext',
        'FloatBitsArg2': 'EngineFloatBits', 'Order': 'EngineOrder', 'Clash': 'EngineClash',
        'OrderNamedBesideBesideExprArg0': 'mut EngineBeside, _: EngineOrder',
        'Uses': 'EngineUses', 'Write': 'EngineWrite', 'TypeInfoField': 'EngineFieldRef',
    },
    'numeric': {'Set': 'u8', 'Grant': 'EngineGrantKey'},
    'vectors': {'UnaryArg2': 'ast::UnaryOp'},
    'floats': {'Check': 'EngineCheck', 'Widths': 'EngineWidths', 'Failure': 'EngineFailure',
               'U2': 'u8', 'U1': 'u8', 'Value': 'EngineFloatValue'},
    'typed_locals': {'Spelling': 'EngineSpelling', 'Missing': 'EngineMissing',
                     'WrittenTypeResult': 'EngineSpelling'},
    'literal_uses': {'Pending': 'EngineLiteral'},
    'concurrency': {'Reach': 'EngineEndReach'},
    'checker': {'Binding': 'EngineBinding'},
    'loops': {'Pass': 'EnginePass'},
    'moves': {'TypesHolder': 'EngineHolder'},
    'calls': {'NameUses': 'EngineNameUses', 'KeepsViewExprArg0': 'mut EngineKeepsView',
              'FieldTypeAstExprKindMethodCall': 'ast::ExprRef', 'Nearest': 'mut Nearest'},
    'flow': {'ReadAgainNamesExprArg0': 'mut EngineReadAgain'},
    'statements': {'TypeInfoField': 'EngineFieldRef'},
}


def packet(stem, key):
    name = key.removeprefix('Engine').removesuffix('Key')
    return FILE_PACKETS.get(stem, {}).get(name, PACKETS.get(name, key))


# These leaf queries become read-only when filled. A refusal needs mut Engine.
READ_ONLY = {
    'iterators.zig:said', 'statements.zig:literalLength',
    'match.zig:leaves', 'match.zig:fallOff', 'match.zig:armLive',
    'checker.zig:readInPlace', 'checker.zig:mutByRef', 'checker.zig:mutItem',
    'checker.zig:isRun', 'checker.zig:writable', 'checker.zig:placeIn',
    'facts.zig:localMode', 'facts.zig:selectsPlace', 'views.zig:viewTypeIn',
    'written_types.zig:viewType', 'written_types.zig:primitive',
    'statements.zig:isTried', 'match.zig:stmtStart',
             'concurrency.zig:spawnOf', 'concurrency.zig:spawnAt'}


def refresh():
    # Rewrite only generated signatures, never a translated function.
    used = set()
    for dest in DEST.glob('engine_*.kova'):
        stem = dest.stem.removeprefix('engine_')
        if stem == 'keys':
            continue
        text = dest.read_text()
        def update(m):
            signature = m[0].replace('ast::Return', 'ast::Ref<ast::Stmt>')
            # Infos is always c.input.types, not a second table argument.
            signature = re.sub(r'_: EngineInfosKey,\s*|, _: EngineInfosKey', '', signature)
            if m[1] in ('match.zig:fallOff', 'match.zig:leaves', 'match.zig:armLive'):
                signature = re.sub(r'_: checked::Run<u32>,\s*', '', signature)
            if m[1] in ('checker.zig:bodyEnd', 'checker.zig:statements', 'checker.zig:statementsWithPrefix'):
                signature = signature.replace('_: List<checked::Stmt>', '_: mut List<checked::Stmt>')
            signature = re.sub(r'\bFolded\b', 'EngineFolded', signature)
            if stem == 'floats' and m[1] not in ('floats.zig:Widths.width', 'floats.zig:Widths.description'):
                signature = signature.replace('_: EngineWidthsKey', '_: mut EngineWidths')
            if m[1] in ('exprs.zig:findFn', 'calls.zig:moduleFn'):
                signature = signature.replace('?u32!BodyError', '?EngineSignature!BodyError')
            if stem == 'operators':
                signature = signature.replace('?EngineStepKey', 'mut ?Over').replace('EngineI256', 'Exact')
            if stem == 'exprs':
                signature = signature.replace('EngineTkey', 'f64')
                signature = signature.replace('_: EngineBodyFoldsKey', '')
                if m[1] in ('exprs.zig:ConstParts.expression', 'exprs.zig:ConstParts.call'):
                    signature = signature.replace('_: EngineConstPartsKey', '_: mut EngineConstParts')
                if m[1] == 'exprs.zig:fieldDefault':
                    signature = signature.replace('_: ?checked::Type', '_: mut ?checked::Type')
                if m[1] == 'exprs.zig:Uses.expr':
                    signature = signature.replace('_: EngineUsesKey', '_: mut EngineUses')
                if m[1].startswith('exprs.zig:Order.'):
                    signature = signature.replace('checked::Run<?usize>', '[]?usize')
                    signature = signature.replace('checked::Run<usize>!', 'List<usize>!')
                    signature = signature.replace('checked::Run<usize>', '[]usize')
            if m[1] in ('c_callbacks.zig:named', 'functions.zig:funcValue'):
                signature = signature.replace('_: u32', '_: EngineSignature')
            if stem == 'moves':
                # These visitors only carry the checker itself.
                signature = re.sub(r'_: Engine(?:JudgeWithinWithin|OwnsJudgedUnjudged)ExprArg0Key,\s*', '', signature)
                if m[1].startswith('moves.zig:viewBreaks.Uses.'):
                    visitor = 'EngineViewUses' if m[1].endswith('.named') else 'mut EngineViewUses'
                    signature = re.sub(r'EngineViewBreaksUses\w+Arg0Key', visitor, signature)
            if m[1] == 'statements.zig:fieldOfType':
                signature = signature.replace('checked::Run<EngineTypeInfoFieldKey>', 'EngineRecordKey')
            if m[1] == 'calls.zig:literalArgs':
                signature = signature.replace('checked::Run<u32>', 'EngineSignature')
            if stem == 'concurrency':
                signature = re.sub(r'_: List<EngineEndHold(?:Key)?>', '_: mut List<EngineEndHold>', signature)
                signature = signature.replace('_: EngineReach,', '_: EngineEndReach,')
            if m[1] == 'numeric.zig:exampleType':
                signature = signature.replace('engine_example_type(', 'engine_numeric_example_type(')
            if m[1] == 'views.zig:viewTypeIn':
                signature = signature.replace('_: TypeStore, ', '')
            if m[1] == 'written_types.zig:typeAt':
                signature = signature.replace('_: diag::Source', '_: EngineSignature')
            if m[1] == 'places.zig:allMade':
                signature = signature.replace('_: diag::DiagnosticList, ', '')
            if m[1] == 'match.zig:head':
                signature = signature.replace('engine_head(', 'engine_subject_head(')
            if m[1] == 'calls.zig:NameUses.expr':
                signature = signature.replace('_: EngineNameUses', '_: mut EngineNameUses')
            return re.sub(r'Engine\w+Key\b', lambda k: packet(stem, k[0]), signature)
        new = re.sub(r'^// zig: (\S+)\n(?:pub )?fn [^{]+\{\s+return c->unported\("zig:\1"\)', update, text, flags=re.M)
        used.update(re.findall(r'Engine\w+[Kk]ey\b', new))
        if 'diag::' not in new:
            new = new.replace('import kova_selfhost::diag\n', '')
        for tag in READ_ONLY:
            if f'// zig: {tag}\n' in new and f'unported("zig:{tag}")' not in new:
                new = new.replace(f'// zig: {tag}\npub fn (c: mut Engine)->',
                                  f'// zig: {tag}\npub fn (c: Engine).')
        if new != text:
            dest.write_text(new)
    path = DEST / 'callback_abi.kova'
    text = path.read_text()
    path.write_text(re.sub(r'^// [^\n]+\nstruct (Engine\w+[Kk]ey) \{\n    index: u32,\n\}\n*',
                           lambda m: m[0] if m[1] in used else '', text, flags=re.M).rstrip() + '\n')


def translate(ty, slot, keys):
    ty = re.sub(r'@import\("(?:.*/)?(\w+).zig"\)\.', r'\1.', ty)
    ty = re.sub(r'^(?:Checker|tables|habits|written_types|calls|flow|moves)\.', '', ty)
    if ty in TYPES:
        return TYPES[ty]
    if ty.startswith('?'):
        return '?' + translate(ty[1:], slot, keys)
    if ty.startswith('*'):
        target = ty[1:].removeprefix('const ')
        if target in ('C.Expr', 'C.Stmt', 'C.Loc', 'C.Block', 'C.Body', 'C.Local'):
            return TYPES[target] + 'Id'
        if target.startswith('ast.') and target in TYPES and target not in ('ast.Expr', 'ast.Stmt'):
            return 'ast::Ref<' + TYPES[target] + '>'
        return translate(target, slot, keys)
    if ty.startswith('[]'):
        target = ty[2:].removeprefix('const ')
        module = 'ast' if target.lstrip('*').removeprefix('const ').startswith('ast.') else 'checked'
        return module + '::Run<' + translate(target, slot, keys) + '>'
    if ty.startswith('std.ArrayList('):
        return 'List<' + translate(ty[14:-1], slot, keys) + '>'
    if ty.startswith('[2]'):
        return '[2]' + translate(ty[3:], slot, keys)
    if re.fullmatch(r'bool|usize|[ui](8|16|32|64)|f(32|64)', ty):
        return ty
    # A private packet without a store type yet gets its own ordinal, not a
    # borrowed view or an alias of some unrelated type with a similar name.
    name = slot if '{' in ty or ty in ('@This()', 'anytype') else ty
    key = re.sub(r'(?<=[A-Z])[A-Z]+', lambda m: m[0].lower(), 'Engine' + pascal(name) + 'Key')
    keys.setdefault(key, ty)
    return key


def generate():
    current = '\n'.join(p.read_text() for p in DEST.glob('engine_*.kova'))
    tags = set(re.findall(r'^// zig: (\S+)', current, re.M))
    names = set(re.findall(r'\b(engine_\w+)\(', current))
    keys = {}
    total = added = 0
    for src in sources():
        path = src.relative_to(SOURCE) if src.parent != SOURCE.parent else Path(src.name)
        stem = '_'.join(path.with_suffix('').parts)
        dest = DEST / f'engine_{stem}.kova'
        blocks = []
        decls = list(functions(src))
        for scope, params, ret in decls:
            if scope == 'Builder.finishBody.less':
                scope = scope.replace('less', params[1].split('.')[-1] + '.less')
            tag = f'{path}:{scope}'
            if tag in tags:
                continue
            name = 'engine_' + snake(scope.replace('.', '_'))
            if name in names:
                name = 'engine_' + stem + '_' + name[7:]
            assert name not in names, name
            names.add(name)
            args = []
            for i, param in enumerate(params):
                if (stem, param) in [('facts', '*Builder'), ('fact_index', '*Index')]:
                    continue
                value = translate(param, name[7:] + 'Arg' + str(i), keys)
                if value:
                    args.append('_: ' + value)
            result = translate(ret.split('!')[-1], name[7:] + 'Result', keys)
            blocks.append(f'// zig: {tag}\npub fn (c: mut Engine)->{name}({", ".join(args)}) {result}!BodyError {{\n    return c->unported("zig:{tag}")\n}}')
        print(path, len(decls), len(blocks))
        total += len(decls)
        added += len(blocks)
        if not blocks:
            continue
        text = dest.read_text() if dest.exists() else ''
        body = '\n\n'.join(blocks)
        imports = ''.join(f'import kova_selfhost::{m}\n' for m in ['ast','c_table','checked','diag']
                          if m+'::' in body and 'import kova_selfhost::'+m not in text)
        dest.write_text((imports + text).strip() + '\n\n' + body + '\n')
    print('total', total, added)
    if keys:
        with (DEST / 'callback_abi.kova').open('a') as out:
            for name, ty in sorted(keys.items()):
                if f'struct {name} ' not in current:
                    out.write(f'// {" ".join(ty.split())}\nstruct {name} {{\n    index: u32,\n}}\n\n')


if __name__ == '__main__':
    generate()
    refresh()

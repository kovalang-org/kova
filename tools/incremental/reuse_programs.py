"""Programs for reuse.py, made from a description: every kind of function the compiler makes code for, with up to ten
parameters of mixed types (so that some reach the stack), interfaces that share and extend each other, and two modules
of one name. A change to the description is an edit of the program. The modules in `kit/` are in each of them."""
import copy
from pathlib import Path

KIT = Path(__file__).with_name('kit')
FIELD = ('i64', 'i32', 'u8', 'bool', 'String')
PARAMETER = (*FIELD, '?i64', 'S', 'E', 'List<i64>', '?S')
RESULT = ('i64', 'String', 'u8')
# The functions whose parameters vary: an interface's two methods, a generic function, a function passed as a value, a
# closure, an iterator, a task and one that fails, a plain function and a plain method.
FORMS = ('work', 'step', 'generic', 'named', 'closure', 'iterator', 'task', 'failing', 'plain', 'method')


# A description. `S` and `V` are structs and `E` an enum's two variants with fields, as (name, type) lists; each form
# has its parameters. `methods` are those both implementing types have, (name, result) each; the interfaces `Base` and
# `Child`, which extends it, require those they name, in order. `twins` are the modules left::util and right::util.

def described():
    """The program of the written edits."""
    return {
        'S': [('a', 'i64'), ('b', 'String')],
        'V': [('x', 'i64'), ('y', 'i32')],
        'E': [[('n', 'i32'), ('text', 'String')], [('on', 'bool')]],
        **{form: list(zip('pqrstuvw', types)) for form, types in {
            'work': ('i64', 'String', '?i64', 'S', 'u8', 'List<i64>', 'bool', 'i64'),
            'step': ('i32', 'S'), 'generic': ('E', 'i64'), 'named': ('S', '?S'), 'closure': ('i64', 'String', 'E'),
            'iterator': ('i64', 'S'), 'task': ('i64', 'String'), 'failing': ('u8', 'S'), 'plain': ('?S', 'bool'),
            'method': ('i64', 'E')}.items()},
        'methods': [('one', 'i64'), ('two', 'String'), ('three', 'i64'), ('four', 'i64'), ('five', 'u8')],
        'base': ['one', 'two'], 'child': ['three', 'four'],
        'twins': [{'fields': [('t', 'i64')], 'method': 'say', 'limit': 5}, 
                  {'fields': [('t', 'i64')], 'method': 'tell', 'limit': 6}],
        'use': 0, 'number': 1, 'lines': 0,
    }


def random_program(rng):
    def fields(types, least, most, prefix):
        return [(f'{prefix}{i}', rng.choice(types)) for i in range(rng.randint(least, most))]

    methods = [(f'm{i}', rng.choice(RESULT)) for i in range(5)]
    names = rng.sample([name for name, _ in methods], rng.randint(2, 5))
    cut = rng.randint(1, len(names) - 1)
    return {
        'S': fields(FIELD, 1, 5, 'f'), 'V': fields(FIELD[:3], 1, 6, 'v'),
        'E': [fields(FIELD, 1, 3, 'g'), fields(FIELD, 1, 2, 'h')],
        **{form: fields(PARAMETER, 0, 10, 'p') for form in FORMS},
        'methods': methods, 'base': names[:cut], 'child': names[cut:],
        'twins': [{'fields': fields(FIELD, 1, 3, 't'), 'method': method, 'limit': rng.randint(1, 9)}
                  for method in ('say', rng.choice(('say', 'tell')))],
        'use': 0, 'number': rng.randint(1, 9), 'lines': 0,
    }


def random_change(rng, before):
    """A name for a random change to the description, and the changed one."""
    while True:
        d = copy.deepcopy(before)
        what = rng.choice((*FORMS, 'S', 'V', 'E', *['interfaces'] * 6, *['twins'] * 5, 'number', 'lines'))
        if what in ('number', 'lines'):
            how = 'add'
            d[what] += 1
        elif what == 'interfaces':
            how = change_interfaces(rng, d)
        elif what == 'twins':
            how = rng.choice(('use', 'use', 'fields', 'method', 'limit'))
            twin = rng.choice(d['twins'])
            if how == 'use':
                d['use'] ^= 1
            elif how == 'fields':
                how += ' ' + change_fields(rng, twin['fields'], FIELD, 1)
            elif how == 'method':
                twin['method'] = {'say': 'tell', 'tell': 'say'}[twin['method']]
            else:
                twin['limit'] += 1
        else:
            fields = rng.choice(d['E']) if what == 'E' else d[what]
            types = PARAMETER if what in FORMS else FIELD[:3] if what == 'V' else FIELD
            how = change_fields(rng, fields, types, 0 if what in FORMS else 1)
        if d != before:
            return f'{what} {how}', d


def change_fields(rng, fields, types, least):
    how = rng.choice(('add', 'drop', 'retype', 'swap', 'rename'))
    fresh = next(f'z{i}' for i in range(99) if f'z{i}' not in dict(fields))
    if how == 'add':
        fields.insert(rng.randint(0, len(fields)), (fresh, rng.choice(types)))
    elif how == 'drop' and len(fields) > least:
        fields.pop(rng.randrange(len(fields)))
    elif how == 'swap' and len(fields) > 1:
        i, j = rng.sample(range(len(fields)), 2)
        fields[i], fields[j] = fields[j], fields[i]
    elif fields and how in ('retype', 'rename'):
        i = rng.randrange(len(fields))
        name, kind = fields[i]
        fields[i] = (name, rng.choice(types)) if how == 'retype' else (fresh, kind)
    return how


def change_interfaces(rng, d):
    how = rng.choice(('add', 'drop', 'shuffle', 'exchange', 'across', 'retype'))
    one, other = rng.sample((d['base'], d['child']), 2)
    spare = [name for name, _ in d['methods'] if name not in one + other]
    if how == 'add' and spare:
        one.insert(rng.randint(0, len(one)), rng.choice(spare))
    elif how == 'drop' and len(one) > 1:
        one.pop(rng.randrange(len(one)))
    elif how == 'shuffle':
        rng.shuffle(one)
    elif how == 'exchange':
        d['base'], d['child'] = d['child'], d['base']
    elif how == 'across' and len(one) > 1:
        other.insert(0, one.pop(rng.randrange(len(one))))
    elif how == 'retype':
        i = rng.randrange(len(d['methods']))
        d['methods'][i] = (d['methods'][i][0], rng.choice(RESULT))
    return how


def written(kind):
    """A type as a module other than `types` writes it."""
    return {'S': 'types::S', '?S': '?types::S', 'E': 'types::E'}.get(kind, kind)


def parameters(form):
    return ', '.join(f'{name}: {written(kind)}' for name, kind in form)


def shown(form):
    """An interpolation of each parameter; a map or list of them needs nothing more."""
    how = {'?i64': '{} ?? -1', '?S': '{} == null'}
    return ' '.join('${' + how.get(kind, '{}').format(name) + '}' for name, kind in form)


def block(head, *lines):
    return head + ' {\n' + ''.join(f'    {line}\n' for line in lines) + '}\n'


class Writer:
    def __init__(self, d):
        self.d = d

    def value(self, kind, k):
        n = (k * 7 + 3) % 50
        if kind in ('S', '?S'):
            return self.struct('types::S', self.d['S'], k)
        if kind == 'E':
            i = k % 3
            return 'types::E.' + ('None' if i == 2 else self.struct(('Left', 'Right')[i], self.d['E'][i], k))
        return {'bool': str(n % 2 == 1).lower(), 'String': f'"s{n}"', 'List<i64>': f'List<i64>.from([{n}, {n + 1}])'}.get(kind, str(n + 1))

    def struct(self, name, fields, k):
        return name + '{ ' + ', '.join(f'{f}: {self.value(kind, k + i)}' for i, (f, kind) in enumerate(fields)) + ' }'

    def arguments(self, form, k):
        return ', '.join(self.value(kind, k + i) for i, (_, kind) in enumerate(self.d[form]))

    def types(self):
        d = self.d
        fields = lambda own, indent: [f'{indent}{name}: {kind},' for name, kind in own]  # noqa: E731
        first = d['V'][0][0]
        return '\n'.join((
            'import std\n',
            block('pub struct S implements std::Equality, std::Hash', *fields(d['S'], 'pub ')),
            block('pub enum E implements std::Equality', 'Left {', *fields(d['E'][0], '    '), '},',
                  'Right {', *fields(d['E'][1], '    '), '},', 'None,'),
            block('pub struct V', *fields(d['V'], 'pub ')),
            block('pub fn (a: V) + (b: V) V', f'if a.{first} == b.{first} {{', '    return a', '}',
                  'return ' + self.struct('V', d['V'], 3))))

    def jobs(self):
        d = self.d
        work, step = parameters(d['work']), parameters(d['step'])
        out = ['import kit::types\n', *['//'] * d['lines'],
               block('pub interface Job', f'fn (j: Self).work({work}) String', f'fn (j: mut Self)->step({step}) types::S')]
        for name, field in (('One', 'i64'), ('Two', 'types::S')):
            out += [block(f'pub struct {name} implements Job', f'pub a: {field},', 'pub steps: i64 = 0,'),
                    block(f'pub fn (j: {name}).work({work}) String',
                          f'return "{name} ${{j.a}} ${{j.steps}} {shown(d["work"])}"'),
                    block(f'pub fn (j: mut {name})->step({step}) types::S', f'let seen = "{shown(d["step"])}"',
                          'j.steps += i64(seen.len())', 'return ' + self.value('S', 3))]
        out += [block('pub fn ask(j: Job) String', f'return j.work({self.arguments("work", 1)})'),
                block('pub fn step(j: mut Job) types::S', f'return j->step({self.arguments("step", 2)})'),
                block('pub fn via<T: Job>(j: T, _: List<T>) String', f'return j.work({self.arguments("work", 4)})'),
                block(f'pub fn keep<T>(all: mut List<T>, x: own T, {parameters(d["generic"])}) String'.replace(', )', ')'),
                      'all->push(own x)', f'return "${{all.len()}} {shown(d["generic"])}"')]
        return '\n'.join(out)

    def ways(self):
        """Two interfaces, two types that have all the methods, and calls through each."""
        d = self.d
        results = dict(d['methods'])
        numbers = {name: i for i, (name, _) in enumerate(d['methods'])}
        call = lambda names: ' '.join(f'${{x.{name}({numbers[name] + 1})}}' for name in names)  # noqa: E731
        every = [*d['base'], *d['child']]
        out = []
        for head, names in (('Base', d['base']), ('Child extends Base', d['child'])):
            out.append(block('pub interface ' + head, *(f'fn (x: Self).{name}(k: i64) {results[name]}' for name in names)))
        for k, kind in enumerate('PQ'):
            out.append(block(f'pub struct {kind} implements Child', 'pub a: i64,'))
            for name, result in d['methods']:
                value = {'i64': f'x.a * {k + 2} + k + {numbers[name]}', 'String': f'"{kind} {name} ${{x.a}} ${{k}}"',
                         'u8': f'u8((x.a + k) % 50) + {numbers[name]}'}[result]
                out.append(block(f'pub fn (x: {kind}).{name}(k: i64) {result}', 'return ' + value))
        out += [block('fn base(x: Base) String', f'return "{call(d["base"])}"'),
                block('fn child(x: Child) String', f'return "{call(every)} ${{base(x)}}"'),
                block('fn each<T: Child>(x: T, _: List<T>) String', f'return "{call(every)} ${{child(x)}}"'),
                block('pub fn all() String', 'let ps = List<P>.new()', 'let qs = List<Q>.new()',
                      'return "${child(P{ a: 1 })} ${child(Q{ a: 2 })} ${each(P{ a: 3 }, ps)} ${each(Q{ a: 4 }, qs)}"')]
        return '\n'.join(out)

    def uses(self):
        d = self.d
        types = {form: ', '.join(written(kind) for _, kind in d[form]) for form in FORMS}
        let = lambda form, p, k: [f'let {p}{i}: {written(kind)} = {self.value(kind, k + i)}'  # noqa: E731
                                  for i, (_, kind) in enumerate(d[form])]
        spawn = lambda form, p: ', '.join(f'{p}{i}' for i in range(len(d[form])))  # noqa: E731
        keep = self.arguments('generic', 1)
        return '\n'.join((
            'import std\nimport kit::jobs\nimport kit::types\n',
            block(f'pub fn named({parameters(d["named"])}) String', f'return "{shown(d["named"])}"'),
            block(f'fn apply(f: fn({types["named"]}) String) String', f'return f({self.arguments("named", 5)})'),
            block(f'fn run(f: fn({types["closure"]}) String) String', f'return f({self.arguments("closure", 6)})'),
            block('fn closed(s: types::S, n: i64) String', f'return run(fn({parameters(d["closure"])}) String {{',
                  f'    return "${{s}} ${{n}} {shown(d["closure"])}"', '})'),
            block(f'iterator walk({parameters(d["iterator"])}) types::S', f'let n: usize = "{shown(d["iterator"])}".len()',
                  'for _ in 0..<(n % 3 + 1) {', f'    yield {self.value("S", 7)}', '}'),
            block('fn walked() String', 'var out = ""', f'for s in walk({self.arguments("iterator", 8)}) {{',
                  '    out->append("${s};")', '}', 'return out'),
            block(f'fn task({parameters(d["task"])}) String', f'return "{shown(d["task"])}"'),
            block('enum Bad implements std::Error', 'Bad,'),
            block(f'fn failing({parameters(d["failing"])}) String!Bad', f'let text = "{shown(d["failing"])}"',
                  'if text.len() == 9999 {', '    return Bad.Bad', '}', 'return text'),
            block('fn tasks(cpu: std::Cpu) String', *let('task', 'x', 9), *let('failing', 'y', 3), 'let a: String',
                  'let b: String!Bad', 'taskgroup (cpu) {', f'    a = spawn task({spawn("task", "x")})',
                  f'    b = spawn failing({spawn("failing", "y")})', '}', 'if b.error != null {', '    return "failed"', '}',
                  'return "${a} ${b}"'),
            block(f'fn plain({parameters(d["plain"])}) String', f'return "{shown(d["plain"])}"'),
            block('struct Pack', 's: types::S,', 'e: types::E,'),
            block(f'fn (b: Pack).method({parameters(d["method"])}) String', f'return "${{b}} {shown(d["method"])}"'),
            block('fn rest() String', f'let b = Pack{{ s: {self.value("S", 2)}, e: {self.value("E", 2)} }}',
                  'var m = Map<types::S, types::E>.new()', f'm->put({self.value("S", 1)}, {self.value("E", 1)})',
                  f'm->put({self.value("S", 2)}, {self.value("E", 0)})',
                  f'let same: bool = m.get({self.value("S", 1)}) == {self.value("E", 1)}',
                  'var xs = List<types::S>.new()',
                  f'let kept: String = jobs::keep(mut xs, {self.value("S", 4)}{", " + keep if keep else ""})',
                  'let copy: List<types::S> = xs.clone()',
                  f'let sum: types::V = {self.struct("types::V", d["V"], 1)} + {self.struct("types::V", d["V"], 2)}',
                  f'return "${{plain({self.arguments("plain", 3)})}} ${{b.method({self.arguments("method", 4)})}} '
                  f'${{m}} ${{same}} ${{kept}} ${{copy == xs}} ${{sum}} {d["number"]}"'),
            block('pub fn all(cpu: std::Cpu) String', f'var one = jobs::One{{ a: {d["number"]}, .. }}',
                  f'var two = jobs::Two{{ a: {self.value("S", 5)}, .. }}', 'let ones = List<jobs::One>.new()',
                  'let twos = List<jobs::Two>.new()', 'let steps = "${jobs::step(mut one)} ${jobs::step(mut two)}"',
                  'let asked = "${jobs::ask(one)} ${jobs::ask(two)} ${jobs::via(one, ones)} ${jobs::via(two, twos)}"',
                  f'return "${{steps}} ${{asked}} ${{apply(named)}} ${{closed({self.value("S", 1)}, 4)}} ${{walked()}} '
                  '${tasks(cpu)} ${rest()}"')))

    def twins(self):
        for name, twin in zip(('left', 'right'), self.d['twins']):
            yield f'src/{name}/util/util.kova', '\n'.join((
                f'import std\n\npub const LIMIT: i64 = {twin["limit"]}\n',
                block('pub struct S implements std::Equality', *(f'pub {f}: {kind},' for f, kind in twin['fields'])),
                block('pub fn make() S', 'return ' + self.struct('S', twin['fields'], 0)),
                block(f'pub fn (s: S).{twin["method"]}(k: i64) String', f'return "{name} ${{s}} ${{k}}"')))
        yield 'src/holder/holder.kova', '\n'.join((
            f'import kit::{("left", "right")[self.d["use"]]}::util\n',
            block('pub struct Holder', 'pub s: util::S,', 'pub n: ?i64 = null,'),
            block('pub fn get() util::S', 'return util::make()'),
            block('pub fn hold_it() Holder', 'return Holder{ s: get(), .. }'),
            block('pub fn most() i64', 'return util::LIMIT')))
        yield 'src/far/far.kova', 'import kit::holder\n\n' + block(
            'pub fn all() String', 'let same: bool = holder::get() == holder::hold_it().s',
            'return "${holder::get().say(3)} ${holder::hold_it()} ${same} ${holder::most()}"')


def sources(d, *, c=False):
    """The program's files by path; with `c`, it calls C too, and its executable needs the system's linker."""
    w = Writer(d)
    parts = ['both::all()', 'far::all()', 'notes::all()', 'sites::all(cpu)', 'top::all()', 'uses::all(cpu)',
             'ways::largest(first, 2)', *(['native::all()'] if c else [])]
    imports = ''.join(f'import kit::{part.partition("::")[0]}\n' for part in sorted(parts))
    every = 'pub fn every(cpu: std::Cpu) String'
    files = {str(path.relative_to(KIT)): path.read_text() for path in sorted(KIT.rglob('*'))
             if path.is_file() and (c or path.name not in ('c.h', 'native.kova'))}
    return files | dict(w.twins()) | {
        'src/types/types.kova': w.types(), 'src/jobs/jobs.kova': w.jobs(), 'src/both/both.kova': w.ways(),
        'src/uses/uses.kova': w.uses(),
        'src/whole/whole.kova': f'import std\n{imports}\n' + block(
            every, 'let first: i64 = 1', 'var out = ""', *(f'out->append("${{{part}}}\\n")' for part in parts), 'return out'),
        'src/whole/whole.test.kova': 'import std\nimport std::testing\n\n' + block(
            'test "every" (io: std::Io)', 'let cpu = io.cpu()', 'testing::expect(every(cpu).len() != 0)'),
        'src/main.kova': 'import std\nimport std::stdout\nimport kit::whole\n\n' + block(
            'fn main(io: std::Io) !std::IoError', 'let cpu = io.cpu()', 'try stdout::print(whole::every(cpu), io)'),
    }

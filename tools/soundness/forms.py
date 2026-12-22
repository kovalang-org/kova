#!/usr/bin/env python3
"""Which expression forms the generator writes in which place: receiver, argument, index, subject and so on.

    forms.py [--count N] [--floor N]     the pairs of form and place written less often than the floor, by place

A hole in the checker is often one form in one place (a record literal as the receiver in a loop's header), and a generator that
never writes it finds nothing for ever. `constructs.py` counts statements; this counts what stands inside them, as written.
"""
import argparse
import collections
import re

import state_gen

TOKEN = re.compile(r'\s*("(?:\$\{[^}]*\}|[^"])*"|\d[\w.]*(?<!\.)|[A-Za-z_]\w*(?:::\w+)*|\.\.<|\.\.=?|->|[-+*/&|^]%|<<|>>|[=!<>]=|&&|\|\||\?\?|[-+*/%&|^]=|.)')
LEVELS = [{'??'}, {'||'}, {'&&'}, {'==', '!=', '<', '>', '<=', '>='}, {'+', '-', '+%', '-%', '|', '^', '&', '<<', '>>'}, {'*', '/', '%', '*%'}]
KIND = {0: '`??`', 1: 'logic', 2: 'logic', 3: 'comparison', 4: 'arithmetic', 5: 'arithmetic'}
FORMS = ['name', 'field', 'item', 'slice', 'text', 'text with a value', 'number', 'null', 'constant', 'call', 'method call', '`->` call', 'record literal', 'variant literal', 'array literal',
         '`??`', 'arithmetic', 'comparison', 'logic', 'not or minus', '`own`', '`mut`', '`try`', 'anonymous function']


class Text:
    def __init__(self, line, count):
        self.t, self.i, self.count = [m for m in TOKEN.findall(line)], 0, count

    def peek(self):
        return self.t[self.i] if self.i < len(self.t) else ''

    def next(self):
        self.i += 1
        return self.t[self.i - 1]

    def eat(self, word):
        if self.peek() == word:
            self.i += 1
            return True
        return False

    def need(self, word):
        if not self.eat(word):
            raise ValueError(f'{word!r} wanted at {self.i} of {self.t}')

    def seen(self, form, place):
        self.count[form, place] += 1
        return form

    def value(self, place, brace=True):
        return self.seen(self.level(0, brace), place)

    def level(self, n, brace):
        if n == len(LEVELS):
            return self.prefix(brace)
        left = self.level(n + 1, brace)
        while self.peek() in LEVELS[n]:
            self.next()
            place = 'operand of `??`' if n == 0 else 'operand of logic' if n < 3 else 'compared' if n == 3 else 'operand'
            self.seen(left, 'left of `??`' if n == 0 else place)
            self.seen(self.level(n + 1, brace), 'right of `??`' if n == 0 else place)
            left = KIND[n]
        return left

    def prefix(self, brace):
        for word in ('own', 'mut', 'try'):
            if self.eat(word):
                self.seen(self.prefix(brace), f'`{word}` of')
                return f'`{word}`'
        if self.peek() in ('!', '-', '~'):
            self.next()
            self.seen(self.prefix(brace), 'operand')
            return 'not or minus'
        return self.postfix(brace)

    def arguments(self, place, end=')'):
        while not self.eat(end):
            self.value(place)
            self.eat(',')

    def postfix(self, brace):
        w = self.next()
        if w == '(':
            form = self.level(0, True)
            self.need(')')
        elif w[0] == '"':
            form = 'text'
            for piece in re.findall(r'\$\{([^}]*)\}', w):
                form = 'text with a value'
                Text(piece, self.count).value('in a text')
        elif w[0].isdigit():
            form = 'number'
        elif w == '[':
            self.arguments('item of an array', ']')
            form = 'array literal'
        elif w == 'null':
            form = 'null'
        elif w == 'fn':
            while self.peek() != '{':
                self.next()
            self.need('{')
            self.need('return')
            self.value('`return` of a function value')
            self.need('}')
            return 'anonymous function'
        elif w[0].isalpha() or w == '_':
            if self.peek() == '<' and w.split('::')[-1][0].isupper():  # type arguments
                depth = 0
                while True:
                    t = self.next()
                    depth += (t == '<') - (t == '>') - 2 * (t == '>>')
                    if depth <= 0:
                        break
            form = 'constant' if w.isupper() and len(w) > 1 else 'type' if w.split('::')[-1][0].isupper() else 'name'
        else:
            raise ValueError(f'{w!r} at {self.i} of {self.t}')
        while True:
            p = self.peek()
            if p == '(':
                self.next()
                if form not in ('name', 'type'):
                    self.seen(form, 'called')
                self.arguments('argument')
                form = 'call'
            elif p == '[':
                self.next()
                at = self.i
                part = None if self.peek().startswith('..') else self.level(0, True)
                if self.peek().startswith('..'):
                    self.next()
                    if part:
                        self.seen(part, 'bound of a slice')
                    if self.peek() != ']':
                        self.value('bound of a slice')
                    self.seen(form, 'object of a slice')
                    form = 'slice'
                else:
                    self.seen(part, 'index')
                    self.seen(form, 'object of an index')
                    form = 'item'
                self.need(']')
            elif p in ('.', '->'):
                self.next()
                name = self.next()
                if self.peek() == '(':
                    self.next()
                    if form != 'type':
                        self.seen(form, 'receiver' if p == '.' else '`->` receiver')
                    self.arguments('argument')
                    form = 'call' if form == 'type' else 'method call' if p == '.' else '`->` call'
                elif form == 'type':
                    form = 'constant'
                    if name[0].isupper() and self.peek() == '{' and brace_opens(self):
                        form = 'variant literal'
                        self.fields()
                else:
                    self.seen(form, 'object of a field')
                    form = 'field'
            elif p == '{' and form == 'type' and brace_opens(self):
                self.fields()
                form = 'record literal'
            else:
                return form

    def fields(self):
        self.need('{')
        while not self.eat('}'):
            if self.eat('..'):
                continue
            self.next()
            self.need(':')
            self.value('field of a literal')
            self.eat(',')


def brace_opens(text):
    return text.i + 2 < len(text.t) and text.t[text.i + 2] == ':'


ASSIGN = {'=', '+=', '-=', '*=', '/=', '%=', '|=', '&=', '^='}


def statement(line, count):
    """The expressions of one line, each with its place."""
    line = line.strip()
    if not line or line == '}' or line.endswith('=> {}'):
        return
    if line.endswith('{'):
        line = line[:-1].rstrip()
        head = Text(line, count)
        if line.endswith('=>'):
            return
        if head.eat('} else') or head.eat('else'):
            return
        w = head.next() if head.peek() in ('if', 'for', 'match', 'lock', 'hold', 'taskgroup') else ''
        if w in ('if', 'match', 'hold'):
            head.value({'if': 'condition', 'match': '`match` subject', 'hold': '`hold` subject'}[w])
        elif w == 'lock':
            head.eat('mut')
            head.value('`lock` subject')
        elif w == 'for':
            if head.eat('let'):
                while head.next() != '=':
                    pass
                head.value('`for let` value')
            elif ' in ' in line:
                while head.next() != 'in':
                    pass
                if (m := re.search(r' in (\(?)([^"]*?)\.\.[<=]?(.*?)(\)\.reversed\(\))?$', line)) and '[' not in m[2]:
                    for part in (m[2], m[3]):
                        Text(part, count).value('bound of a loop')
                else:
                    head.eat('mut')
                    head.value('`for` subject')
            elif head.peek():
                head.value('condition')
        return
    t = Text(line, count)
    first = t.peek()
    if first in ('break', 'continue', 'panic'):
        return
    if first in ('return', 'yield'):
        t.next()
        if t.peek():
            t.value(f'`{first}`')
        return
    if first == 'spawn':
        t.next()
        t.value('`spawn`')
        return
    if first in ('let', 'var'):
        if ' = ' not in line:
            return
        t.next(); t.next(); t.next()
        while t.peek() != '=':
            t.next()
        t.next()
        place = f'`{first}` value'
    else:
        form = t.level(0, True)
        if not t.peek():
            return
        if t.eat('.'):
            t.need('*')
            form = 'whole'
        else:
            t.seen(form, 'assigned to')
        if t.next() not in ASSIGN:
            raise ValueError(f'no assignment: {line}')
        place = 'assigned value'
    if t.t[t.i:t.i + 2] == ['try', 'spawn']:
        t.next()
    if t.eat('spawn'):
        place = '`spawn`'
    t.value(place)
    if t.peek():
        raise ValueError(f'left over: {t.t[t.i:]} of {line}')


def count_forms(text, count):
    """How many lines could not be read."""
    bad = 0
    for line in text.split('\n')[1:]:
        try:
            statement(line, count)
        except (ValueError, IndexError) as e:
            bad += 1
            count['UNREAD', f'{type(e).__name__}: {line.strip()[:160]}'] += 1
    return bad


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--count', type=int, default=20000)
    p.add_argument('--seed', type=int, default=1)
    p.add_argument('--floor', type=int, default=5)
    args = p.parse_args()
    from state_fuzz import text_of, Random
    count, r, unread = collections.Counter(), Random(args.seed), 0
    for _ in range(args.count):
        unread += count_forms(text_of(state_gen.tidy(state_gen.Gen(r).function()), 'walk', test=False), count)
    lines = [k[1] for k in count if k[0] == 'UNREAD']
    print(f'{args.count} functions, {unread} lines not read' + ''.join(f'\n  {l}' for l in lines[:12]))
    places = sorted({p for f, p in count if f != 'UNREAD'})
    for place in places:
        some = {f: count[f, place] for f in FORMS}
        print(f'{place}, {sum(some.values())}: never: ' + (', '.join(f for f in FORMS if not some[f]) or '-') + '; few: ' + (', '.join(f'{f} {n}' for f, n in some.items() if 0 < n < args.floor) or '-'))


if __name__ == '__main__':
    main()

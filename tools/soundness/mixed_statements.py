"""Random functions of many statements: writes, containers, locks, tasks, anonymous functions and iterators meet in them.

Each function changes places of a `Nest<T>` (structs of structs, `?T`, `??T`, arrays, lists, a map) and of locals. The generator runs a model of
it for six values of k, so every value is known; what the function gives, all it can reach and the order of its `hold` drops are compared, after
the stack is overwritten. An owned function is written twice, generic (even numbers) and with the type written out (odd ones), from one model. A
`plain` one, where a view is a copy that later writes don't reach, exists only written out."""
import functools
import random
import re

from mixed_area import Area, Function, indent

KS = 6
PAY = {'num': 'u64', 'text': 'String', 'list': 'List<u64>', 'one': 'One', 'big': 'Big', 'nine': 'Nine', 'flat': 'Flat', 'dots': 'Dots', 'arr': '[5]u64', 'row': '[2]Flat',
       'rec': 'Rec', 'shape': 'Shape', 'named': 'Named'}
PLAIN = {'num', 'one', 'big', 'nine', 'flat', 'dots', 'arr', 'row'}
FIELDS = {'D': [('a', 'T'), ('b', 'T'), ('n', 'N')], 'W': [('d', 'D'), ('q', 'O'), ('o', 'OD'), ('w', 'OO'), ('p', 'A'), ('r', 'AO'), ('n', 'N')],
          'E': [('d', 'D'), ('q', 'O'), ('o', 'OD'), ('w', 'OO'), ('n', 'N')],
          'H': [('g', 'W'), ('h', 'W'), ('xs', 'L'), ('os', 'LO'), ('ds', 'LD'), ('m', 'M'), ('n', 'N')]}
ITEM = {'A': 'T', 'AO': 'O', 'L': 'T', 'LO': 'O', 'LD': 'D', 'M': 'T'}
INNER = {'O': 'T', 'OD': 'D', 'OO': 'O'}
TYPE = {'T': '§T', 'N': 'u64', 'O': '?§T', 'OO': '??§T', 'D': 'Duo<§T>', 'OD': '?Duo<§T>', 'W': 'Wide<§T>', 'E': 'Held<§T>', 'H': 'Nest<§T>', 'A': '[2]§T', 'AO': '[2]?§T',
        'L': 'List<§T>', 'LO': 'List<?§T>', 'LD': 'List<Duo<§T>>', 'M': 'Map<u64, §T>'}
HOLD = {'text', 'named'}  # a struct can hold views of these, not of arrays or lists
OWN = {'L', 'LO', 'LD', 'M', 'H'}  # owned whatever T is
MUTEX = {'mt': 'T', 'mq': 'O', 'mw': 'W', 'rd': 'D', 'ml': 'L'}

KIT = '''import std
import std::mem
import std::ptr
import std::testing
import mixed::gates

enum Fail implements std::Error {
    Bad,
}

struct Rec {
    at: [3]u64,
    name: String,
}

struct Flat {
    n: u64,
    at: [4]u64,
}

struct Big {
    a: u64,
    b: u64,
    c: u64,
    d: u64,
    e: u64,
    f: u64,
}

enum Shape {
    Grid {
        at: [2]u64,
        name: String,
    },
    Dot {
        n: u64,
    },
}

enum Dots {
    Many {
        at: [2]u64,
        n: u64,
    },
    One {
        n: u64,
    },
}

fn num_of(s: String) u64 {
    var n: u64 = 0
    for b in s.bytes() {
        if b < '0' || b > '9' {
            return 555555
        }
        n = n * 10 + u64(b - '0')
    }
    return n
}

fn id_rec(_: u64, x: Rec) u64 {
    let n = x.at[0]
    if x.at[1] != n + 1 || x.at[2] != n + 2 || num_of(x.name) != n {
        return 666666
    }
    return n
}

fn id_flat(_: u64, x: Flat) u64 {
    if x.at[0] != x.n || x.at[1] != x.n + 1 || x.at[2] != x.n + 2 || x.at[3] != x.n + 3 {
        return 666666
    }
    return x.n
}

fn id_big(_: u64, x: Big) u64 {
    if x.b != x.a + 1 || x.c != x.a + 2 || x.d != x.a + 3 || x.e != x.a + 4 || x.f != x.a + 5 {
        return 666666
    }
    return x.a
}

fn id_shape(_: u64, x: Shape) u64 {
    match x {
        Shape.Grid => {
            if x.at[1] != x.at[0] + 1 || num_of(x.name) != x.at[0] {
                return 666666
            }
            return x.at[0]
        }
        Shape.Dot => return x.n
    }
}

fn id_text(_: u64, x: String) u64 {
    return num_of(x)
}

fn id_arr(_: u64, x: [5]u64) u64 {
    for i, n in x {
        if n != x[0] + u64(i) {
            return 666666
        }
    }
    return x[0]
}

fn id_list(_: u64, x: List<u64>) u64 {
    if x.len() != 3 || x[1] != x[0] + 1 || x[2] != x[0] + 2 {
        return 666666
    }
    return x[0]
}

fn id_num(_: u64, x: u64) u64 {
    return x
}

fn id_dots(_: u64, x: Dots) u64 {
    match x {
        Dots.Many => {
            if x.at[1] != x.at[0] + 1 || x.n != x.at[0] + 2 {
                return 666666
            }
            return x.at[0]
        }
        Dots.One => return x.n
    }
}

fn id_row(_: u64, x: [2]Flat) u64 {
    if id_flat(0, x[1]) != id_flat(0, x[0]) + 1 {
        return 666666
    }
    return id_flat(0, x[0])
}


struct One {
    n: u64,
}

struct Named {
    n: u64,
    name: String,
}

struct Nine {
    a: Big,
    x: u64,
    y: u64,
    z: u64,
}

fn id_one(_: u64, x: One) u64 {
    return x.n
}

fn id_named(_: u64, x: Named) u64 {
    if num_of(x.name) != x.n {
        return 666666
    }
    return x.n
}

fn id_nine(_: u64, x: Nine) u64 {
    if x.x != x.a.a + 6 || x.y != x.a.a + 7 || x.z != x.a.a + 8 {
        return 666666
    }
    return id_big(0, x.a)
}

fn mk_one(n: u64) One {
    return One{ n: n }
}

fn mk_named(n: u64) Named {
    return Named{ n: n, name: mk_text(n) }
}

fn mk_nine(n: u64) Nine {
    return Nine{ a: mk_big(n), x: n + 6, y: n + 7, z: n + 8 }
}

struct Duo<T> {
    a: T,
    b: T,
    n: u64,
}

struct Wide<T> {
    d: Duo<T>,
    q: ?T,
    o: ?Duo<T>,
    w: ??T,
    p: [2]T,
    r: [2]?T,
    n: u64,
}

// Only ever a struct of views: not accepted where a field is an array, a list or a map.
struct Held<T> {
    d: Duo<T>,
    q: ?T,
    o: ?Duo<T>,
    w: ??T,
    n: u64,
}

struct Nest<T> {
    g: Wide<T>,
    h: Wide<T>,
    xs: List<T>,
    os: List<?T>,
    ds: List<Duo<T>>,
    m: Map<u64, T>,
    n: u64,
}

struct Room<T> {
    mt: std::Mutex<T>,
    mq: std::Mutex<?T>,
    mw: std::Mutex<Wide<T>>,
    rd: std::ReadWriteMutex<Duo<T>>,
    ml: std::Mutex<List<T>>,
}

fn mix(t: u64, v: u64) u64 {
    return (t * 31 + v) % 1000003
}

fn mk_dots(n: u64) Dots {
    if n % 3 == 0 {
        return Dots.One{ n: n }
    }
    return Dots.Many{ at: [n, n + 1], n: n + 2 }
}

fn mk_row(n: u64) [2]Flat {
    return [mk_flat(n), mk_flat(n + 1)]
}

fn mk_rec(n: u64) Rec {
    return Rec{ at: [n, n + 1, n + 2], name: "${n}" }
}

fn mk_flat(n: u64) Flat {
    return Flat{ n: n, at: [n, n + 1, n + 2, n + 3] }
}

fn mk_big(n: u64) Big {
    return Big{ a: n, b: n + 1, c: n + 2, d: n + 3, e: n + 4, f: n + 5 }
}

fn mk_shape(n: u64) Shape {
    if n % 3 == 0 {
        return Shape.Dot{ n: n }
    }
    return Shape.Grid{ at: [n, n + 1], name: "${n}" }
}

fn mk_text(n: u64) String {
    return "${n}"
}

fn mk_arr(n: u64) [5]u64 {
    return [n, n + 1, n + 2, n + 3, n + 4]
}

fn mk_list(n: u64) List<u64> {
    return List<u64>.from([n, n + 1, n + 2])
}

fn mk_num(n: u64) u64 {
    return n
}

fn on(k: u64, i: u64) bool {
    return (k * 7 + i * 5 + k * i) % 3 == 0
}

// Overwrites the stack that a call before it used.
fn stir(n: u64) u64 {
    let xs = [160]u64.filled(n + 777777)
    var sum: u64 = 0
    for x in xs {
        sum = (sum + x) % 1000003
    }
    if sum == 4 {
        panic("no")
    }
    return sum
}

fn look<X>(x: X) X in x {
    return x
}

fn slot<X>(x: mut X) mut X in x {
    return x
}

fn some<X>(x: X, yes: bool) ?X in x {
    if yes {
        return x
    }
    return null
}

fn may<X>(x: X, yes: bool) X!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

fn thru<X>(x: own X) X {
    return x
}

fn osome<X>(x: own X, yes: bool) ?X {
    if yes {
        return x
    }
    return null
}

// `some` and `osome` of a `?X`. Kova may know that it isn't null where the model doesn't: `X` would be the type inside, and their null the inner one.
fn some_of<X>(x: ?X, yes: bool) ??X in x {
    if yes {
        return x
    }
    return null
}

fn osome_of<X>(x: own ?X, yes: bool) ??X {
    if yes {
        return x
    }
    return null
}

fn omay<X>(x: own X, yes: bool) X!Fail {
    if yes {
        return x
    }
    return Fail.Bad
}

fn dup<X: std::Clone>(x: X) X {
    return x.clone()
}

fn make<X>(f: fn() X) X {
    return f()
}

fn upd<X>(x: mut X, f: fn(mut X)) {
    f(mut x)
}

fn read<X>(x: X, f: fn(X) u64) u64 {
    return f(x)
}

fn pick<X>(x: X, y: u64) X in x {
    if y == 9999999 {
        panic("no")
    }
    return x
}

fn put<X>(x: mut X, y: own X) {
    x.* = own y
}

fn trade<X>(x: mut X, y: own X) X {
    let old: X = mem::replace(mut x, own y)
    return old
}

fn duo<T>(a: own T, b: own T, n: u64) Duo<T> {
    return Duo<T>{ a: own a, b: own b, n: n }
}

fn redo<T: std::Clone>(_: u64, x: Duo<T>, y: T, yes: bool) Duo<T> {
    var out: Duo<T> = x.clone()
    if yes {
        out.a = y.clone()
    } else {
        out.b = out.a.clone()
    }
    out.n += 1
    return out
}

fn rewide<T: std::Clone>(_: u64, x: Wide<T>, y: Duo<T>, yes: bool) Wide<T> {
    var out: Wide<T> = x.clone()
    out.d = y.clone()
    if yes {
        out.q = x.d.b.clone()
        out.p = [x.p[1].clone(), y.a.clone()]
    } else {
        out.o = y.clone()
        out.r[0] = x.q.clone()
    }
    out.n = x.n + y.n
    return out
}

#also_mut
fn (x: Duo<T>).nth(yes: bool) T in x {
    if yes {
        return x.a
    }
    return x.b
}

#also_mut
fn (x: Wide<T>).duo() Duo<T> in x {
    return x.d
}

#also_mut
fn (x: Wide<T>).any(yes: bool) T in x {
    if yes {
        return x.p[1]
    }
    return x.d.b
}

fn (x: Wide<T>).maybe(yes: bool) ?T in x {
    if yes {
        return x.d.a
    }
    return x.q
}

#also_mut
fn (b: Nest<T>).wide(yes: bool) Wide<T> in b {
    if yes {
        return b.g
    }
    return b.h
}

#also_mut
iterator (x: Wide<T>).ts() T in x {
    yield x.d.a
    if x.q != null {
        yield x.q
    }
    for y in x.p {
        yield y
    }
    yield x.d.b
}

fn dig_t<T>(id: fn(u64, T) u64, x: T) u64 {
    return id(0, x)
}

fn dig_n(x: u64) u64 {
    return x
}

fn dig_o<T>(id: fn(u64, T) u64, x: ?T) u64 {
    if x == null {
        return 1
    }
    return id(0, x)
}

fn dig_oo<T>(id: fn(u64, T) u64, x: ??T) u64 {
    if x == null {
        return 5
    }
    return dig_o(id, x)
}

fn dig_d<T>(id: fn(u64, T) u64, x: Duo<T>) u64 {
    return mix(mix(id(0, x.a), id(0, x.b)), x.n)
}

fn dig_od<T>(id: fn(u64, T) u64, x: ?Duo<T>) u64 {
    if x == null {
        return 1
    }
    return dig_d(id, x)
}

fn dig_a<T>(id: fn(u64, T) u64, x: [2]T) u64 {
    return mix(id(0, x[0]), id(0, x[1]))
}

fn dig_ao<T>(id: fn(u64, T) u64, x: [2]?T) u64 {
    return mix(dig_o(id, x[0]), dig_o(id, x[1]))
}

fn dig_w<T>(id: fn(u64, T) u64, x: Wide<T>) u64 {
    let t: u64 = mix(mix(mix(dig_d(id, x.d), dig_o(id, x.q)), dig_od(id, x.o)), dig_oo(id, x.w))
    return mix(mix(mix(t, dig_a(id, x.p)), dig_ao(id, x.r)), x.n)
}

fn dig_e<T>(id: fn(u64, T) u64, x: Held<T>) u64 {
    return mix(mix(mix(mix(dig_d(id, x.d), dig_o(id, x.q)), dig_od(id, x.o)), dig_oo(id, x.w)), x.n)
}

fn dig_l<T>(id: fn(u64, T) u64, xs: List<T>) u64 {
    var t: u64 = u64(xs.len())
    for x in xs {
        t = mix(t, id(0, x))
    }
    return t
}

fn dig_lo<T>(id: fn(u64, T) u64, xs: List<?T>) u64 {
    var t: u64 = u64(xs.len())
    for x in xs {
        t = mix(t, dig_o(id, x))
    }
    return t
}

fn dig_ld<T>(id: fn(u64, T) u64, xs: List<Duo<T>>) u64 {
    var t: u64 = u64(xs.len())
    for x in xs {
        t = mix(t, dig_d(id, x))
    }
    return t
}

fn dig_m<T>(id: fn(u64, T) u64, m: Map<u64, T>) u64 {
    var t: u64 = u64(m.len())
    for e in m.entries() {
        t = mix(mix(t, e.key), id(0, e.value))
    }
    return t
}

fn dig_h<T>(id: fn(u64, T) u64, x: Nest<T>) u64 {
    let t: u64 = mix(mix(mix(dig_w(id, x.g), dig_w(id, x.h)), dig_l(id, x.xs)), dig_lo(id, x.os))
    return mix(mix(mix(t, dig_ld(id, x.ds)), dig_m(id, x.m)), x.n)
}

fn wide_of<T>(mk: fn(u64) T, n: u64) Wide<T> {
    var x: Wide<T> = Wide<T>{
        d: Duo<T>{ a: mk(n), b: mk(n + 1), n: n },
        q: null,
        o: null,
        w: null,
        p: [mk(n + 6), mk(n + 7)],
        r: [null, mk(n + 9)],
        n: n,
    }
    if n % 2 == 0 {
        x.q = mk(n + 2)
    }
    if n % 3 == 0 {
        x.o = Duo<T>{ a: mk(n + 3), b: mk(n + 4), n: 7 }
    }
    if n % 5 != 0 {
        let inner: ?T = osome(mk(n + 5), n % 5 != 1)
        x.w = own inner
    }
    return x
}

fn nest_of<T>(mk: fn(u64) T, k: u64) Nest<T> {
    var m: Map<u64, T> = Map<u64, T>.new()
    m->put(0, mk(k + 700))
    m->put(1, mk(k + 710))
    m->put(2, mk(k + 720))
    return Nest<T>{
        g: wide_of(mk, k + 100),
        h: wide_of(mk, k + 201),
        xs: List<T>.from([mk(k + 400), mk(k + 410), mk(k + 420)]),
        os: List<?T>.from([null, mk(k + 500), mk(k + 510)]),
        ds: List<Duo<T>>.from([duo(mk(k + 600), mk(k + 601), 1), duo(mk(k + 610), mk(k + 611), 2)]),
        m: own m,
        n: k,
    }
}

fn room_of<T>(mk: fn(u64) T, k: u64) Room<T> {
    return Room<T>{
        mt: std::Mutex<T>.new(mk(k + 800)),
        mq: std::Mutex<?T>.new(osome(mk(k + 810), k % 2 == 0)),
        mw: std::Mutex<Wide<T>>.new(wide_of(mk, k + 820)),
        rd: std::ReadWriteMutex<Duo<T>>.new(duo(mk(k + 840), mk(k + 841), 3)),
        ml: std::Mutex<List<T>>.new(List<T>.from([mk(k + 850), mk(k + 851)])),
    }
}

fn dig_room<T>(id: fn(u64, T) u64, s: Room<T>) u64 {
    var t: u64 = 0
    lock s.mt {
        t = mix(t, id(0, s.mt))
    }
    lock s.mq {
        t = mix(t, dig_o(id, s.mq))
    }
    lock s.mw {
        t = mix(t, dig_w(id, s.mw))
    }
    lock s.rd {
        t = mix(t, dig_d(id, s.rd))
    }
    lock s.ml {
        t = mix(t, dig_l(id, s.ml))
    }
    return t
}

fn spin(n: u64) u64 {
    var x: u64 = n
    for i in 0..<(n % 7) * 40 {
        x = (x * 33 + i) % 65537
    }
    return x
}

fn t_send<T: std::AnyThread>(x: own T, out: own std::Sender<T>, cpu: std::Cpu) {
    let sent: !std::ChannelError = out.send(own x, cpu)
    if sent.error != null {
        panic("not sent")
    }
}

// Through a channel, from a task to its caller.
fn t_ferry<T: std::AnyThread>(x: own T, cpu: std::Cpu) ?T {
    let ch = std::Channel<T>.new(1)
    var out: ?T = null
    taskgroup (cpu) {
        spawn t_send(own x, own ch.sender, cpu)
        out = ch.receiver.receive(cpu)
    }
    return out
}

fn t_dup<X: std::Clone & std::AnyThread>(x: X, n: u64) X {
    if spin(n) > 65537 {
        panic("no")
    }
    return x.clone()
}

fn t_some<X: std::Clone & std::AnyThread>(x: X, yes: bool) ?X {
    if yes && spin(5) < 65537 {
        return x.clone()
    }
    return null
}

fn t_may<X: std::Clone & std::AnyThread>(x: X, yes: bool) X!Fail {
    if yes && spin(4) < 65537 {
        return x.clone()
    }
    return Fail.Bad
}

fn t_duo<T: std::Clone & std::AnyThread>(x: T, y: T, n: u64) Duo<T> {
    return Duo<T>{ a: x.clone(), b: y.clone(), n: spin(n) }
}

fn t_put<X: std::AnyThread>(x: mut X, y: own X) {
    if spin(6) < 65537 {
        x.* = own y
    }
}

fn t_lock<T: std::AnyThread>(_: u64, s: Room<T>, y: own T) {
    lock mut s.mt {
        s.mt.* = own y
    }
}

interface Bumps extends std::AnyThread {
    fn (b: Self).total() u64
    fn (b: mut Self)->bump(n: u64)
}

// Owns data whatever T is, so that a task borrows it.
struct Bumped<T: std::AnyThread> implements Bumps {
    x: T,
    n: u64,
    log: String,
}

fn (b: Bumped<T>).total() u64 {
    return b.n * 10 + u64(b.log.len())
}

fn (b: mut Bumped<T>)->bump(n: u64) {
    b.n = mix(b.n, n)
    b.log->append("b")
}

// Plain data, so that a task that only reads it has a copy.
struct Spot implements Bumps {
    n: u64,
    at: [3]u64,
}

fn (s: Spot).total() u64 {
    return s.n * 10 + s.at[2]
}

fn (s: mut Spot)->bump(n: u64) {
    s.n = mix(s.n, n)
    s.at[2] = n
}

fn t_total(n: u64, b: Bumps) u64 {
    if spin(20) < 65537 {
        return b.total() + n
    }
    return 0
}

fn t_bump(b: mut Bumps, n: u64) {
    if spin(20) < 65537 {
        b->bump(n)
    }
}

fn t_bump_total(n: u64, b: mut Bumps) u64 {
    t_bump(mut b, n)
    return b.total()
}

'''
GATES = '''import std
import std::ptr

// Kept only for its drop, which writes its number down.
pub struct Gate implements std::Cleanup {
    raw: Ptr<u64>,
    n: u64,
}

fn (g: mut Gate)->cleanup() {
    ptr::write(g.raw, (ptr::read(g.raw) * 31 + g.n) % 1000003)
}

pub fn gate(raw: Ptr<u64>, n: u64) Gate {
    return Gate{ raw: raw, n: n }
}
'''
def on(k, i): return (k * 7 + i * 5 + k * i) % 3 == 0
def mix(t, v): return (t * 31 + v) % 1000003


ERR = 'err'


class Ret(Exception):
    def __init__(self, v): self.v = v


class Brk(Exception): pass
class Cont(Exception): pass


def strip(t):
    """t without the parentheses around all of it."""
    if t.startswith('(') and t.endswith(')'):
        d = 0
        for i, c in enumerate(t):
            d += (c == '(') - (c == ')')
            if d == 0 and i < len(t) - 1: return t
        return t[1:-1]
    return t


# The model: a Loc is a place. Its v is a number (T, N), None or a Loc (optionals), {field: Loc}, or [Loc]; a map is {'#': [(key, Loc)]}.
class Loc:
    __slots__ = 'v'
    def __init__(self, v): self.v = v


class Panic(Exception): pass


def cp(x):
    v = x.v
    if isinstance(v, Loc): return Loc(cp(v))
    if isinstance(v, dict): return Loc({n: cp(y) for n, y in v.items()})
    if isinstance(v, list): return Loc([(y[0], cp(y[1])) if isinstance(y, tuple) else cp(y) for y in v])
    return Loc(v)


def dig(K, x):
    v = x.v
    if K in 'TN': return v
    if K in INNER: return (5 if K == 'OO' else 1) if v is None else dig(INNER[K], v)
    if K in ('A', 'AO'): return mix(dig(ITEM[K], v[0]), dig(ITEM[K], v[1]))
    if K in FIELDS:
        t = None
        for n, k in FIELDS[K]: t = dig(k, v[n]) if t is None else mix(t, dig(k, v[n]))
        return t
    t = len(v)
    for y in v: t = mix(mix(t, y[0]), dig('T', y[1])) if K == 'M' else mix(t, dig(ITEM[K], y))
    return t


def d_(a, b, n): return Loc({'a': Loc(a), 'b': Loc(b), 'n': Loc(n)})
def wide_of(n):
    return Loc({'d': d_(n, n + 1, n), 'q': Loc(Loc(n + 2) if n % 2 == 0 else None), 'o': Loc(d_(n + 3, n + 4, 7) if n % 3 == 0 else None),
                'w': Loc(None if n % 5 == 0 else Loc(None) if n % 5 == 1 else Loc(Loc(n + 5))), 'p': Loc([Loc(n + 6), Loc(n + 7)]), 'r': Loc([Loc(None), Loc(Loc(n + 9))]), 'n': Loc(n)})
def nest_of(k):
    return Loc({'g': wide_of(k + 100), 'h': wide_of(k + 201), 'xs': Loc([Loc(k + 400), Loc(k + 410), Loc(k + 420)]), 'os': Loc([Loc(None), Loc(Loc(k + 500)), Loc(Loc(k + 510))]),
                'ds': Loc([d_(k + 600, k + 601, 1), d_(k + 610, k + 611, 2)]), 'm': Loc([(0, Loc(k + 700)), (1, Loc(k + 710)), (2, Loc(k + 720))]), 'n': Loc(k)})
def room_of(k):
    return {'mt': Loc(k + 800), 'mq': Loc(Loc(k + 810) if k % 2 == 0 else None), 'mw': wide_of(k + 820), 'rd': d_(k + 840, k + 841, 3), 'ml': Loc([Loc(k + 850), Loc(k + 851)])}
def spin(n):
    x = n
    for i in range(n % 7 * 40): x = (x * 33 + i) % 65537
    return x


def subs(K, d=0):
    """The places in a place of kind K: (text to read, text to change, path, kind, steps, whether a test narrows it)."""
    out = [('', '', (), K, (), True)]
    if K in FIELDS:
        for n, k in FIELDS[K]: out += [('.' + n + a, '.' + n + b, (n, *p), kk, (n, *s), ok) for a, b, p, kk, s, ok in subs(k, d + 1)]
    elif K in ITEM:
        for i in ((0, 1, 2) if K == 'M' else (0, 1, '%')):
            size = 2 if K in ('A', 'AO', 'LD') else 3
            a0, b0 = (f'.at({i})', f'->at({i})') if K == 'M' else (f'[usize(k % {size})]',) * 2 if i == '%' else (f'[{i}]',) * 2
            step = ('key', i) if K == 'M' else ('mod', size) if i == '%' else ('at', i)
            out += [(a0 + a, b0 + b, (), kk, (step, *s), False) for a, b, _, kk, s, _ in subs(ITEM[K], d + 1)]
    return out


SUBS = {K: subs(K) for K in TYPE}


def walk_to(x, steps, k):
    for s in steps:
        if isinstance(s, str): x = x.v[s]
        elif s[0] == 'key':
            x = next((y for key, y in x.v if key == s[1]), None)
            if x is None: raise Panic
        elif s[0] == 'some': x = x.v
        else:
            i = s[1] if s[0] == 'at' else k % s[1]
            if i >= len(x.v): raise Panic
            x = x.v[i]
        if x is None: raise Panic
    return x


def meets(a, b): return a[:len(b)] == b or b[:len(a)] == a


class Root:
    def __init__(self, name, kind, path=None, mut=False, star=False, local=False, depth=0, src=()):
        self.name, self.kind, self.path, self.mut, self.star, self.local, self.depth, self.src = name, kind, path or (name,), mut, star, local, depth, src


class Env:
    def __init__(self): self.roots, self.known, self.busy, self.gone = [], {}, [], False
    def copy(self):
        e = Env(); e.roots, e.known, e.busy = list(self.roots), dict(self.known), list(self.busy); return e


class NoWay(Exception): pass


NAMES = ('sync', 'calls')
WEIGHT = {  # statement -> weight in each of NAMES
    'assign': (4, 4), 'parts': (1, 1), 'let_view': (1, 2), 'holder': (1, 2), 'local': (2, 3), 'late_let': (2, 1), 'digest': (1, 1),
    'test': (2, 2), 'branch': (1, 1), 'swap': (1, 1), 'mut_view': (1, 2), 'grow': (1, 1), 'loop': (1, 2), 'leave': (2, 1), 'aux': (1, 2),
    'lock': (7, 2), 'hold': (4, 1), 'tasks': (7, 0), 'bumps': (3, 0), 'spots': (3, 0), 'closure': (1, 6), 'closure_mut': (1, 6), 'iterate': (1, 6), 'maybe_get': (1, 1)}


class Gen:
    def __init__(self, r, area, ty, plain, drop=(), base='', holds=False):
        self.holds = holds and (plain or ty in HOLD)  # may it build structs that hold views
        self.base = base  # each statement draws from a source of its own, so leaving one out keeps the others
        self.r, self.area, self.ty, self.plain, self.drop = r, area, ty, plain, drop
        self.n = self.sid = 0
        self.env = Env(); self.changed = set(); self.extra = []; self.tags = set()
        self.acc, self.acc_star = 't', True
        self.fails, self.ret = False, None        # may it leave with an error; the kind it returns
        self.loop = 0; self.loops = []; self.locked = set(); self.group = None; self.closed = False; self.it = None; self.budget = 14; self.nolock = False
        self.room = area in ('sync', 'calls'); self.lids = []

    # names, text
    def name(self, p='v'): self.n += 1; return f'{p}{self.n}'
    def bit(self): i = self.r.randrange(9); return f'on(k, {i})', lambda e, i=i: on(e['k'], i)
    def cl(self, K): return '' if K == 'N' else '.clone()' if K in OWN else '§C'
    def ow(self, K): return '' if K == 'N' else 'own ' if K in OWN else '§O'
    def dig(self, K, t): return f'dig_n({t})' if K == 'N' else f'dig_{K.lower()}(§id, {t})' if K != 'T' else f'§id(0, {t})'
    def add(self, x):  # a line that mixes the text x into the number the function counts in
        return f'{self.acc}{".*" if self.acc_star else ""} = mix({self.acc}, {x})'
    def plus(self, e, *v):
        for x in v: e[self.acc_key(e)].v = mix(e[self.acc_key(e)].v, x)
    def acc_key(self, e): return e['acc']
    def snap(self, K): return self.plain and K not in OWN  # a view of it is a copy

    # places
    def places(self, kinds, use, roots=None):
        """Places of the kinds. use: 'r' read, 'w' written whole, 'm' lent with `mut`. (text, path, kind, get, star, root)"""
        out, env = [], self.env
        for root in roots or env.roots:
            if use != 'r' and not root.mut: continue
            for a, b, p, K, steps, ok in SUBS[root.kind]:
                path = root.path + p; text = root.name + (a if use == 'r' else b); st = env.known.get(text) if ok else None
                opened = [(K, steps, text)]
                if st == 'nn' and use != 'w' and K in ('O', 'OD'):
                    opened = [(INNER[K], steps + (('some',),), text)]
                    if K == 'OD': opened += [('T', steps + (('some',), f), f'{text}.{f}') for f in 'ab']
                elif st and use != 'w': continue
                if any(kk in kinds for kk, _, _ in opened) and not any(meets(path, bp) and (use != 'r' or how == 'w') for bp, how in env.busy):
                    for kk, ss, tt in opened:
                        if kk in kinds: out.append((tt, path, kk, lambda e, n=root.name, ss=ss: walk_to(e[n], ss, e['k']), root.star and not steps and not st, root))
        # one place in three comes from a list or map, however many there are
        return out

    def place(self, kinds, use, roots=None):
        ps = self.places(kinds, use, roots)
        if not ps: raise NoWay
        r = self.r.random()
        some = [p for p in ps if ('[' in p[0] or 'at(' in p[0]) == (r < .25)]
        return self.r.choice(some or ps)

    def wrote(self, path):
        for t in [t for t in self.env.known if meets(self.kpath(t), path)]: del self.env.known[t]
        self.changed.add(path[0])
        for w in self.loops: w.add(path)

    def kpath(self, text):
        for root in self.env.roots:
            if text == root.name or text.startswith(root.name + '.'): return root.path + tuple(x for x in text[len(root.name):].split('.') if x)
        return (text,)

    def kill(self, path):
        """Ends the views a write to path ends, with a last read each."""
        lines, runs = [], []
        for root in list(self.env.roots):
            if root.src and any(meets(path, s) for s in root.src):
                self.env.roots.remove(root); lines.append(self.add(self.dig(root.kind, root.name)))
                runs.append(lambda e, x=root: self.plus(e, dig(x.kind, e[x.name])))
        return lines, runs

    # expressions. A view: (text, eval -> Loc, source paths, direct place?)
    def view(self, K, d=0, live=False):
        r = self.r; ways = ['place'] * (3 if d else 1 if self.area == 'writes' else 2)
        if d < 3:
            ways += ['look', 'look', 'pick']
            if K == 'T': ways += ['nth', 'nth', 'any'] + ['default', 'default'] * (not d or r.random() < .2)  # often refused as an argument
            if K == 'D': ways += ['duo'] + ['turned', 'ends'] * self.holds + ['ends_or'] * (self.holds and self.fails and not self.closed)
            if K == 'O': ways += ['maybe', 'some', 'get', 'mget']
            if K == 'OD': ways += ['some', 'get'] + ['ends_if'] * self.holds
            if K == 'OO': ways += ['some', 'get']
            if K == 'W': ways += ['wide']
            if K == 'E': ways = ['held']
            if self.fails and not self.closed: ways += ['try']
        w = r.choice(ways)
        if w == 'place' or K in ('H',):
            t, p, _, f, _, root = self.place([K], 'r'); return t, f, [p, *root.src], True
        if w == 'look': t, f, s, _ = self.view(K, d + 1); return f'look({strip(t)})', f, s, False
        if w == 'pick':
            t, f, s, _ = self.view(K, d + 1); J = self.r.choice('TOD'); u, g, _, _ = self.view(J, d + 1); return f'pick({strip(t)}, {self.dig(J, strip(u))})', lambda e: (f(e), g(e))[0], s, False
        if w == 'try':
            t, f, s, _ = self.view(K, d + 1); c, h = self.bit()
            def ev(e):
                x = f(e)
                if not h(e): raise Ret(ERR)
                return x
            return f'(try may({strip(t)}, {c}))', ev, s, False
        c, h = self.bit()
        if w in ('nth', 'any', 'duo', 'maybe', 'wide'):
            base = {'nth': 'D', 'wide': 'H'}.get(w, 'W')
            t, f, s, _ = self.view(base, d + 1)
            ev = {'nth': lambda e: f(e).v['a' if h(e) else 'b'], 'any': lambda e: (lambda x: x['p'].v[1] if h(e) else x['d'].v['b'])(f(e).v), 'duo': lambda e: f(e).v['d'],
                  'maybe': lambda e: (lambda x: Loc(x['d'].v['a']) if h(e) else x['q'])(f(e).v), 'wide': lambda e: f(e).v['g' if h(e) else 'h']}[w]
            return f'{t}.{w}({"" if w == "duo" else c})', ev, s, False
        if w in ('turned', 'ends', 'ends_if', 'ends_or', 'held'):
            t, f, s, _ = self.view({'turned': 'D', 'held': 'H'}.get(w, 'W'), d + 1)
            def ev(e):
                x = f(e).v
                if w == 'turned': return Loc({'a': x['b'], 'b': x['a'], 'n': x['n']})
                if w == 'ends': return Loc({'a': x['p'].v[1], 'b': x['d'].v['a'], 'n': x['n']})
                if w == 'ends_if': return Loc(Loc({'a': x['d'].v['b'], 'b': x['p'].v[0], 'n': x['d'].v['n']})) if h(e) else x['o']
                if w == 'held': return Loc({**{n: x['h'].v[n] for n in 'do'}, **{n: x['g'].v[n] for n in 'qw'}, 'n': x['n']})
                if not h(e): raise Ret(ERR)
                return Loc({'a': x['p'].v[1], 'b': x['d'].v['a'], 'n': x['n']})
            u = f'{w}_§X(0, {strip(t)}{", " + c if "_" in w else ""})'
            return f'(try {u})' if w == 'ends_or' else u, ev, s, False
        if w == 'default':
            t, f, s, direct = self.view('O', d + 1); u, g, s2, _ = self.view('T', d + 1)
            if direct: t = f'look({t})'
            if t.startswith('(try'): raise NoWay
            def ev(e): x = f(e); return g(e) if x.v is None else x.v
            return f'({t} ?? {u})', ev, s + s2, False
        if w == 'some':
            t, f, s, _ = self.view(INNER[K], d + 1)
            def ev(e): x = f(e); return Loc(x if h(e) else None)
            return f'{"some_of" if K == "OO" else "some"}({strip(t)}, {c})', ev, s, False
        if w == 'get':
            t, f, s, _ = self.view({'O': 'L', 'OD': 'LD', 'OO': 'LO'}[K], d + 2); i = r.randrange(4)
            return (f'{t}.get({i})', lambda e: Loc((f(e).v + [None] * 9)[i]), s, False) if i else (f'{t}.get_last()', lambda e: Loc((f(e).v or [None])[-1]), s, False)
        t, f, s, _ = self.view('M', d + 2); i = r.randrange(4)
        return f'{t}.get({i})', lambda e: Loc(next((y for key, y in f(e).v if key == i), None)), s, False

    def mplace(self, K, d=0):
        """Something lent with `mut`: (text after `mut `, eval, path)."""
        r = self.r.random()
        if d < 2 and r < .3: t, f, p = self.mplace(K, d + 1); return f'slot(mut {t})', f, p
        if d < 2 and r < .55 and K in 'TDW':
            c, h = self.bit(); way = {'T': self.r.choice(['nth', 'any']), 'D': 'duo', 'W': 'wide'}[K]
            t, f, p = self.mplace({'nth': 'D', 'wide': 'H'}.get(way, 'W'), d + 1)
            if '(' not in t:
                ev = {'nth': lambda e: f(e).v['a' if h(e) else 'b'], 'any': lambda e: (lambda x: x['p'].v[1] if h(e) else x['d'].v['b'])(f(e).v), 'duo': lambda e: f(e).v['d'],
                      'wide': lambda e: f(e).v['g' if h(e) else 'h']}[way]
                return f'{t}->{way}({"" if way == "duo" else c})', ev, p
        t, p, _, f, _, _ = self.place([K], 'm'); return t, f, p

    def value(self, K, d=0):
        """A new value: (text, eval -> fresh Loc, 'nn' if it surely isn't null, sources it reads)."""
        r = self.r
        if K == 'N':
            x = r.randrange(10, 99)
            if r.random() < .5:
                t, p, _, f, _, _ = self.place(['N'], 'r'); return f'{t} % 1000 + {x}', lambda e: Loc(f(e).v % 1000 + x), None, [p]
            return f'k + {x}', lambda e: Loc(e['k'] + x), None, []
        ways = ['copy'] * 5 + ['dup', 'own', 'own']
        if d < 3:
            ways += ['thru']
            if K in 'TDWO': ways += ['replace']
            if self.fails and not self.closed: ways += ['try', 'try']
            if self.area == 'calls' and not self.closed and d < 2: ways += ['make'] * 3
            if K == 'O': ways += ['pop', 'unput']
            if K in ('O', 'OD') and self.area == 'sync' and not self.closed and not self.it and not self.depth and not self.group: ways += ['ferry']
            if K in ('O', 'OD', 'OO'): ways += ['osome', 'inner', 'inner', 'null']
            if K == 'D': ways += ['lit'] * 3 + ['duo', 'redo', 'redo']
            if K == 'W': ways += ['lit'] * 2 + ['rewide'] * 2
            if K in ('A', 'AO'): ways += ['lit'] * 3
            if K in ('L', 'LO', 'LD'): ways += ['lit'] * 2
        if K == 'T': ways += ['mk'] * 3
        w = r.choice(ways); c, h = self.bit()
        def lit(open_, kinds, close, names=None):
            parts = [self.value(k, d + 1) for k in kinds]
            def ev(e): xs = [f(e) for _, f, _, _ in parts]; return Loc(dict(zip(names, xs)) if names else xs)
            return open_ + ', '.join((f'{n}: ' if names else '') + strip(p[0]) for n, p in zip(names or kinds, parts)) + close, ev, None, [s for p in parts for s in p[3]]
        if d > 6 and K != 'T': raise NoWay
        if w == 'mk' or d > 6: x = r.randrange(10, 99); return f'§mk({x} + k)', lambda e: Loc(x + e['k']), None, []
        if w in ('copy', 'dup'):
            t, f, s, direct = self.view(K, d)
            if w == 'dup': return f'dup({strip(t)})', lambda e: cp(f(e)), None, s
            if not direct: s = [*s, ('lent',)]
            return t + self.cl(K), lambda e: cp(f(e)), None, s
        if w == 'own':
            ps = [x for x in self.places([K], 'r') if x[5].local and x[0] == x[5].name and x[5].depth == self.loop and not self.group and not self.closed]
            if not ps: return self.value(K, d + 1)
            t, p, _, f, _, root = r.choice(ps)
            if not self.snap(K):
                self.env.roots.remove(root)  # its views would end too
                if any(root.path == s for x in self.env.roots for s in x.src): raise NoWay
            return self.ow(K) + t, lambda e: cp(f(e)), None, []
        if w == 'thru': t, f, _, s = self.value(K, d + 1); self.typed(t); return f'thru({strip(t)})', f, None, s
        if w == 'try':
            t, f, _, s = self.value(K, d + 1); self.typed(t)
            def ev(e):
                x = f(e)
                if not h(e): raise Ret(ERR)
                return x
            return f'(try omay({strip(t)}, {c}))', ev, None, s
        if w == 'replace':
            t, f, p = self.mplace(K); u, g, _, s = self.value(K, d + 1); self.need_quiet(p); self.wrote(p); way = r.choice(['mem::replace', 'trade'])
            def ev(e): x = f(e); new = g(e); old = Loc(x.v); x.v = new.v; return old
            return f'{way}(mut {t}, {strip(u)})', ev, None, s + [p]
        if w in ('pop', 'unput'):
            t, p, _, f, _, _ = self.place(['L' if w == 'pop' else 'M'], 'm'); self.need_quiet(p); self.wrote(p); i = r.randrange(4)
            def ev(e):
                x = f(e).v
                if w == 'unput': j = next((j for j, y in enumerate(x) if y[0] == i), None); return Loc(None if j is None else x.pop(j)[1])
                return Loc(x.pop(-1 if i % 2 else 0) if x else None)
            return f'{t}->remove({i})' if w == 'unput' else f'{t}->pop{"" if i % 2 else "_first"}()', ev, None, [p]
        if w == 'null': return 'null', lambda e: Loc(None), 'null', []
        if w == 'inner' and K == 'OO':  # a call here could take the outer `?` for its own result
            t, p, _, f, _, _ = self.place(['O'], 'r'); return t + self.cl('O'), lambda e: Loc(cp(f(e))), 'fog', [p]
        if w == 'inner':
            t, f, st, s = self.value(INNER[K], d + 1)
            return ('null', lambda e: Loc(None), 'null', []) if t == 'null' else (t, lambda e: Loc(f(e)), 'nn' if K != 'OO' else 'fog', s)
        if w == 'ferry':
            t, f, _, s = self.value(INNER[K], d + 1); self.typed(t); return f't_ferry({strip(t)}, cpu)', (lambda e: Loc(f(e))), None, s
        if w == 'osome':
            if K == 'OO': t, _, _, g, _, _ = self.place(['O'], 'r'); t += self.cl('O'); s = []; f = lambda e: cp(g(e))  # a call here could take the outer `?` for its own result
            else: t, f, _, s = self.value(INNER[K], d + 1); self.typed(t)
            def ev(e): x = f(e); return Loc(x if h(e) else None)
            return f'{"osome_of" if K == "OO" else "osome"}({strip(t)}, {c})', ev, None, s
        if w == 'duo':
            a, f, _, s = self.value('T', d + 1); b, g, _, s2 = self.value('T', d + 1); m, i, _, _ = self.value('N')
            return f'duo({strip(a)}, {strip(b)}, {m})', lambda e: Loc({'a': f(e), 'b': g(e), 'n': i(e)}), None, s + s2
        if w == 'redo':
            a, f, s, _ = self.view('D', d + 1); b, g, s2, _ = self.view('T', d + 1)
            def ev(e):
                x, y = f(e), g(e); z = cp(x)
                if h(e): z.v['a'] = cp(y)
                else: z.v['b'] = cp(z.v['a'])
                z.v['n'].v += 1; return z
            return f'redo(0, {strip(a)}, {strip(b)}, {c})', ev, None, s + s2
        if w == 'rewide':
            a, f, s, _ = self.view('W', d + 1); b, g, s2, _ = self.view('D', d + 1)
            def ev(e):
                x, y = f(e), g(e); z = cp(x); z.v['d'] = cp(y)
                if h(e): z.v['q'] = Loc(cp(x.v['d'].v['b'])); z.v['p'] = Loc([cp(x.v['p'].v[1]), cp(y.v['a'])])
                else: z.v['o'] = Loc(cp(y)); z.v['r'].v[0] = cp(x.v['q'])
                z.v['n'].v = x.v['n'].v + y.v['n'].v; return z
            return f'rewide(0, {strip(a)}, {strip(b)}, {c})', ev, None, s + s2
        if w == 'lit':
            if K in FIELDS: return lit(f'{TYPE[K]}{{ ', [k for _, k in FIELDS[K]], ' }', [n for n, _ in FIELDS[K]])
            if K in ('A', 'AO'): return lit('[', [ITEM[K]] * 2, ']')
            return lit(TYPE[K] + '.from([', [ITEM[K]] * r.randrange(3, 5), '])')
        if w == 'make':
            lines, run = self.closure_body(K)
            def ev(e):
                try: run(e)
                except Ret as x: return x.v
                raise AssertionError
            return '\n'.join([f'make(fn() {TYPE[K]} {{', *lines, '})']), ev, None, []
        raise AssertionError(w)

    def typed(self, t):
        if t == 'null': raise NoWay  # it has no type of its own

    def need_quiet(self, path):
        """In the middle of an expression no view can be given its last read first."""
        if any(r.src and any(meets(path, s) for s in r.src) for r in self.env.roots): raise NoWay

    # statements: (lines, run)
    def block(self, n, first=None):
        """n statements in a scope of their own. Its locals get a last read, and are gone after."""
        before = {x.name for x in self.env.roots}; lines, runs = [], []
        def put(x):
            for l in x[0]: lines.append(l)
            runs.append(x[1])
        if first: put(first())
        for _ in range(n):
            if self.env.gone: break
            put(self.step())
        if not self.env.gone: put(self.finish(before))
        return lines, lambda e: [f(e) for f in runs]

    def finish(self, before):
        lines, runs = [], []
        for x in [x for x in self.env.roots if x.name not in before]:
            self.env.roots.remove(x)
            for t in [t for t in self.env.known if t == x.name or t.startswith(x.name + '.')]:
                if t == x.name and self.env.known[t] == 'nn':
                    lines.append(self.add(self.dig(INNER[x.kind], x.name))); break
            else: lines.append(self.add(self.dig(x.kind, x.name)))
            for t in [t for t in self.env.known if t == x.name or t.startswith(x.name + '.')]: del self.env.known[t]
            runs.append(lambda e, x=x: self.plus(e, dig(x.kind, e[x.name])))
        return lines, lambda e: [f(e) for f in runs]

    def step(self):
        self.budget -= 1
        if self.budget < 0: return [], lambda e: None
        for _ in range(12):
            names = [n for n in WEIGHT if WEIGHT[n][NAMES.index(self.area)]]
            w = self.r.choices(names, [WEIGHT[n][NAMES.index(self.area)] for n in names])[0]
            keep, n, sid = self.env.copy(), self.n, self.sid; saved = (set(self.changed), list(self.extra), self.budget, set(self.tags))
            state = (self.acc, self.acc_star, self.fails, self.ret, self.loop, [set(x) for x in self.loops], set(self.locked), self.group, self.closed, self.it, self.nolock, list(self.lids))
            self.sid += 1; mine = self.sid; r = self.r; self.r = random.Random(f'{self.base}/{mine}/{r.random()}')
            try: lines, run = getattr(self, 's_' + w)()
            except NoWay:
                self.r = r
                self.env, self.sid = keep, sid; self.changed, self.extra, self.budget, self.tags = saved
                self.acc, self.acc_star, self.fails, self.ret, self.loop, self.loops, self.locked, self.group, self.closed, self.it, self.nolock, self.lids = state
                continue
            self.r = r
            if mine in self.drop: self.env.roots = [x for x in self.env.roots if x in keep.roots]; self.env.gone = False; return [], lambda e: None
            return lines, run
        return [], lambda e: None

    def tried(self, make):
        """make(), or NoWay with what is known as it was: a write that isn't there would make the model forget a test that Kova remembers."""
        env, loops = self.env.copy(), [set(x) for x in self.loops]
        try: return make()
        except NoWay:
            self.env, self.loops = env, loops
            raise

    def s_assign(self, roots=None, kinds=None):
        K = self.r.choice(kinds or ['T', 'T', 'O', 'O', 'O', 'D', 'D', 'OD', 'OO', 'W', 'A', 'AO', 'N'])
        t, p, _, f, star, root = self.place([K], 'w', roots); u, g, st, src = self.value(K)
        if 'make(fn' in u and re.search(rf'\b{re.escape(root.name)}\b', u) and self.r.random() < .95: raise NoWay  # often `cannot-check`
        pre, runs = self.kill(p); self.wrote(p)
        if st: self.env.known[t] = st
        if t.count('[') or 'at(' in t: self.env.known.pop(t, None)
        way = self.r.random()
        def run(e):
            for x in runs: x(e)
            f(e); v = g(e); f(e).v = v.v  # the place is looked up first: its index may be out of range
        if way < .12 and not st: return [*pre, f'put(mut {t}, {strip(u)})'], run
        if way < .2 and not st and not star:
            return [*pre, f'slot(mut {t}).* = {strip(u)}'], run
        if '->at(' in t: return [*pre, f'{t}.* = {strip(u)}'], run
        return [*pre, f'{t}{".*" if star else ""} = {strip(u)}'], run

    def s_parts(self):
        """Several writes to parts of one value, then a read of it."""
        t, p, K, f, _, root = self.place(['D', 'W', 'A', 'AO'], 'm'); roots = [Root(t, K, p, True)]; lines, runs = [], []
        if '->at(' in t: raise NoWay
        for _ in range(self.r.randrange(2, 5)):
            key = None
            q = self.place([k for k in TYPE if k != K and k not in OWN], 'w', roots); u, g, st, src = self.value(q[2])
            pre, rs = self.kill(q[1]); self.wrote(q[1])
            if st and '[' not in q[0]: self.env.known[q[0]] = st
            steps = next(s for a, b, _, k, s, _ in SUBS[K] if t + b == q[0])
            lines += [*pre, f'{q[0]} = {strip(u)}']
            def run(e, rs=rs, g=g, steps=steps):
                for x in rs: x(e)
                v = g(e); walk_to(f(e), steps, e['k']).v = v.v
            runs.append(run)
        lines.append(self.add(self.dig(K, t))); runs.append(lambda e: self.plus(e, dig(K, f(e))))
        return lines, lambda e: [x(e) for x in runs]

    def s_local(self):
        K = self.r.choice(['T', 'O', 'D', 'D', 'W', 'OD', 'OO', 'A', 'L', 'LD']); v = self.name(); u, g, st, _ = self.value(K)
        self.env.roots.append(Root(v, K, mut=True, local=True, depth=self.loop))
        if st: self.env.known[v] = st
        def run(e): e[v] = g(e)
        return [f'§V{v}§ {v}: {TYPE[K]} = {strip(u)}'], run

    def s_late_let(self):
        K = self.r.choice(['T', 'O', 'D', 'W', 'OD']); v = self.name(); c, h = self.bit(); a, f, _, _ = self.value(K); keep = self.env.copy(); b, g, _, _ = self.value(K)
        if len(keep.roots) != len(self.env.roots): raise NoWay
        self.env.roots.append(Root(v, K, local=True, depth=self.loop)); self.env.known[v] = 'fog'
        if K not in INNER: del self.env.known[v]
        def run(e): e[v] = f(e) if h(e) else g(e)
        return [f'let {v}: {TYPE[K]}', f'if {c} {{', f'{v} = {strip(a)}', '} else {', f'{v} = {strip(b)}', '}'], run

    def s_let_view(self):
        K = self.r.choice(['T', 'T', 'O', 'O', 'D', 'W', 'OD', 'OO']); v = self.name('w'); t, f, src, _ = self.view(K)
        if self.group: raise NoWay
        self.env.roots.append(Root(v, K, src=() if self.snap(K) else tuple(src), depth=self.loop))
        stirs = self.r.random() < .4
        def run(e):
            e[v] = cp(f(e))
            if stirs: self.plus(e, 0)
        return [f'let {v}: {TYPE[K]} = {strip(t)}', *([self.add('stir(k) % 1')] if stirs else [])], run

    def s_holder(self):
        """A struct literal that holds views, bound with `let`, or lent on the spot."""
        def held(K, d=1):
            if K == 'N': x = self.r.randrange(9); return str(x), lambda e: Loc(x), []
            if K == 'D' and d == 2 or d == 1:
                parts = [held(k, d + 1) for _, k in FIELDS[K]]; names = [n for n, _ in FIELDS[K]]
                return f'{TYPE[K]}{{ ' + ', '.join(f'{n}: {strip(p[0])}' for n, p in zip(names, parts)) + ' }', lambda e: Loc({n: p[1](e) for n, p in zip(names, parts)}), [s for p in parts for s in p[2]]
            t, f, s, direct = self.view(K, 2)
            return f'look({t})' if direct else t, f, s
        if self.group or not self.holds: raise NoWay
        K = self.r.choice('DDE'); t, f, src = held(K) if K == 'D' or self.r.random() < .6 else self.view('E')[:3]
        if self.r.random() < .3: return [self.add(self.dig(K, t))], lambda e: self.plus(e, dig(K, f(e)))
        v = self.name('h'); self.env.roots.append(Root(v, K, src=() if self.snap(K) else tuple(src), depth=self.loop))
        def run(e): x = f(e); e[v] = cp(x)
        return [f'let {v}: {TYPE[K]} = {t}'], run

    def s_digest(self):
        K = self.r.choice(['T', 'O', 'D', 'W', 'OD', 'OO', 'A', 'L', 'M']); t, f, _, _ = self.view(K)
        return [self.add(self.dig(K, strip(t)))], lambda e: self.plus(e, dig(K, f(e)))

    def join(self, a, b):
        if a.gone: return b
        if b.gone: return a
        out = b.copy(); names = {x.name for x in a.roots}; out.roots = [x for x in b.roots if x.name in names]
        out.known = {}
        for t in {*a.known, *b.known}:
            x, y = a.known.get(t), b.known.get(t)
            if x == y: out.known[t] = x
            elif 'fog' in (x, y): out.known[t] = 'fog'
        return out

    def arms(self, n=2, both=.5, yes=None, no=None):
        """Two branches from the state now: (lines, run) each; the state after is their join."""
        start = self.env; self.env = start.copy()
        if yes: yes(self.env)
        a = self.block(self.r.randrange(1, n + 1)); ea = self.env; self.env = start.copy()
        if no: no(self.env)
        b = self.block(self.r.randrange(1, n + 1)) if self.r.random() < both else ([], lambda e: None)
        self.env = self.join(ea, self.env)
        return a, b

    def s_branch(self):
        c, h = self.bit(); a, b = self.arms()
        return [f'if {c} {{', *a[0], *(['} else {', *b[0]] if b[0] else []), '}'], lambda e: a[1](e) if h(e) else b[1](e)

    def s_test(self):
        ps = [p for p in self.places(['O', 'OD'], 'r') if '[' not in p[0] and '(' not in p[0]]
        if not ps: raise NoWay
        t, p, K, f, _, _ = self.r.choice(ps)
        a, b = self.arms(yes=lambda env: env.known.__setitem__(t, 'nn'), no=lambda env: env.known.__setitem__(t, 'null'))
        return [f'if {t} != null {{', *a[0], *(['} else {', *b[0]] if b[0] else []), '}'], lambda e: a[1](e) if f(e).v is not None else b[1](e)

    def s_maybe_get(self):
        """`let x = m->get(1)`, a test, writes through it."""
        t, p, K, f, _, _ = self.place(['M'], 'm'); x = self.name('w'); i = self.r.randrange(4); I = ITEM[K]
        key = (lambda e: next((y for j, y in f(e).v if j == i), None)) if K == 'M' else (lambda e: f(e).v[i] if i < len(f(e).v) else None)
        pre, runs = self.kill(p); self.wrote(p); start = self.env.copy(); self.env.busy.append((p, 'w')); self.env.roots.append(Root(x, I, mut=True, star=True))
        lines, run = self.block(self.r.randrange(0, 2), lambda: self.s_assign([self.env.roots[-1]], [k for _, _, _, k, _, _ in SUBS[I]])); after = self.env
        if not after.gone: after.busy, after.roots = start.busy, [r for r in after.roots if r.name != x]
        self.env = self.join(after, start)
        def go(e):
            for r in runs: r(e)
            y = key(e)
            if y is not None: e[x] = y; run(e)
        return [*pre, f'let {x}: ?mut {TYPE[I]} = mut {t}->get({i})', f'if {x} != null {{', *lines, '}'], go

    def s_swap(self):
        K = self.r.choice('TTODW'); t, f, p = self.mplace(K); u, g, q = self.mplace(K)
        if meets(p, q): raise NoWay
        a, ra = self.kill(p); b, rb = self.kill(q); self.wrote(p); self.wrote(q)
        def run(e):
            for x in ra + rb: x(e)
            x, y = f(e), g(e); x.v, y.v = y.v, x.v
        return [*a, *b, f'mem::swap(mut {t}, mut {u})'], run

    def s_mut_view(self):
        """A writable name for a place; the place rests while it is used."""
        K = self.r.choice(['T', 'O', 'D', 'W', 'D', 'W', 'A', 'AO', 'OD']); t, f, p = self.mplace(K); m = self.name('m'); pre, runs = self.kill(p); self.wrote(p); lines = []
        self.env.busy.append((p, 'w')); root = Root(m, K, mut=True, star=True); self.env.roots.append(root); before = {x.name for x in self.env.roots}
        a, run = self.block(self.r.randrange(0, 3), lambda: self.s_assign([root], [k for _, _, _, k, _, _ in SUBS[K] if k not in 'N']))
        if not self.env.gone:
            self.env.busy.remove((p, 'w')); self.env.roots = [x for x in self.env.roots if x.name != m]
            for s in [s for s in self.env.known if s == m or s.startswith(m + '.')]: del self.env.known[s]
        def go(e):
            for x in runs: x(e)
            e[m] = f(e); run(e)
        return [*pre, f'let {m}: mut {TYPE[K]} = mut {t}', *a], go

    def s_grow(self):
        t, p, K, f, _, _ = self.place(['L', 'LO', 'LD', 'M'], 'm'); I = ITEM[K]; u, g, _, _ = self.value(I); i = self.r.randrange(3)
        pre, runs = self.kill(p); self.wrote(p)
        def go(what):
            def run(e):
                for x in runs: x(e)
                what(e)
            return run
        def put(e):
            x = g(e); m = f(e).v; j = next((j for j, y in enumerate(m) if y[0] == i), None)
            if j is None: m.append((i, x))
            else: m[j][1].v = x.v
        if K == 'M': i = self.r.randrange(6); return [*pre, f'{t}->put({i}, {strip(u)})'], go(put)
        w = self.r.randrange(6)
        if w < 2: return [*pre, f'{t}->push({strip(u)})'], go(lambda e: (lambda x: f(e).v.append(x))(g(e)))
        if w == 2:
            def ins(e):
                x = g(e)
                if i > len(f(e).v): raise Panic
                f(e).v.insert(i, x)
            return [*pre, f'{t}->insert_at({i}, {strip(u)})'], go(ins)
        if w == 3:
            def sw(e):
                x = f(e).v
                if len(x) < 2: raise Panic
                x[0], x[1] = x[1], x[0]
            return [*pre, f'{t}->swap(0, 1)'], go(sw)
        if w == 4: return [*pre, f'{t}->reverse()'], go(lambda e: f(e).v.reverse())
        def app(e): f(e).v.extend([h(e) for h in hs])
        parts = [self.value(I, 1) for _ in range(2)]; hs = [x[1] for x in parts]
        if any(x[0] == 'null' for x in parts): raise NoWay
        return [*pre, f'{t}->append([{strip(parts[0][0])}, {strip(parts[1][0])}])'], go(app)

    def quiet_views(self):
        """Before a loop: views that a pass could end get their last read."""
        lines, runs = [], []
        for x in [x for x in self.env.roots if x.src]:
            self.env.roots.remove(x); lines.append(self.add(self.dig(x.kind, x.name))); runs.append(lambda e, x=x: self.plus(e, dig(x.kind, e[x.name])))
        return lines, lambda e: [f(e) for f in runs]

    def looped(self, n, root=None, first=None):
        """A loop's body: (lines, run of one pass)."""
        start = self.env.copy(); self.env.known = {t: 'fog' for t in self.env.known}; self.loop += 1; self.loops.append(set()); me = self.name('l'); self.lids.append(me)
        if root: self.env.roots.append(root)
        lines, run = self.block(n, first); self.lids.pop(); wrote = self.loops.pop(); self.loop -= 1; self.env = start
        for p in wrote: self.wrote(p)
        def one(e):
            try: run(e)
            except Cont as x:
                if x.args[0] != me: raise
        return lines, one, me

    def s_loop(self):
        if self.loop > 1: raise NoWay
        pre, prun = self.quiet_views(); w = self.r.randrange(4)
        if w == 0:
            lines, one, me = self.looped(self.r.randrange(1, 4)); head = 'for _ in 0..<3 {'; items = lambda e: range(3); x = None
        elif w in (1, 2):
            t, p, K, f, _, _ = self.place(['L', 'LD', 'A', 'LO', 'AO'], 'm'); x = self.name('x'); self.wrote(p); keep = list(self.env.busy); self.env.busy.append((p, 'w')); root = Root(x, ITEM[K], mut=True, star=True, depth=self.loop + 1)
            lines, one, me = self.looped(self.r.randrange(0, 3), root, lambda: self.s_assign([root], [k for _, _, _, k, _, _ in SUBS[ITEM[K]]])); self.env.busy = keep; head = f'for {x} in mut {t} {{'; items = lambda e: list(f(e).v)
        else:
            t, p, K, f, _, _ = self.place(['L', 'LD'], 'm'); x = self.name('x'); self.wrote(p); keep = list(self.env.busy); self.env.busy.append((p, 'w')); root = Root(x, ITEM[K], local=True, depth=self.loop + 1)
            lines, one, me = self.looped(self.r.randrange(1, 3), root); self.env.busy = keep; head = f'for let {x} = {t}->pop() {{'
            def items(e):
                while f(e).v: yield f(e).v.pop()
        def run(e):
            prun(e)
            try:
                for y in items(e):
                    if x: e[x] = y
                    one(e)
            except Brk as b:
                if b.args[0] != me: raise
        if x and not any(re.search(rf'\b{x}\b', l) for l in lines): raise NoWay
        return [*pre, head, *lines, '}'], run

    def s_leave(self):
        """`if c { …; return, break or continue }`"""
        if self.closed or self.group == 'muts': raise NoWay
        c, h = self.bit(); start = self.env; self.env = start.copy(); a, f = self.block(self.r.randrange(0, 2)); ways = []
        if self.ret: ways += ['return'] * 2
        if self.fails: ways += ['fail']
        if self.lids and not self.group_in_loop(): ways += ['break', 'continue']
        if not ways: raise NoWay
        w = self.r.choice(ways)
        if w == 'return': l, g = self.leave()
        elif w == 'fail': l = ['return Fail.Bad']; g = lambda e: self.throw(Ret(ERR))
        else: me = self.lids[-1]; l = [w]; g = lambda e: self.throw((Brk if w == 'break' else Cont)(me))
        self.env = start
        return [f'if {c} {{', *a, *l, '}'], lambda e: (f(e), g(e)) if h(e) else None

    def group_in_loop(self): return False
    def throw(self, x): raise x

    def leave(self):
        u, g, _, _ = self.value(self.ret)
        return [f'return {strip(u)}'], lambda e: self.throw(Ret(g(e)))

    def s_aux(self):
        """A function of its own, whose result is built in place while it reads or changes a part of what it is given."""
        if self.extra and self.r.random() < .5 or self.closed or self.it or self.depth: raise NoWay
        mut = self.r.random() < .5; K = self.r.choice(['T', 'O', 'D', 'D', 'W', 'W', 'OD', 'A']); fails = self.fails and self.r.random() < .4
        g = Gen(self.r, self.area, self.ty, self.plain, self.drop, self.base); g.sid = self.sid; g.depth = 1; g.budget = self.r.randrange(2, 6); g.room = False; g.ret = K; g.fails = fails; g.n = self.n + 100
        g.env.roots = [Root('x', 'W', mut=mut), Root('y', 'T')]; lines, run = g.whole(); self.sid = g.sid; self.tags |= g.tags
        if not re.search(r'\by\b', '\n'.join(lines)): lines.insert(0, g.add(g.dig('T', 'y'))); was = run; run = lambda e: (g.plus(e, e['y'].v), was(e))
        nm = f'§F_{"abcdefgh"[len(self.extra)]}'; more = [n for n in ('id', 'mk', 'note') if re.search(rf'§{n}\b' if n != 'note' else r'\bnote\b', '\n'.join(lines))]
        gen = '§G'
        self.extra += g.extra + [[f'fn {nm}{gen}(k: u64, x: {"mut " if mut else ""}Wide<§T>, y: §T, t: mut u64{"".join(PARAM[n] for n in more)}) {TYPE[K]}{"!Fail" if fails else ""} {{', *lines, '}']]
        if mut: a, f, p = self.mplace('W'); a = 'mut ' + a
        else: a, f, s, _ = self.view('W'); a = strip(a)
        b, h, s2, _ = self.view('T')
        if mut:
            self.need_quiet(p); self.wrote(p)
            if any(meets(p, s) for s in s2): b, h = '§mk(k)', lambda e: Loc(e['k'])
        t2 = self.place([K], 'w'); pre, runs = self.kill(t2[1]); self.wrote(t2[1]); acc = f'mut {self.acc}'
        call = f'{nm}(k, {a}, {strip(b)}, {acc}{"".join(ARG[n] for n in more)})'
        def go(e):
            for x in runs: x(e)
            e2 = {'k': e['k'], 'x': f(e), 'y': h(e), 't': e[e['acc']], 'acc': 't', 'note': e['note']}
            try: run(e2); raise AssertionError
            except Ret as x: v = x.v
            if v == ERR: raise Ret(ERR)
            t2[3](e).v = v.v
        self.changed.add(self.acc)
        return [*pre, f'{t2[0]}{".*" if t2[4] or "->at(" in t2[0] else ""} = {"try " if fails else ""}{call}'], go
    depth = 0

    def whole(self):
        """The body of a function that returns a value of self.ret: its lines and run."""
        head, hr = [], []
        for x in self.env.roots:
            if x.mut: head.append(f'{x.name}.n += 3'); hr.append(lambda e, n=x.name: setattr(e[n].v['n'], 'v', e[n].v['n'].v + 3))
        head.append(self.add('k')); hr.append(lambda e: self.plus(e, e['k']))
        self.lids = []; params = {x.name for x in self.env.roots}
        build = self.r.random() < .6 and self.ret in ('D', 'W', 'A')
        def first():
            v = self.name(); u, g, st, _ = self.value(self.ret); self.env.roots.append(Root(v, self.ret, mut=True, local=True)); self.built = v
            def run(e): e[v] = g(e)
            return [f'§V{v}§ {v}: {TYPE[self.ret]} = {strip(u)}'], run
        start = len(self.env.roots); lines, runs = [], []
        if build: a, f = first(); lines += a; runs.append(f)
        for _ in range(self.r.randrange(2, 7)):
            a, f = self.step(); lines += a; runs.append(f)
        if build and any(x.name == self.built for x in self.env.roots) and not any(self.env.known.get(self.built, 0) for _ in '1'):
            v = self.built
            for _ in range(self.r.randrange(1, 3)):
                try: a, f = self.tried(lambda: self.s_assign([x for x in self.env.roots if x.name == v], [k for _, _, _, k, _, _ in SUBS[self.ret]])); lines += a; runs.append(f)
                except NoWay: pass
            keep = [x for x in self.env.roots if x.name == v]
            if keep:
                out = [x for x in self.env.roots if v in [s[0] for s in x.src]]
                self.env.roots = [x for x in self.env.roots if x.name != v]; a, f = self.finish(params); lines += a; runs.append(f)
                if self.changed.isdisjoint([v]): pass
                lines.append(f'return {v}'); runs.append(lambda e: self.throw(Ret(cp(e[v]))))
                return head + self.vars(lines), lambda e: [f(e) for f in hr + runs]
        self.budget = 0; a, f = self.finish(params); lines += a; runs.append(f)
        a, f = self.leave(); lines += a; runs.append(f)
        return head + self.vars(lines), lambda e: [f(e) for f in hr + runs]

    def vars(self, lines): return [re.sub(r'§V(\w+)§', lambda m: 'var' if m[1] in self.changed else 'let', l) for l in lines]

    def with_env(self, env, go, **new):
        """Runs go with other settings, then puts them back."""
        old = {n: getattr(self, n) for n in new}; keep = self.env; self.env = env
        for n, v in new.items(): setattr(self, n, v)
        try: return go()
        finally:
            for n, v in old.items(): setattr(self, n, v)
            self.env = keep

    # locks, holds, tasks
    def s_lock(self):
        free = [m for m in MUTEX if m not in self.locked]
        if not self.room or not free or self.nolock or self.closed and self.r.random() < .95: raise NoWay  # in an anonymous function: `cannot-check`
        m = self.r.choice(free); w = self.r.random() < (.02 if self.closed else .7); root = Root(f's.{m}', MUTEX[m], ('s', m), mut=w, star=True, depth=self.loop); before = self.env.copy()
        self.env.roots.append(root); locked = self.locked; self.locked = locked | {m}
        kinds = [k for _, _, _, k, _, _ in SUBS[MUTEX[m]]]
        if m == 'ml': kinds = ['T']
        lines, run = self.block(self.r.randrange(1, 4), (lambda: self.s_assign([root], kinds)) if w else None); self.locked = locked
        if not self.env.gone: self.env.roots = [x for x in self.env.roots if x.name != root.name]; self.env.known = {t: s for t, s in self.env.known.items() if not t.startswith(root.name) and before.known.get(t) == s or t in before.known and s == 'fog'}
        if not any(f's.{m}' in l for l in lines): raise NoWay
        def go(e): e[root.name] = e['s'][m]; run(e)
        return [f'lock {"mut " if w else ""}s.{m} {{', *lines, '}'], go

    def s_hold(self):
        n = self.r.randrange(2, 50); c, h = self.bit(); before = dict(self.env.known); lines, run = self.block(self.r.randrange(1, 4)); fails = self.fails and not self.closed and self.r.random() < .3
        self.env.known = {t: s for t, s in self.env.known.items() if before.get(t) == s}
        def go(e):
            if fails and not h(e): e['note'].v = mix(e['note'].v, n); raise Ret(ERR)
            try: run(e)
            except Panic: raise
            except BaseException: e['note'].v = mix(e['note'].v, n); raise
            e['note'].v = mix(e['note'].v, n)
        if not lines: raise NoWay
        return [f'hold try omay(gates::gate(note, {n}), {c}) {{' if fails else f'hold gates::gate(note, {n}) {{', *lines, '}'], go

    def s_tasks(self):
        if self.group or self.locked or self.closed or self.it or self.loop > 1 or self.depth: raise NoWay
        pre, prun = [], []; self.group = self.r.choice(['muts', 'exits']); outside = list(self.env.roots); keep = list(self.env.busy); lids = self.lids; self.nolock = tl = self.r.random() < .3 and self.group == 'muts'
        fails = self.fails; self.fails = fails and self.group == 'exits'  # what a task wrote is left to chance when the block is left early
        lines, runs = [], []; late = []
        if self.r.random() < .5:
            K = self.r.choice(['T', 'O', 'D']); v = self.name(); pre.append(f'let {v}: {TYPE[K]}'); late.append((v, K))
        n = self.r.randrange(2, 5); spawns = 0; before = {x.name for x in self.env.roots}
        for j in range(n):
            if late and j == 0: a, f = self.spawn(outside, late[0]); spawns += 1
            elif tl and j == 1 and (self.plain or self.ty not in PLAIN):
                u, g, _, _ = self.value('T'); a = [f'spawn t_lock(0, s, {strip(u)})']
                def f(e, g=g): x = g(e); e['tasks'].append((lambda: setattr(e['s']['mt'], 'v', x.v), False))
                spawns += 1
            elif self.r.random() < .65:
                self.sid += 1; mine = self.sid
                try: a, f = self.tried(lambda: self.spawn(outside))
                except NoWay: continue
                if mine in self.drop: continue
                spawns += 1
            else: a, f = self.step()
            lines += a; runs.append(f)
        if not spawns: raise NoWay
        a, f = self.finish(before); lines += a; runs.append(f)
        self.group = None; self.nolock = False; self.fails = fails; self.env.busy = keep
        for v, K in late:
            self.env.roots.append(Root(v, K, local=True, depth=self.loop))
            if K == 'O': pass
        c = self.r.choice(['', ', limit: 1', ', limit: 2', ', limit: 3'])
        def go(e):
            for x in prun: x(e)
            old = e.get('tasks'); e['tasks'] = []
            try:
                for f in runs: f(e)
                todo = e['tasks']
            finally: e['tasks'] = old
            if any(bad for _, bad in todo): raise Ret(ERR)
            for f, _ in todo: f()
        return [*pre, f'taskgroup (cpu{c}) {{', *lines, '}'], go

    def s_bumps(self):
        """Tasks of a loop, and of a line after it, each given a value of its own through a `mut` interface parameter."""
        if self.group or self.locked or self.closed or self.it or self.loop > 1 or self.depth: raise NoWay
        r = self.r; xs, x, i, gave = (self.name(p) for p in 'bxng'); vals = [self.value('T')[:2] for _ in range(r.randrange(2, 5))]; m, last = r.randrange(9), r.random() < .5
        c = r.choice(['', ', limit: 1', ', limit: 2']); call = r.choice([f'spawn t_bump(mut {x}, u64({i}) + {m})', f'spawn {x}->bump(u64({i}) + {m})', f'{gave}->push(spawn t_bump_total(u64({i}) + {m}, mut {x}))'])
        total = gave in call; one = self.name('b'); T = 'Bumped<§T>'
        lines = [f'var {xs} = List<{T}>.new()', *(f'{xs}->push({T}{{ x: {strip(u)}, n: {j}, log: "" }})' for j, (u, _) in enumerate(vals)), *([f'var {gave} = List<u64>.new()'] if total else []),
                 *([f'var {one} = {T}{{ x: {xs}[0].x§C, n: 7, log: "" }}'] if last else []), f'taskgroup (cpu{c}) {{', f'    for {i}, {x} in mut {xs} {{', f'        {call}', '    }', *([f'    spawn t_bump(mut {one}, 5)'] if last else []), '}',
                 f'for {x} in {xs} {{', '    ' + self.add(f'{x}.total()'), '    ' + self.add(f'§id(0, {x}.x)'), '}', *([self.add(f'{one}.total()')] if last else []), *([self.add(f'{gave}[{len(vals) - 1}]')] if total else [])]
        def run(e):
            got = [g(e).v for _, g in vals]; sums = [mix(j, j + m) * 10 + 1 for j in range(len(vals))]
            for v, n in zip(got, sums): self.plus(e, n, v)
            if last: self.plus(e, mix(7, 5) * 10 + 1)
            if total: self.plus(e, sums[-1])
        return lines, run

    def s_spots(self):
        """Tasks given plain data through an interface parameter: a copy that later writes don't reach, then the value itself with `mut`."""
        if self.group or self.locked or self.closed or self.it or self.loop > 1 or self.depth: raise NoWay
        r = self.r; x, i, gave, s = (self.name(p) for p in 'xngb'); m, N, a = r.randrange(9), r.randrange(2, 5), r.randrange(50); c = r.choice(['', ', limit: 1', ', limit: 2']); late, made = r.random() < .5, r.random() < .5
        lines = [f'var {s} = Spot{{ n: {a}, at: [1, 2, 3] }}', f'var {gave} = List<u64>.new()', f'taskgroup (cpu{c}) {{', f'    for {i} in 0..<u64({N}) {{', f'        {gave}->push(spawn t_total({m}, {s}))', f'        {s}->bump({i} + {m})',
                 *([f'        var {x} = Spot{{ n: {i}, at: [4, 5, {i} + 6] }}', f'        {gave}->push(spawn t_total({i}, {x}))', f'        {x}.at[2] = 0'] if made else []), '    }', *([f'    spawn t_bump(mut {s}, 5)'] if late else []), '}',
                 f'for {x} in {gave} {{', '    ' + self.add(x), '}', self.add(f'{s}.total()')]
        def run(e):
            n, at = a, 3
            for j in range(N):
                self.plus(e, n * 10 + at + m); n, at = mix(n, j + m), j + m
                if made: self.plus(e, j * 10 + j + 6 + j)
            if late: n, at = mix(n, 5), 5
            self.plus(e, n * 10 + at)
        return lines, run

    def spawn(self, outside, into=None):
        r = self.r
        def arg(K):  # a place outside, read by the task to the end of the block
            for _ in range(9):
                t, f, s, direct = self.view(K, 2)
                if direct and any(t == x.name or t.startswith((x.name + '.', x.name + '[')) for x in outside): self.env.busy += [(p, 'r') for p in s]; return t, f
            u, f, _, _ = self.value(K); 
            if self.ow(K) == '§O' and (u.endswith('§C') or self.plain): return u, f
            raise NoWay
        w = r.randrange(7) if not into else 9
        if w == 0 and self.group == 'muts':
            K = r.choice('TDO'); ps = [p for p in self.places([K], 'm', [x for x in outside if x in self.env.roots]) if '(' not in p[0]]
            if not ps or self.loop: raise NoWay
            t, p, _, f, _, _ = r.choice(ps); u, g, _, _ = self.value(K); self.need_quiet(p)
            if any(meets(p, b) for b, _ in self.env.busy): raise NoWay
            self.wrote(p); self.env.busy.append((p, 'w'))
            def run(e): x, v = f(e), g(e); e['tasks'].append((lambda: setattr(x, 'v', v.v), False))
            return [f'spawn t_put(mut {t}, {strip(u)})'], run
        if w in (1, 2):
            t, p, K, f, _, _ = self.place(['L', 'LD'], 'm', [x for x in outside if x in self.env.roots]); T = ITEM[K]; put = lambda x, v: x.v.append(v); form = f'{t}->push(@@)'
        elif into: v, T = into; p = (v,); form = f'{v} = @@'
        else:
            t, p, T, f, star, _ = self.place(['T', 'O', 'D', 'D', 'W', 'OD'], 'w', [x for x in outside if x in self.env.roots])
            if 'at(' in t: raise NoWay
            put = lambda x, v: setattr(x, 'v', v.v); form = f'{t}{".*" if star or "->at(" in t else ""} = @@'
        if not into: self.need_quiet(p)
        bad = lambda e: False; tr = ''
        if T in INNER and T != 'OO' and r.random() < .6: a, g = arg(INNER[T]); c, h = self.bit(); call = f't_some({a}, {c})'; val = lambda e: (lambda x: Loc(x if h(e) else None))(cp(g(e)))
        elif T == 'D' and r.random() < .5: a, g = arg('T'); b, g2 = arg('T'); m = r.randrange(9); call = f't_duo({a}, {b}, {m})'; val = lambda e: Loc({'a': cp(g(e)), 'b': cp(g2(e)), 'n': Loc(spin(m))})
        elif self.fails and self.group == 'exits' and r.random() < .5: a, g = arg(T); c, h = self.bit(); call = f't_may({a}, {c})'; tr = 'try '; val = lambda e: cp(g(e)); bad = lambda e: not h(e)
        else: a, g = arg(T); m = r.randrange(9); call = f't_dup({a}, {m})'; val = lambda e: cp(g(e))
        if any(meets(p, b) for b, _ in self.env.busy): raise NoWay
        self.env.busy.append((p, 'w')); self.wrote(p)
        def run(e):
            x = None if into else f(e); v = val(e); b = bad(e)
            e['tasks'].append(((lambda: e.__setitem__(p[0], v)) if into else (lambda: put(x, v)), b))
        return [form.replace('@@', f'{tr}spawn {call}')], run

    # anonymous functions, iterators
    def inside(self, n, first=None, more=(), ret=None, item=None):
        """The body of an anonymous function or an iterator: all it reaches from outside is read-only; it counts in a `var` of its own."""
        u = self.name('q'); env = self.env.copy(); env.roots = [Root(x.name, x.kind, x.path, False, x.star, False, 99, x.src) for x in env.roots] + list(more); env.gone = False
        env.known = {t: ('fog' if s == 'nn' else s) for t, s in env.known.items()}
        def go():
            names = {x.name for x in env.roots}; lines, runs = [f'var {u}: u64 = 0', f'{u} = mix({u}, 0)'], []
            if first: a, f = first(); lines += a; runs.append(f)
            for _ in range(n):
                a, f = self.step(); lines += a; runs.append(f)
            a, f = self.finish(names); return lines + a, runs + [f]
        lines, runs = self.with_env(env, go, acc=u, acc_star=False, closed=self.closed or item is None, lids=[], loops=[], loop=0, ret=None, fails=False, group=None, it=item)
        def run(e):
            old = e['acc']; e['acc'] = u; e[u] = Loc(0)
            try:
                for f in runs: f(e)
            finally: e['acc'] = old
        return lines, run, u

    def closure_body(self, K):
        lines, run, u = self.inside(self.r.randrange(0, 3))
        env = self.env.copy(); env.roots = [Root(x.name, x.kind, x.path, False, x.star, False, 99, x.src) for x in env.roots]; env.known = {t: 'fog' for t in env.known}
        v, g, _, _ = self.with_env(env, lambda: self.value(K, 1), closed=True, loop=0)
        if v.endswith((')§C', ')')) and self.r.random() < .95: v = f'dup({strip(v.removesuffix("§C"))})' if v.endswith('§C') or self.snap(K) else v
        if len(lines) == 2: return [f'return {strip(v)}'], lambda e: self.throw(Ret(g(e)))
        return [*lines, f'if {u} == 9999999 {{', 'panic("no")', '}', f'return {strip(v)}'], lambda e: (run(e), self.throw(Ret(g(e))))

    def s_closure(self):
        """`read(view, fn(x) u64 { … })`"""
        if self.closed: raise NoWay
        K = self.r.choice(['T', 'O', 'D', 'W', 'A', 'OD', 'OO']); t, f, src, _ = self.view(K); x = self.name('x'); lines, run, u = self.inside(self.r.randrange(1, 4), more=[Root(x, K)])
        if not any(re.search(rf'\b{x}\b', l) for l in lines): lines.append(f'{u} = mix({u}, {self.dig(K, x)})'); tail = lambda e: setattr(e[u], 'v', mix(e[u].v, dig(K, e[x])))
        else: tail = lambda e: None
        def go(e): e[x] = f(e); run(e); tail(e); self.plus(e, e[u].v)
        y = self.name('y'); return [f'let {y}: u64 = read({strip(t)}, fn({x}: {TYPE[K]}) u64 {{', *lines, f'return {u}', '})', self.add(y)], go

    def s_closure_mut(self):
        """`upd(mut place, fn(x: mut X) { … })`"""
        if self.closed: raise NoWay
        K = self.r.choice(['T', 'O', 'D', 'W', 'D', 'W', 'A', 'AO', 'OD']); t, f, p = self.mplace(K); x = self.name('x'); pre, runs = self.kill(p); self.wrote(p); keep = list(self.env.busy); self.env.busy.append((p, 'w'))
        root = Root(x, K, mut=True, star=True); roots = self.env.roots  # an anonymous function borrows whole names: none that could reach the place it is lent
        self.env.roots = [y for y in roots if y.name[0] == 's' or y.local and y.name != p[0] or p[0] != 'b' and any(z.local and z.name == p[0] for z in roots) and y.name != p[0]]
        lines, run, u = self.inside(self.r.randrange(0, 4), lambda: self.s_assign([root], [k for _, _, _, k, _, _ in SUBS[K] if k != 'N']), [root]); self.env.busy = keep; self.env.roots = roots
        def go(e):
            for y in runs: y(e)
            e[x] = f(e); run(e)
        if not any(re.match(rf'{u} = mix\({u}, [^0]', l) for l in lines): lines = [l for l in lines if not re.search(rf'\b{u}\b', l)]
        else: lines = [*lines, f'if {u} == 9999999 {{', 'panic("no")', '}']
        return [*pre, f'upd(mut {t}, fn({x}: mut {TYPE[K]}) {{', *lines, '})'], go

    def s_iterate(self):
        """A loop over an iterator: the kit's, also written through, or one of its own."""
        if self.loop > 1: raise NoWay
        pre, prun = self.quiet_views(); w = self.r.random(); x = self.name('x'); keep = list(self.env.busy)
        if w < .3 and not self.closed or self.depth:
            t, f, p = self.mplace('W'); self.wrote(p); self.env.busy.append((p, 'w')); root = Root(x, 'T', mut=True, star=True, depth=self.loop + 1); lines, one, me = self.looped(self.r.randrange(0, 3), root, lambda: self.s_assign([root], ['T']))
            head = f'for {x} in mut {t}->ts() {{'
        else:
            t, f, src, direct = self.view('W', 1); own = w > .7 and not self.closed and not self.it and len(self.extra) < 3; self.env.busy += [(s, 'r') for s in src]
            if own: nm, I, owned, body, more = self.iterator()
            else: I, owned = 'T', False
            root = Root(x, I, local=owned, src=(), depth=self.loop + 1); lines, one, me = self.looped(self.r.randrange(1, 3), root)
            head = f'for {x} in {nm}(k, {strip(t)}{"".join(ARG[n] for n in more)}) {{' if own else f'for {x} in {t}.ts() {{'
        self.env.busy = keep
        if any(l.startswith('lock ') for l in lines) and self.r.random() < .95: raise NoWay  # refused
        if not any(re.search(rf'\b{x}\b', l) for l in lines): lines.insert(0, self.add(self.dig(root.kind, x))); seen = True
        else: seen = False
        def go(e):
            prun(e); base = f(e)
            def give(y):
                e[x] = y
                if seen: self.plus(e, dig(root.kind, y))
                one(e)
            try:
                if w >= .3 and not self.depth and own: body({'k': e['k'], 'x': base, 'acc': 'none', 'note': e['note'], 's': e.get('s'), 'yield': give})
                else:
                    v = base.v
                    for y in [lambda: v['d'].v['a'], lambda: v['q'].v, lambda: v['p'].v[0], lambda: v['p'].v[1], lambda: v['d'].v['b']]:
                        z = y()
                        if z is not None: give(z)
            except Brk as b:
                if b.args[0] != me: raise
        return [*pre, head, *lines, '}'], go

    def iterator(self):
        owned = self.r.random() < .5; I = self.r.choice(['T', 'T', 'D', 'O', 'A', 'W', 'OD']); g = Gen(self.r, self.area, self.ty, self.plain, self.drop, self.base); g.sid = self.sid; g.depth = 1; g.budget = self.r.randrange(2, 7); g.n = self.n + 300; g.lids = []; g.nolock = self.nolock
        g.room = not self.locked and self.room; env = g.env; env.roots = [Root('x', 'W')]
        g.item = (I, owned)
        lines, run, u = g.inside(self.r.randrange(1, 5), lambda: g.s_yield(), item=(I, owned)); self.sid = g.sid; self.tags |= g.tags; lines = g.vars(lines)
        nm = f'§F_{"abcdefgh"[len(self.extra)]}'; text = '\n'.join(lines); more = [n for n in ('id', 'mk', 'note', 's') if re.search({'id': '§id', 'mk': '§mk', 'note': r'\bnote\b', 's': r'\bs\.m|\bs\.rd'}[n], text)]
        self.extra.append([f'iterator {nm}§G(k: u64, x: Wide<§T>{"".join(PARAM[n] for n in more)}) {TYPE[I]}{"" if owned else " in x"} {{', *lines, f'if {u} == 9999999 {{', 'panic("no")', '}', '}'])
        return nm, I, owned, run, more

    def s_yield(self):
        if not self.it or self.locked or self.closed: raise NoWay
        I, owned = self.it
        if owned: t, f, _, _ = self.value(I)
        else: t, f, _, _ = self.view(I)
        return [f'yield {strip(t)}'], lambda e: e['yield'](f(e))

    # C
PARAM = {'id': '§P', 'mk': '§Q', 'note': ', note: Ptr<u64>', 's': ', s: Room<§T>', 'cpu': ', cpu: std::Cpu'}
ARG = {'id': '§R', 'mk': '§S', 'note': ', note', 's': ', s', 'cpu': ', cpu'}


def render(text, i, ty, generic, thread):
    T = PAY[ty]; own = generic or ty not in PLAIN
    for a, b in (('§F', f'walk{i}'), ('§P', ', id: fn(u64, §T) u64' if generic else ''), ('§Q', ', mk: fn(u64) §T' if generic else ''), ('§R', ', id' if generic else ''), ('§S', ', mk' if generic else ''), ('§G', f'<T: std::Clone{" & std::AnyThread" if thread else ""}>' if generic else ''), ('§T', 'T' if generic else T), ('§X', ty), ('§id', 'id' if generic else f'id_{ty}'),
                 ('§mk', 'mk' if generic else f'mk_{ty}'), ('§O', 'own ' if own else '')): text = text.replace(a, b)
    while '§C' in text: text = text.replace('§C', '.clone()' if own else '')
    return text


@functools.lru_cache(4)
def accepted(area, seed, i):
    """(attempt, function) of the first attempt that gives a function whole."""
    return next((got for got in ((n, attempt_at(area, seed, i, n)) for n in range(60)) if got[1]), (0, None))


def made(area, seed, i, drop=()):
    attempt, whole = accepted(area, seed, i)
    return attempt_at(area, seed, i, attempt, drop) if whole and drop else whole


def attempt_at(area, seed, i, attempt, drop=()):
    r = random.Random(f'{seed}/{area}/{i // 2}'); plain = r.random() < .5
    alone = plain or r.random() < .35  # no generic twin
    if alone: r = random.Random(f'{seed}/{area}/{i}/p')
    ty = r.choice([t for t in PAY if t in PLAIN or not plain]); generic = not alone and i % 2 == 0
    if alone and ty in PLAIN: plain = True
    r.seed(f'{r.random()}/{attempt}')
    g = Gen(r, area, ty, plain, drop, f'{seed}/{i if alone else i // 2}/{attempt}', alone); g.ret = r.choice(['T', 'O', 'D', 'D', 'W', 'W', 'OD', 'OO', 'A']); g.fails = r.random() < .4
    g.env.roots = [Root('b', 'H', mut=r.random() < .85)]; bmut = g.env.roots[0].mut
    try: lines, run = g.whole()
    except NoWay: return None
    want = []
    try:
        for k in range(KS):
            b, s = nest_of(k), room_of(k); e = {'k': k, 'b': b, 's': s, 't': Loc(0), 'acc': 't', 'note': Loc(0)}
            try: run(e); raise AssertionError('no return')
            except Ret as x: v = x.v
            t = mix(e['t'].v, 2 if v == ERR else dig(g.ret, v)); t = mix(mix(t, dig('H', b)), e['note'].v)
            if g.room:
                q = 0
                for m in MUTEX: q = mix(q, dig(MUTEX[m], s[m]))
                t = mix(t, q)
            want.append(t)
    except Panic: return None
    text = '\n'.join(l for x in [*g.extra, lines] for l in x); thread = 't_' in text
    more = [n for n in ('id', 'mk', 'note', 's', 'cpu') if re.search({'id': '§id', 'mk': '§mk', 'note': r'\bnote\b', 's': r'\bs\.m|\bs\.rd|, s[,)]', 'cpu': r'\(cpu|, cpu\)'}[n], text)]
    fn = [f'fn walk{i}§G(k: u64, b: {"mut " if bmut else ""}Nest<§T>, t: mut u64{"".join(PARAM[n] for n in more)}) {TYPE[g.ret]}{"!Fail" if g.fails else ""} {{', *lines, '}']
    fns = []
    for f in [*g.extra, fn]:
        fns += [*indent('\n'.join(f).split('\n')), '']
    sim = 'cpu' in more and i % 4 < 2
    test = [f'test "f{i}"{" (sim: testing::World)" if sim else " (io: std::Io)" if "cpu" in more else ""} {{', *(['let cpu: std::Cpu = sim.io().cpu()' if sim else 'let cpu: std::Cpu = io.cpu()'] if 'cpu' in more else []),
            f'let want: [{KS}]u64 = [{", ".join(map(str, want))}]', 'for j, w in want {', f't{i}(j, w{", cpu" if "cpu" in more else ""})', '}', '}']
    args = {'id': f', id_{ty}' if generic else '', 'mk': f', mk_{ty}' if generic else '', 'note': ', note', 's': ', s', 'cpu': ', cpu'}; R = TYPE[g.ret].replace('§T', PAY[ty]); d = lambda x: f'id_{ty}(0, {x})' if g.ret == 'T' else f'dig_{g.ret.lower()}(id_{ty}, {x})'
    one = [f'fn t{i}(j: usize, want: u64{", cpu: std::Cpu" if "cpu" in more else ""}) {{', 'let k: u64 = u64(j)', f'{"var" if bmut else "let"} b: Nest<{PAY[ty]}> = nest_of(mk_{ty}, k)', *([f'let s: Room<{PAY[ty]}> = room_of(mk_{ty}, k)'] if g.room else []), 'var t: u64 = 0', 'var noted: u64 = 0', 'let note: Ptr<u64> = ptr::of(mut noted)',
           f'let v: {R}{"!Fail" if g.fails else ""} = walk{i}(k, {"mut " if bmut else ""}b, mut t{"".join(args[n] for n in more)})', 'if stir(k) == 4 {', 'panic("no")', '}',
           *(['if v.error != null {', 't = mix(t, 2)', '} else {', f't = mix(t, {d("v")})', '}'] if g.fails else [f't = mix(t, {d("v")})']), f't = mix(mix(t, dig_h(id_{ty}, b)), ptr::read(note))', *([f't = mix(t, dig_room(id_{ty}, s))'] if g.room else []),
           'if t != want {', f'panic("f{i} k=${{k}} got ${{t}} want ${{want}}")', '}', '}', '']
    out = render('\n'.join(fns), i, ty, generic, thread).split('\n') + indent(one) + indent(test) + ['']
    return Function(i, out, tuple(sorted(g.tags)))


# Structs that hold views. A generic function can't build one yet, so each payload has its own.
HOLDERS = '''fn turned_§X(_: u64, x: Duo<§T>) Duo<§T>§I {
    let out: Duo<§T> = Duo<§T>{ a: x.b, b: x.a, n: x.n }
    return out
}

fn ends_§X(_: u64, x: Wide<§T>) Duo<§T>§I {
    let out: Duo<§T> = Duo<§T>{ a: x.p[1], b: x.d.a, n: x.n }
    return out
}

fn ends_if_§X(_: u64, x: Wide<§T>, yes: bool) ?Duo<§T>§I {
    if yes {
        let out: Duo<§T> = Duo<§T>{ a: x.d.b, b: x.p[0], n: x.d.n }
        return out
    }
    return x.o
}

fn ends_or_§X(_: u64, x: Wide<§T>, yes: bool) Duo<§T>!Fail§I {
    let out: Duo<§T> = ends_§X(0, x)
    if yes {
        return out
    }
    return Fail.Bad
}

fn held_§X(_: u64, x: Nest<§T>) Held<§T>§I {
    let out: Held<§T> = Held<§T>{ d: x.h.d, q: x.g.q, o: x.h.o, w: x.g.w, n: x.n }
    return out
}
'''


def kit_test():
    out = []
    for ty in PAY:
        T = PAY[ty]
        if ty in PLAIN | HOLD: out += HOLDERS.replace('§X', ty).replace('§T', T).replace('§I', '' if ty in PLAIN else ' in x').split('\n')
        if ty in PLAIN | HOLD: out += [f'test "kit holders {ty}" {{', f'    let b: Nest<{T}> = nest_of(mk_{ty}, 1)', f'    let r: Duo<{T}>!Fail = ends_or_{ty}(0, b.g, true)', f'    testing::expect(r.error == null && ends_if_{ty}(0, b.g, true) != null && dig_d(id_{ty}, turned_{ty}(0, b.h.d)) != 1 && dig_e(id_{ty}, held_{ty}(0, b)) != 1)', '}', '']
        out += [f'test "kit {ty}" {{', f'    var b: Nest<{T}> = nest_of(mk_{ty}, 1)', f'    let s: Room<{T}> = room_of(mk_{ty}, 1)', f'    testing::expect(dig_h(id_{ty}, b) + dig_room(id_{ty}, s) != 1)',
                f'    put(mut b.g.d.a, trade(mut b.wide(true).d.b, mk_{ty}(3)))'.replace('b.wide', 'b->wide'), f'    testing::expect(dig_t(id_{ty}, b.g.d.a) == 102 && dig_n(3) == 3)', '}', '']
    out += ['test "kit" (io: std::Io) {', '    let cpu: std::Cpu = io.cpu()', '    var b: Nest<Rec> = nest_of(mk_rec, 1)', '    let s: Room<Rec> = room_of(mk_rec, 1)', '    var noted: u64 = 0', '    let note: Ptr<u64> = ptr::of(mut noted)', '    hold gates::gate(note, 2) {', '        testing::expect(on(1, 2) || stir(1) != 4 || t_ferry(mk_rec(1), cpu) != null)', '    }',
            '    taskgroup (cpu) {', '        b.h.d = spawn t_duo(b.g.d.a, b.g.d.b, 2)', '        b.h.q = spawn t_some(b.g.d.a, true)', '        b.xs->push(spawn t_dup(b.g.d.a, 2))', '        spawn t_put(mut b.h.p[0], mk_rec(3))', '        spawn t_lock(0, s, mk_rec(4))', '    }',
            '    let r: Rec!Fail = t_may(b.g.d.a, true)', '    let r2: Rec!Fail = omay(mk_rec(1), true)', '    testing::expect(r.error == null && r2.error == null && may(b.g.d.a, true).error == null && some(b.g.d.a, true) != null)', '    testing::expect(some_of(b.g.q, false) == null && some_of(b.g.q, true) != null && osome_of(b.g.q.clone(), false) == null)',
            '    b.g = rewide(0, b.h, redo(0, b.g.d, b.h.d.a, true), true)', '    b.g.d = dup(b.wide(true).duo())', '    put(mut b->wide(true)->duo()->nth(true), thru(mk_rec(2)))', '    put(mut b.g->any(true), make(fn() Rec {', '        return mk_rec(4)', '    }))',
            '    upd(mut slot(mut b.g.d.a), fn(x: mut Rec) {', '        x.* = mk_rec(8)', '    })', '    for x in mut b.g->ts() {', '        x.* = mk_rec(1)', '    }',
            '    testing::expect(read(look(b.g.maybe(true)), fn(x: ?Rec) u64 {', '        return dig_o(id_rec, x)', '    }) == 1 && id_rec(0, pick(b.g.d.nth(true), 2)) == 1)', '}', '']
    return '\n'.join(out)


@functools.cache
def kit():
    return KIT + '\n' + kit_test()


class Statements(Area):
    statements = 89

    def __init__(self, name, modes=()):
        self.name, self.modes = name, modes
        self.files = {'src/gates/gates.kova': GATES}

    def prelude(self, functions): return kit()
    def made(self, seed, number, drop=()): return made(self.name, seed, number, drop)


AREAS = [Statements(name, ('test --sanitize=thread',) if name == 'sync' else ()) for name in NAMES]

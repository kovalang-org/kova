"""Exhaust small scheduler programs, including infinite polling schedules.

A step ends at a lock boundary, publication of a saved stack or a note exchange.
Carriers are interchangeable: a continuation belongs to its stack, never to the
thread that saved it. A carrier between saving and dispatch still owns its slot.
The queue model treats a finite delay as a choice of when to dispatch.
Check separately that a looker can't keep renewing that delay.
I/O has separate places but the same carriers and looker. Ignore allocation
failure and assume fair OS threads, finite runtime critical sections and
advancing time. Check the turn rule rather than assuming fair selection.
"""
from itertools import permutations
from typing import NamedTuple


class Group(NamedTuple):
    kind: str
    places: int  # -1 for unlimited
    live: int = 0
    pending: tuple = ()
    stopped: bool = False
    joiner: int = -1


class State(NamedTuple):
    groups: tuple
    stacks: tuple  # (status, continuation) indexed by stack, zero is main
    running: int = 0
    carriers: int = 0  # between stacks, with a slot
    loose: int = 0  # between stacks, without a slot
    looking: bool = False
    ready: tuple = ()
    woken: tuple = ()
    io: tuple = ()
    io_running: int = 0
    io_carriers: int = 0
    events: frozenset = frozenset()
    panic: str = ''
    passes: int = 0  # consecutive poll quanta that passed the same ready head

    def stack(self, i, status, code):
        return self._replace(stacks=replace(self.stacks, i, (status, code)))

    def group(self, g, **fields):
        return self._replace(groups=replace(self.groups, g, self.groups[g]._replace(**fields)))

    def free(self, status):
        if status == 'cpu':
            return self._replace(carriers=self.carriers + 1)
        if status == 'io':
            return self._replace(io_carriers=self.io_carriers + 1)
        if status == 'main':
            return self._replace(loose=self.loose + 1)
        return self

    def wake(self, i, limit):
        status, code = self.stacks[i]
        assert status.startswith('park:')
        if status == 'park:root':
            return self.stack(i, 'main', code)
        return self.enqueue(i, status[5:], code, limit)

    def enqueue(self, i, kind, code, limit):
        return self.publish(i, kind, code).signal(limit)

    def publish(self, i, kind, code):
        if kind == 'io':
            return self.stack(i, 'io-ready', code)._replace(io=self.io + (i,))
        if kind == 'main':
            return self.stack(i, 'loose', code)
        return self.stack(i, 'queued', code)._replace(woken=self.woken + (i,))

    def signal(self, limit):
        if not self.looking and self.work(limit):
            return self._replace(looking=True)
        return self

    def work(self, limit):
        return (self.stacks[0][0] == 'loose' or (self.running < limit and bool(self.ready or self.woken))
                or (self.io_running < min(limit, 4) and bool(self.io)))


def replace(items, i, value):
    return items[:i] + (value,) + items[i + 1:]


class Program:
    def __init__(self, body, limit, fault, host):
        self.limit = limit
        self.fault = fault
        self.tasks = [None]
        self.groups = []
        code = self.compile(body)
        # A program consisting of one outer I/O block includes its
        # opener in the place count. Nested blocks don't add a place.
        outer = not host and len(body) == 1 and body[0][0] == 'io'
        root = 'cpu' if host else 'io' if outer else 'main'
        stacks = ((root, code),) + (('unused', ()),) * (len(self.tasks) - 1)
        self.start = State(tuple(self.groups), stacks, int(host), io_running=int(outer))

    def compile(self, body):
        code = []
        for op in body:
            if op[0] not in ('cpu', 'io'):
                code.append(op)
                continue
            kind, places, children = op
            g = len(self.groups)
            self.groups.append(Group(kind, places or -1))
            for child in children:
                body = self.compile(child)
                code.append(('spawn', len(self.tasks)))
                self.tasks.append((g, body))
            code.extend([('sw',), ('join', g)])
        return tuple(code)

    def submit(self, s, t):
        g, _ = self.tasks[t]
        if s.groups[g].kind == 'io':
            return s.enqueue(t, 'io', (('start', t),), self.limit)
        return s._replace(ready=s.ready + (t,)).signal(self.limit)

    def take(self, s, poll=False):
        # Passing an unstarted task starts its clock. Successive poll switches
        # are at least one quantum apart. Even if W grows, it cannot exceed
        # the number of stacks in this program. Allow either order before the
        # latest possible deadline, and extra delay for non-poll dispatches.
        passes = s.passes if poll and s.ready else 0
        due = passes >= 1 + len(s.stacks) // self.limit
        if s.woken and (not due or self.fault == 'starve'):
            skipped = passes + 1 if poll and s.ready and not due else 0
            t = s.woken[0]
            status, code = s.stacks[t]
            assert status == 'queued'
            yield s.stack(t, 'cpu', code)._replace(woken=s.woken[1:], passes=skipped)
        if s.ready:
            t = s.ready[0]
            assert s.stacks[t][0] == 'unused'
            yield s.stack(t, 'cpu', (('start', t),))._replace(ready=s.ready[1:], passes=0)

    def dispatch(self, s, held):
        # Reserve and pass on the responsibility to look in one critical
        # section. A carry with a slot can instead release it to run main.
        for result in self.reserve(s, held):
            if self.fault == 'lost':
                yield result
            elif self.fault == 'double' and result.running > s.running:
                yield result._replace(running=result.running + 1)
            else:
                yield result.signal(self.limit)

    def reserve(self, s, held):
        if s.stacks[0][0] == 'loose':
            yield s.stack(0, 'main', s.stacks[0][1])._replace(running=s.running - held)
            return
        # Either order when both classes have room: even if the carrier
        # takes the other one, a looker has to remain.
        io = s.io and s.io_running < min(self.limit, 4)
        if io:
            i = s.io[0]
            yield s.stack(i, 'io', s.stacks[i][1])._replace(
                io=s.io[1:], io_running=s.io_running + 1, running=s.running - held)
        if (held or s.running < self.limit) and (s.ready or s.woken):
            yield from self.take(s._replace(running=s.running + (not held)))
        elif not io:
            yield s._replace(running=s.running - held)

    def execute(self, s, i, status, code):
        cpu = status == 'cpu'
        if not code:
            yield s.stack(i, 'done', ()).free(status)
            return
        op, rest = code[0], code[1:]
        action = op[0]
        after = s.stack(i, status, rest)
        if action == 'spawn':
            t = op[1]
            g, _ = self.tasks[t]
            group = s.groups[g]
            counted = after.group(g, live=group.live + 1)
            if group.places == -1:
                yield counted.stack(i, status, (('submit', t),) + rest)
            elif group.stopped:
                yield counted.stack(i, status, (('end', g, 1, False),) + rest)
            elif group.places == 0:
                yield counted.group(g, pending=group.pending + (t,))
            else:
                yield self.submit(counted.group(g, places=group.places - 1), t)
        elif action == 'submit':
            yield self.submit(after, op[1])
        elif action == 'start':
            g, body = self.tasks[op[1]]
            if s.groups[g].stopped:
                body = ()
            if body and body[-1] == ('fail',):
                yield s.stack(i, status, body[:-1] + (('cancel', g),) + rest)
            else:
                yield s.stack(i, status, body + (('end', g, 1, True),) + rest)
        elif action == 'cancel':
            g = op[1]
            count = 1 + len(s.groups[g].pending)
            yield s.group(g, pending=(), stopped=True).stack(i, status, (('end', g, count, True),) + rest)
        elif action == 'end':
            _, g, n, admitted = op
            group = s.groups[g]
            live = group.live - n
            assert live >= 0
            result = after.group(g, live=live)
            promote = admitted and group.pending
            if promote:
                result = self.submit(result.group(g, pending=group.pending[1:]), group.pending[0])
            elif admitted and group.places >= 0:
                result = result.group(g, places=group.places + 1)
            j = group.joiner
            if j >= 0 and (not live or (promote and s.stacks[j][0] == 'park:cpu')):
                result = result.group(g, joiner=-1).wake(j, self.limit)
            yield result
        elif action == 'join':
            g = op[1]
            group = s.groups[g]
            if not group.live:
                yield after
                return
            t = next((t for t in s.ready if self.tasks[t][0] == g), None)
            if t and (cpu or (status == 'main' and s.running < self.limit)):
                helped = s._replace(passes=0, ready=tuple(x for x in s.ready if x != t))
                if cpu:
                    yield helped.stack(i, 'cpu', (('start', t),) + code)
                    # A fresh stack takes the whole join when room runs out.
                    apart = (('start', t), ('join', g), ('return', i))
                    yield helped.stack(i, 'apart', rest).publish(t, 'cpu', apart).free(status)
                    return
                yield helped.stack(i, 'cpu', (('start', t), ('release',)) + code)._replace(running=s.running + 1)
            assert group.joiner == -1
            # The one joiner outside a task can sleep on its own thread.
            # It holds no slot; completion wakes it without a dispatch.
            if status == 'main':
                yield s.group(g, joiner=i).stack(i, 'park:root', code)
            else:
                yield s.group(g, joiner=i).stack(i, 'park:' + status, code).free(status)
        elif action == 'return':
            assert s.stacks[op[1]][0] == 'apart'
            yield after.enqueue(op[1], 'cpu', s.stacks[op[1]][1], self.limit)
        elif action == 'release':
            # A joiner can release and immediately reacquire for its next
            # child in the same critical section. No slot became available.
            assert rest[0][0] == 'join'
            g = rest[0][1]
            t = next((t for t in s.ready if self.tasks[t][0] == g), None)
            if t:
                yield s.stack(i, 'cpu', (('start', t),) + code)._replace(
                    ready=tuple(x for x in s.ready if x != t), passes=0)
            yield s.stack(i, 'main', rest)._replace(running=s.running - 1).signal(self.limit)
        elif action == 'block':
            yield s.stack(i, 'system', rest)._replace(running=s.running - 1).signal(self.limit)
        elif action in ('sw', 'poll'):
            if action == 'sw' or op[1] in s.events:
                yield after
            # No timer is needed if every queued stack fits a spare
            # slot. The looker can dispatch them without any polls.
            demand = s.ready or s.running + len(s.woken) > self.limit
            if cpu and demand and (action == 'sw' or op[1] not in s.events):
                for taken in self.take(s, poll=action == 'poll'):
                    yield taken.enqueue(i, status, rest if action == 'sw' else code, self.limit)
        elif action == 'accept':
            # Give the queue a turn. The leaving carrier itself will
            # dispatch and signal any remaining work, even on one CPU.
            assert status == 'io'
            yield s.publish(i, status, rest).free(status) if s.io else after
        elif action == 'wait':
            if s.events.intersection(op[1:]):
                yield after
            else:
                yield s.stack(i, 'saving:' + status, code)
        elif action == 'set':
            yield after._replace(events=s.events | {op[1]})
        elif action == 'panic':
            yield s._replace(panic=op[1])
        else:
            raise ValueError(op)

    def steps(self, s):
        # A submitter may dispatch on the looker's behalf with at least
        # two jobs and two slots. Work necessarily remains, so the same
        # looker is rearmed. This is the same transition, with no gap
        # between submit and dispatch.
        # A notifier outside the scheduler can likewise wake and then
        # dispatch in one step, rearming if work remains.
        if s.looking:
            yield from self.dispatch(s._replace(looking=False), False)
        if s.carriers:
            yield from self.dispatch(s._replace(carriers=s.carriers - 1), True)
        if s.io_carriers:
            yield from self.dispatch(s._replace(io_carriers=s.io_carriers - 1, io_running=s.io_running - 1), False)
        if s.loose:
            yield from self.dispatch(s._replace(loose=s.loose - 1), False)
        for i, (status, code) in enumerate(s.stacks):
            if status in ('main', 'cpu', 'io'):
                yield from self.execute(s, i, status, code)
            elif status == 'system':
                if s.running < self.limit:
                    yield s.stack(i, 'cpu', code)._replace(running=s.running + 1)
                else:
                    yield s.enqueue(i, 'cpu', code, self.limit)
            elif status.startswith('saving:'):
                # The notifier can win before publication. Then this carrier
                # resumes immediately and no second carrier may take the stack.
                kind = status[7:]
                if s.events.intersection(code[0][1:]):
                    yield s.stack(i, kind, code[1:])
                else:
                    yield s.stack(i, 'park:' + kind, code).free(kind)
            elif status.startswith('park:') and code and code[0][0] == 'wait':
                if s.events.intersection(code[0][1:]):
                    yield s.wake(i, self.limit)

    def check(self, s):
        assert s.running == s.carriers + sum(k in ('cpu', 'saving:cpu') for k, _ in s.stacks), 'slot accounting'
        assert 0 <= s.running <= self.limit
        assert s.io_running == s.io_carriers + sum(k in ('io', 'saving:io') for k, _ in s.stacks)
        assert 0 <= s.io_running <= min(self.limit, 4)
        assert sorted(s.io) == [i for i, (k, _) in enumerate(s.stacks) if k == 'io-ready']
        assert not s.work(self.limit) or s.looking or s.carriers or s.io_carriers, 'lost wake'
        assert sorted(s.woken) == [i for i, (k, _) in enumerate(s.stacks) if k == 'queued']
        for t in s.ready:
            j = s.groups[self.tasks[t][0]].joiner
            assert j < 0 or s.stacks[j][0] != 'park:cpu', 'join stranded on unstarted child'


def unfair(component):
    # Finite programs: only polling can repeat. In a recurrent component a
    # non-polling runnable stack cannot advance (its PC would never return).
    # A cycle ignoring this stack forever requires an unfair OS schedule.
    first = component[0]
    for i, (kind, code) in enumerate(first.stacks):
        if kind in ('main', 'cpu', 'io') and (not code or code[0][0] != 'poll'):
            if all(s.stacks[i] == (kind, code) for s in component):
                return True
    return False


def explore(program):
    # Tarjan's algorithm. No depth, time or state cutoff.
    seen = {}
    active = set()
    path = []
    ends = cycles = 0
    panics = set()

    def visit(s):
        nonlocal ends, cycles
        program.check(s)
        low = seen[s] = len(seen)
        active.add(s)
        path.append(s)
        terminal = True
        if s.panic:
            panics.add(s.panic)
        else:
            for nxt in program.steps(s):
                terminal = False
                if nxt not in seen:
                    low = min(low, visit(nxt))
                elif nxt in active:
                    low = min(low, seen[nxt])
                assert s != nxt, ('livelock', s)
        if terminal:
            ends += 1
            if not s.panic:
                assert not (s.running or s.ready or s.woken or s.io_running or s.io or any(g.live for g in s.groups)), ('deadlock', s)
                assert all(k in ('done', 'unused') for k, _ in s.stacks), ('stranded', s)
        if low == seen[s]:
            component = []
            while True:
                t = path.pop()
                active.remove(t)
                component.append(t)
                if t == s:
                    break
            if len(component) > 1:
                cycles += 1
                assert unfair(component), 'starvation'
        return low

    visit(program.start)
    assert ends
    return len(seen), cycles, panics


L = ()
sw = ('sw',)
F = ('fail',)


def cpu(*children, l=0):
    return ('cpu', l, children)


def io(*children):
    return ('io', 0, children)


P = {
    'flat 3': (cpu(L, L, L),),
    'flat 3 switching': (cpu((sw,), (sw,), (sw,)),),
    'tree 2x2': (cpu((cpu(L, L),), (cpu(L, L),)),),
    'chain of joins': (cpu((cpu((cpu(L, L),)),)),),
    'limit 1': (cpu((cpu(L, L, L, l=1),)),),
    'limit 1, two groups': (cpu((cpu(L, L, l=1),), (cpu(L, L, l=1),)),),
    'limit 2 of 4, switching': (cpu((cpu((sw,), L, L, L, l=2),)),),
    'fail with pending': (cpu((cpu((sw, F), L, L, l=1),)),),
    'fail, tree': (cpu((cpu((F,), (sw,)),), (sw, F)),),
    'io in cpu': (cpu((io(L, L),), (sw,)),),
    'cpu in io in cpu': (cpu((io((cpu(L, L),), L),)),),
    'accept with work queued': (io((('accept',), ('accept',)), L, L),),
    'io relay': (io((('wait', 'byte'),), (('set', 'byte'),)),),
    'io and cpu': (io((cpu((('wait', 'byte'),),),), (('set', 'byte'),)),),
    'io handlers': (io((cpu(L, L),), (cpu(L),)),),
    'wait for a later task': (cpu((('wait', 'a'),), (('wait', 'a'),), (('set', 'a'),)),),
    'ping-pong': (cpu((('set', 'a'), ('wait', 'b')), (('wait', 'a'), ('set', 'b')), L),),
    'wait inside a tree': (cpu((cpu((('wait', 'a'),), L),), (cpu((('set', 'a'),), L),)),),
    'poll for a later task': (cpu((('poll', 'a'),), (('poll', 'a'),), (('set', 'a'),)),),
    'stop races delivery': (cpu((('wait', 'message', 'stop'),), (('set', 'stop'),), (('set', 'message'),)),),
    'blocked thread': (cpu((('block',),), (sw,)),),
    'panic after wake': (cpu((('wait', 'a'), ('panic', 'child')), (('set', 'a'),)),),
    'panic in main': (cpu(L,), ('panic', 'main')),
}


class Poll(NamedTuple):
    # One operation, then another on the same fd. A kernel record can
    # outlive its arm. Start cold or asleep on a later deadline.
    token: int = 1
    phase: str = 'checking'
    readable: bool = False
    buffered: int = 0
    armed: bool = False
    ready: bool = False
    posted: bool = False
    sleeping: int = 3  # -1 unclaimed, 0 processing, else time of return
    now: int = 0
    dispatched: str = ''  # returning writer or looker taking another job

    def steps(self, fault):
        if self.phase == 'checking':
            yield self._replace(phase='saving', armed=True,
                                posted=self.posted or (self.sleeping > self.token and fault != 'late'))
        if self.phase == 'saving':
            yield self._replace(phase='running' if self.ready and fault != 'early' else 'parked')
        if self.phase == 'running':
            # Close removes the arm under the poll lock before fd reuse.
            yield self._replace(phase='checking' if self.token == 1 else 'done', token=self.token + 1,
                                readable=False, ready=False, armed=False)
        if not self.ready:
            if not self.readable:
                yield self._replace(readable=True)
            if self.phase != 'checking':
                yield self.notify()  # stop (doesn't remove the timer or fd)
        if self.sleeping < 0:
            # Either the leaving carrier or a looker sees the arm. No
            # post is needed: the cutoff is read after claiming the poll.
            if self.armed:
                yield self._replace(sleeping=self.token)
                # A writer can return before that looker gets the lock on
                # every transfer. Model one return with no queued starts.
                if self.phase == 'parked':
                    if self.now < self.token:
                        yield self._replace(now=self.now + 1)
                    # A succession of lookers can each take a CPU job
                    # and leave the same poll to the next one. Like a
                    # returning writer, each must sample before leaving.
                    for dispatch in ('lend', 'sample'):
                        s = self
                        if fault != dispatch and (self.readable or self.now >= self.token):
                            s = self.notify()._replace(armed=False)
                        yield s._replace(dispatched=dispatch)
        elif self.sleeping:
            if self.armed and self.readable:
                yield self._replace(buffered=self.token, sleeping=0)
            if self.posted:
                yield self._replace(posted=False, sleeping=0)
            if self.now >= self.sleeping:
                yield self._replace(sleeping=0)
            elif self.now < self.token:
                yield self._replace(now=self.now + 1)
        else:
            # Only the current token may retire the operation, even when
            # the kernel returned the previous token before the close.
            match = self.buffered and (self.buffered == self.token or fault == 'reuse')
            s = self._replace(buffered=0)
            if self.armed and (match or self.now >= self.token):
                assert not match or self.buffered == self.token, 'stale event'
                s = s.notify()._replace(armed=False)
            if s.armed:
                yield s._replace(sleeping=s.token)
            else:
                yield s._replace(sleeping=3)
                yield s._replace(sleeping=-1)

    def notify(self):
        return self._replace(ready=True, phase='running' if self.phase == 'parked' else self.phase)


def check_poll(fault=None):
    seen = set()
    work = [Poll(), Poll(sleeping=-1)]
    while work:
        s = work.pop()
        if s in seen or s.phase == 'done':
            continue
        seen.add(s)
        if s.dispatched:
            assert s.ready or (not s.readable and s.now < s.token), 'starved poll: ' + s.dispatched
            continue
        if s.armed and not s.ready and s.now >= s.token:
            assert s.sleeping <= s.token or s.posted, 'missed deadline'
        assert s.phase != 'parked' or not s.ready, 'lost event'
        assert s.phase != 'running' or s.ready
        work.extend(s.steps(fault))
    return len(seen)


def check_nap(fault=None):
    # The looker checks under the lock. After it publishes the duration,
    # unlocking with urgent work clears the word, even before futex entry.
    # One spare CPU slot on a two-CPU machine; the poller has started.
    for arrival in ('before', 'after'):
        for kind in ('outside', 'inside', 'start', 'resume', 'idle pool', 'io burst', 'cpu burst', 'feed'):
            for spare_io in (False, True):
                outside = kind == 'outside'
                poll = (outside or kind == 'inside') and (spare_io or (outside and fault != 'capacity'))
                running = int(kind != 'idle pool')
                ready = 2 if kind == 'cpu burst' else int(kind == 'start')
                woken = kind in ('resume', 'idle pool', 'feed')
                compute = ready or woken
                io = 2 if kind == 'io burst' and spare_io else 0
                many = ((ready > 1 and fault != 'cpu burst') or (io > 1 and fault != 'io burst') or
                        (woken and ((not running and fault != 'idle pool') or (kind == 'feed' and fault != 'feed'))))
                urgent = (poll and (outside or fault == 'eager')) or many
                if arrival == 'before':
                    nap = 50 if ready else 300 if compute and fault != 'long' else 1000
                    if urgent and fault != 'before':
                        nap = 0
                else:
                    nap = 1000
                    if fault != 'after' and (urgent or (compute and fault != 'interrupt')):
                        nap = 0
                assert not outside or not nap, 'delayed outside poll'
                assert kind != 'inside' or nap, 'extra poller'
                assert kind != 'idle pool' or not nap, 'idle pool'
                assert not compute or nap < 1000, 'delayed computation'
                if kind in ('cpu burst', 'feed') or io:
                    assert not nap, 'delayed burst'

    # One nap with room for either kind of work. Test each remaining
    # obligation alone: another one can only prevent renewal sooner.
    # A poll records the push count *before* delivering its events.
    kinds = ('cpu', 'io', 'poll')
    actions = (*kinds, 'push')
    for n in range(len(actions) + 1):
        for during in permutations(actions, n):
            seen = pushes = 1
            turns = dict.fromkeys(kinds, seen)
            for action in during:
                if action != 'poll':
                    pushes += 1
                if action in turns:
                    turns[action] = pushes
            if seen == pushes and fault != 'quiet':
                continue  # Dispatch, or retire if all the work is gone.
            assert during, 'idle looker'
            for kind in (*kinds, 'main', 'start'):
                main = kind == 'main'
                # An unstarted task already eligible at the start of
                # the nap made work true; a new one may wait once.
                work = kind == 'start'
                if ((main and fault != 'main') or (work and fault != 'start') or
                        (kind in turns and turns[kind] <= seen and fault != kind)):
                    continue
                assert kind in during, 'stranded ' + kind


def check_guards(check, faults):
    for fault, message in faults:
        try:
            check(fault)
        except AssertionError as error:
            if str(error) != message:
                raise
            print('detected:', message, flush=True)
        else:
            raise AssertionError(fault)


def main():
    check_nap()
    check_guards(check_nap, [('capacity', 'delayed outside poll'), ('before', 'delayed outside poll'),
                             ('after', 'delayed outside poll'), ('eager', 'extra poller'),
                             ('idle pool', 'idle pool'), ('long', 'delayed computation'),
                             ('interrupt', 'delayed computation'), ('feed', 'delayed burst'),
                             ('cpu burst', 'delayed burst'), ('io burst', 'delayed burst'),
                             ('main', 'stranded main'), ('start', 'stranded start'),
                             ('quiet', 'idle looker'), ('cpu', 'stranded cpu'),
                             ('io', 'stranded io'), ('poll', 'stranded poll')])
    print('poller', check_poll(), flush=True)
    check_guards(check_poll, [('late', 'missed deadline'), ('reuse', 'stale event'),
                              ('early', 'lost event'), ('lend', 'starved poll: lend'),
                              ('sample', 'starved poll: sample')])
    for fault, message, name, limit in [
        ('lost', 'lost wake', 'flat 3', 2),
        ('double', 'slot accounting', 'flat 3', 2),
        ('starve', 'starvation', 'poll for a later task', 1),
    ]:
        try:
            explore(Program(P[name], limit, fault, False))
        except AssertionError as error:
            if str(error) != message:
                raise
            print('detected:', message, flush=True)
        else:
            raise AssertionError(fault)
    for host, limits, names in [(False, (1, 2, 3), P), (True, (2,), ('flat 3', 'limit 1', 'tree 2x2'))]:
        for limit in limits:
            for name in names:
                states, cycles, panics = explore(Program(P[name], limit, None, host))
                if name.startswith('panic'):
                    assert panics == {'main' if name == 'panic in main' else 'child'}
                print('host' if host else 'main', limit, name, states, cycles, flush=True)


if __name__ == '__main__':
    main()

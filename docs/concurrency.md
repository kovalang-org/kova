---
id: concurrency
title: Concurrency, Channels, and Mutexes
section: language
summary: taskgroup and spawn, what a task may borrow, channels, mutexes, cancellation and signals, std::AnyThread
aliases: [async, await, goroutine, thread, threads, spawn, taskgroup, waitgroup, errgroup, parallel, channel, select, mutex, rwmutex, lock, stop, signal, sigint, shutdown, cancel, cancellation, anythread, send, sync]
section_aliases:
  chunks: ["[]T.chunks"]
  task-groups: ["async", "await"]
  channels: ["select"]
---

# Concurrency, Channels, and Mutexes

- [Task Groups](#task-groups): Run bounded child work in `taskgroup`; its tasks join at the end.
- [Spawn Rules](#spawn-rules): `spawn` must be in the group; borrowed arguments stay borrowed until it ends.
- [Chunks](#chunks): Give each task a writable slice of one buffer.
- [Channels](#channels): Move values between tasks through channels.
- [Mutexes](#mutexes): Use `lock` or `lock mut` to access shared data; every exit unlocks.
- [Concurrent Streams](#concurrent-streams): Drain independent streams in separate I/O tasks.
- [Cancellation](#cancellation): Request a `std::Stop` and pass `io.until(stop)` to waits.
- [Signals](#signals): Turn OS signals into a stop you can pass to tasks.
- [Thread Safety](#thread-safety): Check what may move to another thread or be shared.

## Task Groups

Plain blocking code: no `async`/`await`, no detached tasks, no group object. Every task runs inside a `taskgroup` block, and the block's `}` waits for all of them.

`taskgroup (cap) { ... }` or `taskgroup (cap, limit: n) { ... }`. The header names a capability local, not an expression: `taskgroup (io.cpu())` is `taskgroup-header`.

| Header capability | Tasks run | Use for |
|---|---|---|
| a real `std::Io` | on native I/O workers or a thread per task; in a page, on its one thread | I/O |
| `std::Cpu` (`let cpu: std::Cpu = io.cpu()`) | at most `cpu.parallelism()` at once; a waiting task frees its slot | computing |
| either, from a `testing::World` | one at a time in seeded turns, on a fake clock | tests |

- On the epoll runtime, an outermost `io` group can spread tasks across I/O workers, but a group opened by one of those tasks stays on its worker. Raising `limit` in that nested group won't make its computations run in parallel. A long computation can hold up other tasks sharing the worker and trigger `note[io-thread-held]` in a development build. Use `cpu` for compute work on either runtime.
- The body runs in place; only `spawn` lines run as tasks, in the innermost block. Anonymous functions can't spawn.
- `limit: n` (`usize`, evaluated once) caps this block's started, unfinished tasks; further spawns queue in order, and `spawn` never waits. A literal `0` is `taskgroup-limit`.
- An explicit limit can deadlock on any machine: with `limit: 1`, the first task must not wait for a later task in the same group to start.
- The `spawn` line says where the result goes: `spawn f(x)` (returns nothing), `try spawn f(x)` (`!E`), `p = spawn f(x)` or `p += spawn f(x)` with `p` declared before the block (`let p: T` with no value works), in a loop `out[i] = spawn f(x)` indexed by the loop counter, or `xs->push(spawn f(x))`, as any `->` method that gives nothing and takes only that argument.
- Results are written at the `}`, in spawn order, only if no `try spawn` failed: all or nothing. Until then the place can't be touched (`borrowed-by-task`).
- The first failed `try spawn` cancels the block's other tasks, the `}` waits for them, and the function returns that error. Leaving the block early (`return`, `try`, `break`, `continue`) also cancels, waits and drops the results. Without `try`, the place takes the whole `T!E` and a failure cancels nothing.

To read and compute in the same function, read chunks on the calling task with `io` and spawn the computation on `cpu`. The group header selects where the tasks run; it doesn't change the capability the calling task uses. `std::Cpu` itself grants no I/O access, and the workers here don't need a capability at all. `limit` caps unfinished tasks that have started, not the size of the queue. For unbounded input, join between batches to bound queued data.

```kova
import std
import std::fs
import std::testing

fn count_newlines(bytes: []u8) usize {
    var n: usize = 0
    for b in bytes {
        if b == '\n' {
            n += 1
        }
    }
    return n
}

fn count_input(io: std::Io) usize!std::IoError {
    var input = fs::FileReader.stdin(io)
    var buf = [4096]u8.filled(0)
    let cpu: std::Cpu = io.cpu()
    var total: usize = 0
    taskgroup (cpu, limit: 4) {
        for let piece = try input->read(mut buf, io) {
            let chunk: List<u8> = piece.clone()
            total += spawn count_newlines(own chunk)
        }
    }
    return total
}

test "count newlines" (sim: testing::World) {
    sim.set_stdin("first\nsecond\npartial")
    testing::expect(try count_input(sim.io()) == 2)
}
```

## Spawn Rules

A `spawn` line is checked as the plain call; in `xs[i()] = spawn f(v())`, `i` and then `v` run on that line. Pass `io` explicitly to a function that does I/O, as in `try spawn collect(own reader, io)`; `taskgroup (io)` doesn't pass it for you.

- The callee is a declared function or method called by name, an interface's method included: a function value, anonymous function or `c::` function is `spawn-callee`; passing an anonymous function to the task is `spawn-anonymous`; a callee returning a view is `spawn-view`.
- Plain data is copied in, also where the callee takes an interface. Anything else the task borrows, an interface value your function was given included, is declared outside the block and stays borrowed until the `}`: shared reads are fine, changing or moving it there is `borrowed-by-task`.
- A value made inside the block goes in with `own x`, even if the callee only borrows it; bare, it is `spawn-borrow`. So is an item of a list that a loop inside the block makes in its header; with the block inside that loop, tasks read the item. String literals without `${...}` and constants pass bare.
- A `mut` borrow inside a loop must be the item (or `chunks(n)` run) of the enclosing `for x in mut xs`, else `spawn-borrow`. A receiver goes `own` only if the method takes it `own`; else declare it before the block.
- A capability passed to a task arrives narrowed by the block's cancellation. For a per-task deadline, bind `let io_t: std::Io = io.within(5s)` above the block; narrowing on the `spawn` line is `spawn-capability`. A `spawn` inside a `hold` into a `taskgroup` outside it is `spawn-in-hold`.

```kova error[borrowed-by-task]
import std

pub fn race(xs: mut List<u64>, cpu: std::Cpu) usize {
    var n: usize = 0
    taskgroup (cpu) {
        n = spawn xs.len()
        xs->push(4)
    }
    return n
}
```

## Chunks

To fill one buffer in parallel, `for band in mut pixels.chunks(n)` gives each task a separate mutable slice. The last may be shorter. Count the bands yourself: `chunks` takes no index name.

```kova
import std
import std::testing

fn fill(band: mut []usize, index: usize) {
    for pixel in mut band {
        pixel.* = index
    }
}

test "fill bands" (io: std::Io) {
    var pixels = [5]usize.filled(0)
    let cpu: std::Cpu = io.cpu()
    var index: usize = 0
    taskgroup (cpu) {
        for band in mut pixels.chunks(2) {
            spawn fill(mut band, index)
            index += 1
        }
    }
    testing::expect(pixels == [0, 0, 1, 1, 2])
}
```

## Channels

- `let ch = std::Channel<T>.new(capacity)` has `ch.sender: std::Sender<T>` and `ch.receiver: std::Receiver<T>`. Capacity 0 is a rendezvous. No unbounded channel, no non-blocking call, no `select`.
- `sender.send(own x, cap) !std::ChannelError` waits while full; `receiver.receive(cap) ?T` waits while empty. `cap` is an `io` or a `cpu`. The `std::Capability` in these signatures is sealed (`sealed-capability`): use a concrete capability in your own functions. Each call borrows its end read-only; `.clone()` makes another end, `(own end).close()` drops one early.
- Dropping or closing the last sender wakes all waiting receivers, including clones. `receive` drains any queued values, then returns null. Like closing a Go channel, this can wake every listener without sending a separate value to each. With every receiver gone, `send` fails with `Closed`.
- Through a stopped capability `receive` returns null at once and `send` fails with `Cancelled` or `TimedOut`, dropping the value rather than delivering it. Only the sender gets that error. If it then drops the last sender, receivers with a live capability see the usual end of the channel, not the send error. After a receive loop, check `cap.cancelled()` and `cap.timed_out()` to tell a local stop from a close.
- Give each sending task its own sender (`own` parameter) so the channel closes when they finish. Receiving while the function still holds `ch.sender` is `receive-holds-sender`; a clone kept elsewhere can keep a receive loop waiting for the channel to close.
- To wait on several sources, send into one channel of an enum. Value or stop: `receiver.receive(io.until(stop))`.

```kova
import std

fn produce(count: u64, out: own std::Sender<u64>, cpu: std::Cpu) !std::ChannelError {
    for i in 0..<count {
        try out.send(i, cpu)
    }
}

pub fn channel_sum(cpu: std::Cpu) u64!std::ChannelError {
    let ch = std::Channel<u64>.new(4)
    var sum: u64 = 0
    taskgroup (cpu) {
        try spawn produce(10, own ch.sender, cpu)
        for let v = ch.receiver.receive(cpu) {
            sum += v
        }
        if cpu.cancelled() {
            return std::ChannelError.Cancelled
        }
        if cpu.timed_out() {
            return std::ChannelError.TimedOut
        }
    }
    return sum
}
```

## Mutexes

There are no std atomic operations. For compare-and-exchange on shared data, hold a `std::Mutex` with `lock mut`, check the old value, then update it before releasing the lock.

- `std::Mutex<T>.new(value)` and `std::ReadWriteMutex<T>.new(value)` own the data. The only access is the `lock` statement: no `.lock()`, no guard.
- `lock m { ... }` reads, `lock mut m { ... }` may change (shared reads on a `ReadWriteMutex`). Changing under a bare `lock` is `lock-read`; a `lock mut` that changes nothing is `unchanged-mut`.
- Inside, `m` names the data; write it whole with `m.* = value`. With a field path, that same path names the data: inside `lock state.hits { ... }`, `state.hits` is the guarded value. Locking needs only a read-only borrow, so tasks sharing a struct can change its mutex fields under `lock mut`. Every exit unlocks, including `return` inside the block.
- The data and views of it can't leave the block (`move-locked`): copy, `.clone()` or compute. Locking the same place inside its own block is `lock-twice`; reaching it another way panics.
- No `clone` (`no-clone`), no formatting (`format-mutex`), no poisoning (a panic ends the process). Fields that change together go behind one mutex.

```kova
import std
import std::testing

fn record(hits: std::Mutex<u64>) {
    lock mut hits {
        hits.* += 1
    }
}

test "count hits" (sim: testing::World) {
    let io: std::Io = sim.io()
    let cpu: std::Cpu = io.cpu()
    let hits = std::Mutex<u64>.new(0)
    taskgroup (cpu) {
        for _ in 0..<8 {
            spawn record(hits)
        }
    }
    lock hits {
        testing::expect(hits == 8)
    }
}
```

## Concurrent Streams

Read child stdout and stderr concurrently with one I/O task per stream, rather than polling several streams at once. If you just need both streams after one child exits, `process::Command.run` already collects them. For your own pipes or live output, see the runnable recipe in [Processes](files-and-os.md#processes).

## Cancellation

- Tasks stop only through their capabilities. A cancel (failed `try spawn` or early exit) passes down to blocks those tasks opened. A task not yet started never starts. Nothing interrupts a `lock` wait or a block's `}`.
- A cancelled task stops at its next wait or failable call through that capability: I/O fails with `std::IoError.Cancelled`, `send` with `std::ChannelError.Cancelled`, `receive` returns null. Calls that can't fail (`env::get`, `stderr::print`) still run. A compute loop polls `cpu.cancelled()`.
- `std::Stop` is a one-shot cancellation signal, not a capability: `std::Stop.new()`, `stop.request()`, `stop.requested()`, `stop.after(d)`. Tasks share it by read-only borrow; waits end at it through `io.until(stop)` or `cpu.until(stop)` (`kova doc io#deadlines`). A stop made with `after(d)` ends waits `d` after its source happens. `requested()` sees requests, including ones forwarded through zero or negative delays, but not expiry of a positive delay.
- `std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)`: the listed signals request the stop instead of ending the process. Once it is requested or dropped (and no other such stop holds the signal), the previous behaviour returns, so a second Ctrl-C ends a stuck shutdown. Listing `Kill`, `Pause`, `Continue`, `BrokenPipe` or a fault signal panics. Tests deliver one with `sim.signal(sig)`.
- Graceful shutdown: wait for work through `io.until(shutdown)`; give tasks an `io` that stops at `shutdown.after(grace)`; when the main loop ends for any reason, call `shutdown.request()`.

```kova
import std
import std::time

// Ticks once a second until SIGINT or SIGTERM.
pub fn run(io: std::Io) u64 {
    let shutdown = std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)
    var ticks: u64 = 0
    for time::sleep(1s, io.until(shutdown)).error == null {
        ticks += 1
    }
    return ticks
}
```

A C progress callback without `Io` can poll a plain stop for requests, but it cannot tell when a grace period expires. Run a task that waits through `io.until(shutdown.after(grace)).until(done)` and explicitly requests the callback's stop when the wait is cancelled. Request `done` when the server returns so the group can join without waiting out the grace. Group cancellation also ends the wait on error or early exit. If the operation needs no grace, pass `shutdown.after(0s)` to forward the request immediately.

## Signals

Several `Stop.on` stops can be active at once. A stop only records whether it was requested, not which signal requested it. To tell signals apart, make one stop for each signal, wait through an `io` narrowed by all of them, then check `.requested()` on each. If several are requested, these flags don't tell you their order.

```kova
import std
import std::testing
import std::time

test "tell shutdown signals apart" (sim: testing::World) {
    let io: std::Io = sim.io()
    let interrupt = std::Stop.on([std::Signal.Interrupt], io)
    let terminate = std::Stop.on([std::Signal.Terminate], io)
    let shutdown = std::Stop.new()
    let io_run: std::Io = io.until(interrupt).until(terminate).until(shutdown)
    sim.signal(std::Signal.Terminate)
    testing::expect(time::sleep(1s, io_run).error == std::IoError.Cancelled)
    testing::expect(!interrupt.requested())
    testing::expect(terminate.requested())
    testing::expect(!shutdown.requested())
}
```

`std::Signal` variants: `Interrupt`, `Terminate`, `Hangup`, `Quit`, `Kill`, `Abort`, `Alarm`, `BrokenPipe`, `User1`, `User2`, `Pause`, `Suspend`, `Continue`, `WindowChange`, `SegmentationFault`, `BusError`, `Arithmetic`, `IllegalInstruction`, and `Other{ number: u8 }` for the remaining signal numbers. On Windows, `Interrupt` is Ctrl-C, `Terminate` Ctrl-Break, a log-off or a shutdown, `Hangup` the closing of the console, which leaves the program a few seconds, and `WindowChange` a new window size; the others never come. For delivery in a test, see `kova doc tests#simulated-worlds`.

## Thread Safety

- Every argument, result and error on a `spawn` line must implement `std::AnyThread` (`thread-bound`). Types get it from their fields, no annotation.
- A type holding a raw pointer `Ptr<T>` lacks it unless its struct declares `implements std::AnyThread` (only where the C library allows; `kova doc c-abi#c-types-and-handles`).
- Generic code that spawns with `T` needs `<T: std::AnyThread>`; an interface value crosses only if its interface extends `std::AnyThread`.
- No `Send`/`Sync`: borrows already exclude data races. Share changes through mutexes, channels or a `Stop`.

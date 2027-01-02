# Concurrency

Part of the [design brief](README.md). Related: [Effects and cleanup](effects.md) (`Io`, capabilities, resources, clocks and `std::Duration`), [Generics](generics.md) (callbacks, and why there are no packs), [Errors](errors.md#panics) (a panic ends the process), [Tooling and tests](tooling.md#tests) (tests on the simulated `Io`), [Memory](memory.md) (`clone`, a channel end).

## Task blocks

- **Code is written in plain blocking style.** There is no `async`/`await`, which would split every library in two.
- **Tasks run in a block, and the block waits for them:** `taskgroup (io) { … }`. The body runs in place, on the task that reaches it; only the calls marked `spawn` run elsewhere, and the `}` waits for every task. A task can't outlive the block, so it may borrow what is declared outside it.
- **The block's word is `taskgroup`, with its inputs in parentheses after a space.** `taskgroup` is the established structured-concurrency name (Python's `asyncio.TaskGroup`, Swift's `TaskGroup`) for a block whose tasks cancel on failure and are waited on at `}`, and matches Kova's word "task" without the baggage of Go's `sync.WaitGroup`, a manual counter with no cancellation or errors. The parentheses show `io` or `cpu` as a value passed, not a mode keyword, and the space (as in `test "…" (io) {`) tells the header from a function call.
- **The block is no value and has no name.** It is no local, parameter, field, argument or result, and there is no group type: `std::TaskGroup`, `sync.WaitGroup` and `wg.Add(1)` don't compile, and the error shows the block. So the whole life of a task shows in one function body. A function that needs tasks opens a block of its own; a service with background work exposes a function the caller spawns visibly, `spawn pool.reap_idle(io)`. An anonymous function inside the block can't spawn: the call it is passed to may run it any number of times.
- **The header names the capability the tasks run on, and an optional `limit: n`:** `taskgroup (io) {`, `taskgroup (cpu, limit: 4) {`. The capability is the permission to start tasks and decides how they run ([Where tasks run](#where-tasks-run)); in a test it is the simulated `Io`. It is a capability's name, never an expression, and positional. It is not a capture list and doesn't rebind `io` in the body: a task reaches only the arguments of its call, so a task that does I/O is passed `io` there.
- **`limit: n` caps how many of the block's tasks run at once.** `n` is a `usize`, evaluated once before the block opens, on `io` and `cpu` alike. Tasks spawned past `n` queue in spawn order and start as running ones finish, so `spawn` never waits: every wait still takes a capability, and a loop that spawns into a channel the body drains below can't deadlock. Cancellation skips unstarted tasks and drops what they were given; results still land in spawn order. A literal `0` doesn't compile; a run-time `0` panics. On `cpu` it caps the block below the machine's bound, to bound peak memory or leave cores free.
- **`spawn` marks one call, and the rest of its statement says where the result goes:**
  - `spawn f(args)` as a statement: the call gives nothing; `try spawn f(args)` for a `!E`.
  - `p = spawn f(args)`, or a compound assignment such as `p += spawn f(args)`: `p` is a place declared before the block, a local, a `let` with its type and no value (assigned once), a field or an item.
  - `p->m(spawn f(args))`: the spawned call is the only argument of a `->` method that gives nothing, as `pages->push(spawn fetch(url, client, io))`.
- **The writes run at the `}`, in spawn order, all or nothing.** They run on the task that reached the block, and only if the `}` is reached with no task under `try` failed; a failure or an early exit drops every result, a finished task's too. So a caller never sees half the writes, `out[i] = spawn f(x)` from many tasks is no race, and a reduction, `total += spawn sum(part)`, gives one sum every run, its overflow panic included.
- **A place a `spawn` writes is borrowed by the block until the `}`.** Inside the block it can't be read, changed or moved, except by another `spawn` line's write, as each pass of a loop pushes into one list. The borrow holds on the paths that pass the `spawn`: `if cached { user = … } else { user = spawn … }` compiles.
- **`try spawn f(args)` lets the task's error leave the function.** When a task under `try` fails, the block cancels its other tasks, the `}` waits for them, and the function returns that error: the first in time, which the seed decides on a simulated `Io` and the threads on a real one. The error type is the function's, as for any `try`, which never converts. Without `try` the place takes the whole `T!E`, handled after the `}`, and its failure cancels nothing, so tasks with different error types share a block. `try` comes before `spawn`, and may stand in an argument or on the right of `+=`, as with any expression ([Errors](errors.md)).
- **What a line can't do**, each an error that names the fix: a bare `spawn f()` of a call that gives a value or a `!E` (the result or the error would be lost); `let x = spawn f()` inside the block (`x` would end at the `}`, when its value arrives); a place among its own call's arguments; `=` to one place in a loop, where the last write would win (push to a list); a place declared inside the block; a `spawn` nested deeper (`g(spawn f())`, `p->m(a, spawn f())`), two in one statement, or one in a condition, a `return` or a `let`; a method destination that gives a value or an error.
- **The body isn't cancelled.** A failure under `try` stops the other tasks' capabilities, not the body's ([Costs accepted](#costs-accepted)).
- **Tasks communicate through channels**, which move values, **or a `std::Mutex<T>` that owns its data.** The reader-or-writer rule then excludes data races.
- **`taskgroup` and `spawn` are syntax tied to `std`'s task machinery**, as `lock` is to the mutexes. A package can't write a block of its own: it would have to store calls that haven't run, which hold borrows and capabilities, and no struct holds either. Nor can a function stand for one: its arguments run before it, a block argument would be a closure that changes locals and waits, and no signature says "runs this once, then waits for its tasks".

```rust
// `fetch` is below (Limits and stops): one page through `std`'s client (HTTP, The client).
fn fetch_all(urls: []String, client: http::Client, io: std::Io) List<Page>!std::IoError {
    var pages = List<Page>.new()
    taskgroup (io) {
        for url in urls {
            pages->push(try spawn fetch(url, client, io))  // the task borrows url and client until the `}`: no clone; io reaches it narrowed
        }
    }  // the first error cancels the rest and returns here; else every page is pushed, in spawn order
    return pages
}

fn load_profile(id: u64, client: http::Client, io: std::Io) Profile!LoadError {
    let user: User
    let info: Info!InfoError  // no `try`: its error is handled below, and cancels nothing
    let settings: Settings
    taskgroup (io) {
        user = try spawn load_user(id, client, io)
        info = spawn load_info(id, client, io)
        settings = try spawn load_settings(id, io)
    }
    if info.error != null {
        return LoadError.Info{ cause: info.error }
    }
    return Profile{ user: own user, info: own info, settings: own settings }
}
```

## Where tasks run

- **A block runs its tasks by the capability in its header, one real behaviour for each.** The program builds no scheduler and chooses none.

| Capability in the header | Its tasks run on | Suits |
|---|---|---|
| `io`, the real one, or an `Io` made from it | A movable stack, pinned epoll worker or native thread, as the executable selects | I/O: a handler for each connection, fetches |
| `cpu: std::Cpu` (from `let cpu = io.cpu()`) | At most `cpu.parallelism()` running tasks; waiting tasks release their slot | Computing in parallel |
| `sim.io()` (or `io.cpu()` from that handle) | One task at a time, in a seeded order, on a fake clock | Tests: a race reproduces every run |

- **`io` is the single root, and `cpu` is narrowed from it.** `main` declares `io: std::Io` alone, and a function takes at most one capability. Code holding `io` derives `let cpu = io.cpu()` (or from a narrowed one, `io.within(d).cpu()`, `io.until(stop).cpu()`), which strips I/O authority, runs tasks on the CPU scheduler, and keeps `io`'s world and stop chain. There is no implicit conversion from `Io` to `Cpu`, so an `http::serve` handler derives `cpu` to run computing under the CPU bound instead of holding up other handlers. A test derives it the same way: on a simulated world compute tasks run in seeded turns.
- **`cpu` stays apart from `io`.** A call with no `io` among its arguments does no I/O, parallel code included. `io.cpu()` stands only as a `let` initializer, so `io` never appears on a pure compute line (`blur(img, kernel, cpu)`). Placement and authority are independent: `taskgroup (cpu) { spawn worker(rx, io) }` runs I/O-capable workers under the CPU bound.
- **`cpu.parallelism() usize` is the usable CPU count**, at least 1: the thread affinity mask at the first query, not a CPU-time quota, else the online CPU count, else 1. A library uses the [calling thread's count](c-abi.md). A simulated world reports 3 unless the test sets another with `sim.set_parallelism(n)`.
- **The `cpu` bound is on running tasks, not OS threads.** At most `cpu.parallelism()` `cpu` tasks run at once; a task parked in a Kova wait (a channel, a `}`, a sleep or I/O, a contended `lock`, a [`#c(blocks)` or `#c(thread_bound)`](c-abi.md#c-wrapper-marks) call) releases its slot. The scheduler favors tasks waiting to resume over ones that haven't started. This helps nested blocks reuse stacks. When tasks finish, wait or poll, neither queue can starve the other: an unstarted task gets its turn once the waiting ones could each have had 1 ms, and after 1 ms if the last to have one has ended, so short tasks don't queue behind long ones that have started. Why: a machine-chosen count must never decide whether a program finishes; with a fixed pool, channel pipelines on `cpu` hung on 1–4 cores and passed on 16 and on the simulated `Io`. A limit the program writes (`limit: 1`) may deadlock, and then does so on every machine and on a simulated world.
- **A native task's own stack is 8 MiB under every stack limit**: a thread's or one the runtime maps itself. [Browser tasks](compiler/wasm.md#tasks) use smaller stacks in linear memory. Each native stack is address space, backed as it is touched, above a guard page, so an overflow in a program is a panic ([Errors](errors.md); a library's is its host's). Why: the C library's default for a thread is 128 KiB with musl (a Linux program with no C of its own), the stack limit with glibc (one with C), or 2 MiB under `ulimit -s unlimited`, and 512 KiB on macOS, so a recursion that passed in `main` or in one task overflowed in a task of another build, host or shell. `main`'s stack is the system's: the stack limit, 8 MiB by default. A thread waiting at the `}` of a `taskgroup (cpu)` may run one of the block's unstarted tasks on its own stack, but only if at least 7 MiB remain. So a recursion can go on in a task for a stack of its own on one CPU too, once `stack::is_low()` ([Errors](errors.md#panics)).
- **An `io` task, a `cpu` task or `main` can resume on a different thread.** In a Linux x86-64 release executable linked by Kova, with no C of its own, they share a scheduler. A channel, lock, socket, sleep or deadline can leave just the stack parked. A thread can run another stack instead of sleeping, and any free thread can pick up the first stack when it wakes. One thread at a time waits in epoll for sockets and the earliest timer. The scheduler sets aside up to four places for I/O (one per available CPU, including `main` in its outer `io` block), separate from the CPU bound. Even on one CPU a computation that never waits can't take the last place for a handler, or vice versa. Outside an `io` block, `main` still keeps its thread at its own CPU join once it can't help. In other native builds, including every program with its own C, the task stays on its thread.
- **On movable stacks, a thread that finishes a short handler can take the next one.** Instead of waking another thread for every request, one spare thread checks for work. Once the program uses epoll, that thread can sleep for 1 ms at a time while handlers run or lend their threads to the OS. A burst of handlers, a computation with a free slot, or a socket or timer wait outside the I/O places cuts that sleep short. The spare thread checks again before sleeping: a different queue moving doesn't count as serving an old queue entry or checking for events. If it takes another job instead of waiting in epoll, it checks pending events first when they can run. With all I/O places taken, another handler still needs one of them back. The sleep interval isn't a bound on response time: the OS decides when a thread runs.
- **A `cpu` task need not run on a different thread.** At `}` the waiting thread can run a task queued for a slot. On the thread backend, if none is queued, it may take back the last task given to an idle thread that hasn't started it, using that task's slot. This saves waiting for a thread to wake on each step of a parallel loop. `spawn` doesn't hold a task back until `}`: the body may first wait for a message from it.
- **Real I/O has one capability and one set of wait and cancellation rules.** A native build selects epoll for a supported executable, otherwise a native thread per task ([build selection](compiler/build.md#real-io-backend)); the program supplies no scheduler, worker count or migration setting. On epoll without movable stacks a task always resumes on its own worker. Work that can block in the OS (disk, name lookup) goes to native helpers. On movable stacks a direct stream transfer can borrow its current thread as a helper, releasing its I/O place. Before taking the last place back, it gives queued tasks and pending events a turn. A reached [`#c(thread_bound)`](c-abi.md#c-wrapper-marks) function selects threads for the whole executable.
- **Linux tries cached file calls on the calling thread.** A handoff costs two thread switches, more than opening a cached file. A task that would otherwise need a helper, for a stop or to keep an I/O place free, can do the following itself:
  - Open for reading, or `stat`, a cached name (`openat2` with `RESOLVE_CACHED`). The runtime pins the name without opening it, checks the mount by descriptor (`statmount`) before asking for the type, and opens only that inode (`O_EMPTYPATH`). Only regular files and directories on ext4, btrfs, xfs, f2fs and tmpfs qualify. A FIFO can wait for its other end, a device can do anything and even asking a network file its type can wait for a server. The open declines a conflicting lease. A stop that arrives during the open still wins.
  - On epoll also `fstat` on those mounts, reads of up to 256 KiB from regular files opened by the program, and writes of that size to `/dev/null` or a pipe with room. Transfers use `RWF_NOWAIT`; a short transfer counts, and the next starts where it ended. Every 16th call completed on the worker gives other tasks a turn, counting all these kinds together.
  - A helper (which can be the borrowed thread) takes what the kernel refuses and the other disk calls, including closes and **all writes to regular files**, even printing to a growing file. They can wait for allocation or for earlier writes to reach disk. An older kernel or a sandbox without the three lookup features takes the helper path after a first check.
  - Cached lookup doesn't put a time limit on the local file system itself. A stalled disk or a virus scanner holding an open for permission (fanotify) can still delay the thread and its stops.
  - macOS has no open that fails rather than waits, so there a stoppable open always has a helper. That adds about 6 µs to a cached open of 6 µs on an M-series Mac; a helper that spins for the next call was slower still.

## Starting a task

- **The call after `spawn` is to a declared function**, written as any call to it: `handle(conn, app, io)`, `pool.reap_idle(io)`. A method that an interface declares is one, called on a parameter that holds an interface value: `spawn sink->put(4)` with `sink: mut Sink`, whose receiver stands on the line as any argument does. Never a function-type parameter, a local that holds a function or an anonymous function, so everything a task reaches is in its argument list ([Function values and callbacks](generics.md#function-values-and-callbacks)). A `c::` function isn't spawned directly (`spawn-callee`): C borrows the pointers it is passed for that call only ([C ABI](c-abi.md)), so a task spawns a function of ours that makes the C call.
- **It is checked as the call `f(args)`:** the same arguments, modes and `mut` marks. The indexes of the place the result goes to, then the arguments, are evaluated on the line, by the task that spawns; the call runs later, on a task of the block, and the write waits for the `}`.
- **The call never gives a view:** a function whose result is marked `in` isn't spawned, since the result would outlive what it lies in.
- **What `f` takes with `own` moves in, as in any call.**
- **Plain data is copied into the task, as a primitive is.** A copied value shares nothing, so the line shows what is shared; a large plain value (`[4096]u8`) is copied per task, where a `List` is borrowed.
- **What `f` borrows, other than plain data, stays borrowed until the block's `}`.** An interface value that the spawning function was itself given counts as borrowed whatever type is behind it; plain data given for a parameter of an interface type is copied, as for any other. A value borrowed read-only can still be read, and borrowed by any number of tasks, but not changed or moved; one borrowed with `mut` can't be touched. The error names the `spawn` line. The borrow holds on the paths that pass the `spawn`; in a loop of the block, a change anywhere in the loop meets the borrow of the pass before.
- **An argument a task borrows lies in something declared outside the block**, which outlives every task. A constant, and a string literal with no `${…}`, are borrowed bare: their bytes outlive every task.
- **`own x` gives a task a value its function only borrows:** `analysed->push(spawn analyse(i, own page))`. The task keeps the value, lends it to `f` as the parameter says, and drops it when the call returns. It is how a value made inside the block, a temporary included, reaches a function that borrows; written bare, the error gives the mark. It isn't written before a new value taken with `own`, plain data, a constant or literal borrowed read-only, or a capability; before an argument taken with `mut` it is `own x` alone, since nothing the spawning task can see changes.
- **A method's receiver takes no `own`:** `spawn shelf.shelf_len()` with `shelf` made inside the block doesn't compile, and the fix declares it before the block, or calls a method that takes its receiver with `own`, as `spawn (own crate).count()`.
- **Inside a loop, a `mut` borrow is of the item of the `for x in mut xs` the `spawn` stands in**, once a pass, with no other loop between: each pass's task borrows a different item. Any other `mut` borrow in a loop would borrow one place twice.
- **A capability is borrowed as any value is**, so it is declared outside the block: a narrowed `io` for a task (`let io_sessions = io.until(cutoff)`) is a local above the block, never written on the `spawn` line.
- **A capability on a `spawn` line reaches the task narrowed by its block**, the header's or another: cancelling the block's tasks stops it ([Cancellation](#cancellation)).
- **Leaving the block before the `}` cancels the unfinished tasks, then waits, and drops every result:** a `return`, a `try`, or a `break` or `continue` of a loop around the block.
- **Blocks nest, and a `spawn` goes to the innermost**, so a block on `cpu` inside one on `io` runs its own spawns on the CPU scheduler. What a task borrows stays borrowed until that block's `}`. There is no form to spawn into an outer block: the inner block's work moves into a function of its own, spawned in the outer one.
- **A task ends before what its spawner holds lets go:** a `spawn` inside a `hold` ([Memory](memory.md)) into a `taskgroup` outside it is `spawn-in-hold`, whose fix opens the block inside the `hold`; a `lock`'s data is the same ([Mutexes](#mutexes)).

### Values on other threads

- **Every argument of a `spawn` line, and the call's result and error, has `std::AnyThread`.** Every type has it from its fields, with no word, except one that holds a raw pointer: a bare `Ptr<T>`, or a struct that holds one from C, unless its author wrote the word on it ([C ABI](c-abi.md#a-c-handle)). Borrowed or given, each is a use on another thread, which a C library may not allow, and a task in a program with its own C never changes thread. In `std`'s own types a `Ptr<T>` counts as the `T`s it holds, so `List<Db>` has it when `Db` does, and a `std::Handle<Db>` always. A `c fn(…)` type has it; a struct holding a `c::` type, and a type declared per target, only by the word. The `spawn` line is the only check: a mutex, a channel or a container reaches another task only by crossing one, so they ask nothing of what they hold.
- **A generic function that spawns with a `T` says `<T: std::AnyThread>`**, as `http::serve` does for its app: its body is checked once, and its signature is where a caller learns the value goes to other threads. An interface value goes on a `spawn` line when it is a capability, or its interface extends `std::AnyThread`.
- **No word says "safe to share".** Nothing is changed through a read-only borrow except a mutex, a channel, a `std::Stop` and a simulated world, which are built for sharing; a C call that may change its object needs its handle `mut` ([C ABI](c-abi.md#a-c-handle)), so a handle many tasks borrow read-only reaches only what C declares `const`.

## Cancellation

- **A capability is the only thing that waits, and the only thing that stops.** A call that waits takes one among its arguments: an I/O call, `receive(io)`, `send(x, io)`; a task that only computes passes `cpu`. The two waits that are no call, a `lock` and a block's `}`, each stand on a line of their own. Go hands a `ctx` to every call and stops a channel wait with `select` on `ctx.Done()`; here `io` already is that argument, with no hidden values and one way to stop. A stop a program names is a `std::Stop`, which ends a wait only through an `io` joined to it ([Limits and stops](#limits-and-stops)).
- **Cancelling a block's tasks stops the capabilities they were given.** The call a task is blocked in, and every call through that capability after it, return `std::IoError.Cancelled`, which a program's error type wraps as any failure.
- **Cancellation passes down.** A capability made from one that stops stops with it: the `io` a task got is narrowed again on the `spawn` lines of a block it opens, and by `io.within(d)` or `io.until(stop)`.
- **A stopped capability stays stopped.** It isn't reported once and cleared, so a retry loop can't swallow it. `Cancelled` and `TimedOut` say why; the first reason in time stays, a deadline's before a cancel at the same moment.
- **`std` keeps no record per task.** A task is stopped only through the capabilities it was handed.
- **A task is interrupted only at a call that takes a capability.** Every other call runs to its end, a call into C included ([C ABI](c-abi.md)).
- **A channel wait ends when its capability stops:** `receive(io)` returns null, as on a closed channel, and `send(x, io)` fails. Otherwise a block left early would wait for ever on a task blocked on a channel its parent still holds.
- **A call through a stopped capability fails at once, whatever is already there:** a value queued in a channel, a line already in a `std::BufferedReader`, a channel ready beside others. One rule for every call, so a stop ends a loop at once; draining after a limit goes through the plain `io`, and the call shows it.
- **A wait for a mutex is not interrupted.** The holder can't be stuck by cancellation, so the wait ends by itself.
- **Two things cancel a block's tasks:** a task under `try` failing, and leaving the block before the `}`. Their capabilities also stop with the ones they were made from. There is no `cancel` function, so an early `return` between a `spawn` and the `}` is already correct.
- **A block's `}` is not interrupted:** it waits for every task, and cancellation passing down makes them end. A bound on that wait is a capability the tasks are given that stops, as the [Signals](#signals) sample gives its sessions an `io` that stops ten seconds after the shutdown.
- **A task that hasn't started when its block cancels it never starts.** A task whose capabilities stopped with its parent's still starts, and its calls fail at once.
- **A task that makes no call that takes a capability runs to its end**, and its result is discarded.
- **`cpu.cancelled()` and `io.cancelled()` say whether that capability was stopped by a cancel**, as `timed_out()` says a time limit did. A long computation polls the `cpu` its `spawn` line passed, and a handler tells cancellation from a real failure without a nested `match`.
- **On a real `io`, a call that can wait waits on its capability's stop too**, as on a deadline, so a handler blocked reading from an idle client ends when its block cancels it.

## Limits and stops

- **A function has one `io`, and a wait that must end early is given that `io` narrowed, where the call is written:** `client.send(request, io.within(5s))`, `listener->accept(io.until(shutdown))`, `input->read_line(4096, io.until(shutdown).within(30s))`. The limit stands on the line it bounds, so a one-line diff carries it, and a call that passes plain `io` visibly has none. Go derives a context the same way, `context.WithTimeout(ctx, d)`.
- **`io.within(d)` is the same `io`, stopping `d` from where it is written.** It shares the world and resources of the `io` it narrows. Past it every call through it returns `std::IoError.TimedOut` and every wait through it ends (a `receive` gives null). Calls through the `io` it came from are unaffected, so a rollback at an exit still runs.
- **A `std::Stop` records one fact: that something has happened.** It happens at most once and stays happened. It carries no data and is no capability: holding one permits nothing. It is an ordinary value, a parameter or a field, and tasks share it through a read-only borrow. `std::Stop.new()` makes one, `stop.request()` makes it happen (a second request does nothing), `stop.requested()` asks whether it was requested, and `std::Stop.on([…], io)` makes one the OS requests ([Signals](#signals)).
- **`io.until(stop)` is the same `io`, stopping once `stop` has happened:** every call through it returns `std::IoError.Cancelled`, a `receive` gives null. A stop already requested stops it at once.
- **`stop.after(d)` is a stop that happens `d` after `stop` does**, and never if `stop` never does. `io.within(d)` counts from now, `stop.after(d)` from an event: a grace period is an `io` that stops at `shutdown.after(d)`. A positive delay affects joined capabilities, not `requested()`, which does not consult a clock. Zero and negative delays forward requests from their source. See [the open question on polling expiry](effects.md#should-stoprequested-report-expiry-built-as-a-provisional).
- **The narrowings chain, and each only narrows:** `io.until(shutdown).within(d)` stops at whichever comes first. `.cpu()` comes last, `io.within(5s).cpu()`. A `std::Cpu` has no `within`; it can inherit a deadline from `io.within(d).cpu()`. It can also narrow by `cpu.until(stop)`, which currently observes delayed cancellation just as `io.until(stop)` does. A function handed a narrowed capability has no route to the one it was made from. A chain may start from values nothing names, `io.until(shutdown.after(d))`, but not from a world nothing names, `testing::World.new(1).io().within(d)`.
- **A narrowed `io` is a capability as `io` is:** written in a call's arguments, or bound to a local named `io_…` where several calls share one limit or a `spawn` line needs it. `let cpu = io.cpu()` is bound to `cpu` or `cpu_…` only, never written inline. Both end with their scope; nothing is released by hand. A narrowed `io` is still a `std::Io`.
- **A narrowed capability borrows its world until its last read**, as a view holds what it lies in ([Memory](memory.md)): the capability that provides the world isn't assigned or moved before then.
- **A function takes at most one capability**, `io: std::Io` or `cpu: std::Cpu`. A second `std::Io` doesn't compile, and the error gives what a caller hands over instead: a `std::Stop`, joined inside by `io.until(stop)`, or a `std::Duration`, by `io.within(limit)`. Taking both `io` and `cpu` doesn't compile; the fix derives `cpu` from `io`. A function that needs two worlds is two functions.
- **A stop is a value of its own type, not an `Io`.** `io` does one job, the world. A stop passed as a second `std::Io` left readers unsure which was "the" `io`, and the two swapped with no error. Go passes a context or a `done` channel, C# a `CancellationToken`, JavaScript an `AbortSignal`: a token of its own type, never a second I/O handle. What Kova adds: a wait picks its stop by the `io` it goes through, so "a connection, or the stop" is `accept(io.until(shutdown))`, with no wait on two things.
- **The names:** `Stop`, because it happens once, as C++'s `stop_token` and `request_stop`; `Signal` reads as the OS's, which repeats and has kinds. `within` and `until` over `timeout`, which reads as a getter. A writer's `io.timeout(d)`, `io.with_timeout(d)` or `std::CancelToken` gets an error that names these.
- **A span of time is a `std::Duration`, never a bare number, and a point in time a `std::Instant` or a `std::Timestamp`** ([Clocks](effects.md#clocks)). Every wait and limit runs on the monotonic clock.
- **`io_run.timed_out()` says whether a time limit stopped that capability**, its own or one it was narrowed from, so code under two limits can tell which produced a `TimedOut`: the run's, which ends it, or the request's, which it retries. Each reason has one word, `cancelled()` and `Cancelled`, `timed_out()` and `TimedOut`; at most one is true. `stop.requested()` reports requests on a named stop, not expiry of its delay.
- **`TimedOut` means only that a time limit stopped the capability.** A timeout the OS reports (`ETIMEDOUT`) is another failure, which a retry through the same `io` may get past. Go keeps them apart too (`os.ErrDeadlineExceeded`).
- **An `io` whose time has passed, in a block's header, still starts its tasks**, and each fails at its first call through it: starting a task is no I/O.
- **No I/O function takes a timeout.** The caller chooses by the `io` it passes.
- **A resource opened through a narrowed `io` belongs to the `Io` underneath**, so it outlives the limit and is used through any `Io` of its world: `conn->read(mut buf, io.within(d))` bounds one read ([Effects](effects.md#effects)).
- **The simulated `Io`'s fake clock drives every limit**, so a test of a timeout is deterministic ([Clocks](effects.md#clocks)).

```rust
// The page at `url`: a 404 is a page too, and its status says so.
fn fetch(url: String, client: http::Client, io: std::Io) Page!std::IoError {
    let io_request = io.within(5s)  // five seconds from here, for the head and the body
    let request = http::ClientRequest.new(http::Method.Get, url.clone())
    var response = try client.send(request, io_request)  // returns at the head
    let body = try response.body->read_all(1024 * 1024, io_request)
    return Page{ url: url.clone(), status: response.status, body: own body }
}

fn (db: mut Db)->transfer(amount: u64, limit: std::Duration, io: std::Io) !DbError {
    let io_timed = io.within(limit)  // one limit for the three calls, counted from here
    try db->begin(io_timed)
    let moved = db->move_funds(amount, io_timed)
    if moved.error != null {
        try db->rollback(io)  // not under the limit
        return moved.error
    }
    try db->commit(io_timed)
}
```

## Channels

- **`std::Channel<T>.new(capacity)` returns a struct with two ends**, `sender: std::Sender<T>` and `receiver: std::Receiver<T>`. Each end is an ordinary owned value: moved into a task, stored in a struct or sent through another channel.
- **A channel closes when its ends are dropped.** `receive` returns null once every sender is gone and the queue is empty; `send` fails once every receiver is gone. New ends come only from existing ends, so closed is final.
- **`clone()` on an end gives another end of the same channel**; the ends own the channel jointly, counted inside `std`. **`close()` consumes an end**, a named early drop.
- **A task that should close a channel when it ends is given its sender**, through an `own` parameter or `own` on the `spawn` line. A sender a task borrows stays the parent's until the `}`.
- **`send(x, io)` moves a value in and returns `!std::ChannelError`; `receive(io)` returns `?T`.** Each takes a capability, as every wait does; a task that only computes passes `cpu`. `std::ChannelError` is `Closed`, `Cancelled` or `TimedOut`.
- **`receive(io)` also returns null once its `io` has stopped**, values queued or not, so there is no error to handle at a receive; `io.cancelled()` and `io.timed_out()` tell a stop from a close.
- **Both wait, as Go's do:** `send` when the channel is full, `receive` when it is empty. Capacity 0 is a rendezvous. There is no unbounded channel and no call that doesn't wait.
- **A wake is a chance to retry, not a reservation.** The runtime wakes the oldest waiting peer. If more values or free slots remain, the task that took one or stopped passes the wake on. A peer that finds nothing waits again. Closing the last end wakes everyone waiting on that end. Simulated waits keep their turn order.
- **`receive` doesn't compile while the same function still holds a sender of that channel** on a path that reaches it, one a task borrows included: the receive could never see the channel close, and would hang on a real `io`. The fix closes the sender first, `(own ch.sender).close()`, or gives it to a task with `own`. A receive through an `io` the function narrowed with `within`, as `receive(io.within(d))`, compiles: it gives null at its time, so the hang the rule is for can't happen, and the limit stands on the line the reader sees. `io.until(stop)` alone doesn't count, as the stop may never come, nor does a capability the function is given, which its caller may not have limited.
- **Channel operations work through a read-only borrow.** A `Sender` in a shared struct is usable by every task.
- **There is no `select`.** Several sources send into one channel of an enum, which the receiver matches exhaustively. A timer is a task that sleeps and sends a tick. A wait for a value or a stop is `receive(io.until(stop))`. The rest is question 193, and [Kept open](#kept-open) holds what keeps it possible.
- **A wait that can never end panics as a deadlock under the simulated `Io`**, which knows when every task is blocked. On a real `io` it hangs. A simulated wait for a `std::Stop` made outside the world waits for its request, since a thread outside the world may make it.

```rust
fn crawl(urls: []String, client: http::Client, io: std::Io) !CrawlError {
    let ch = std::Channel<Page>.new(16)
    taskgroup (io) {
        for url in urls {
            try spawn fetch_to(url, client, ch.sender.clone(), io)  // the task borrows url and client and is given a sender
        }
        (own ch.sender).close()  // the parent keeps no sender: a receive above this line doesn't compile
        for let page = ch.receiver.receive(io) {  // null once every sender is gone, or io has stopped
            …
        }
    }  // a fetch's error cancels the others, whose senders go with them, and returns here
}

fn fetch_to(
    url: String,
    client: http::Client,
    out: own std::Sender<Page>,
    io: std::Io,
) !CrawlError {
    let page = fetch(url, client, io)
    if page.error != null {
        return CrawlError.Fetch{ url: url.clone(), cause: page.error }
    }
    if page.status != 200 {  // a status is data: this crawl stops at a page the site lacks
        return CrawlError.Status{ url: url.clone(), status: page.status }
    }
    if out.send(own page, io).error != null {  // no receiver left, or io has stopped: stop quietly
        return
    }
}
```

## Mutexes

- **Two types own data that tasks change: `std::Mutex<T>` and `std::ReadWriteMutex<T>`**, made by `.new(value)`, which moves the value in. The `lock` statement is the only way to reach the data: no `lock()` and `unlock()` functions, no guard value, no callback.
- **`lock m { … }` reads the data, `lock mut m { … }` may change it.** Each waits for the lock, holds it for the block, and unlocks when the block ends. On a `std::ReadWriteMutex` bare `lock` is shared and `lock mut` exclusive; on a `std::Mutex` both are exclusive. A `lock mut` whose block changes nothing is `unchanged-mut`; a bare `lock` whose block changes the data doesn't compile.
- **Inside the block, the locked place is the data**, as a null test narrows a `?T` in place ([Errors](errors.md#errors-and-absence)): in `lock mut app.sessions { app.sessions->put(id, own s) }`, `app.sessions` is the `Map`. Outside the block it is the mutex. There is no new name, so every use names the shared data, and the mutex can't be named inside its own block, nor passed to a function that locks it again.
- **What can be locked is a place:** a local, a parameter, a field, an item `xs[i]`, a name a pattern binds or a view. Nothing in it changes or moves in the block, the names in an index included, so every mention reaches the same data.
- **Every way out of the block unlocks:** its end, `return`, `break`, `continue` and `try`. `lock` is no loop and gives no value.
- **`lock` needs only a read-only borrow of the mutex**, so tasks that share a borrow change the same data. Inside `lock mut` the data is written through a `let` or a read-only parameter, as `p.routes.* = table` ([Names for places](memory.md#names-for-places)). With channels, it is the one place where a read-only name doesn't mean unchanged.
- **The data can't leave the block.** It isn't moved, stored or returned, and no view of it outlives the block; what leaves is an owner, returned from inside or assigned to a `let` declared before it.
- **The body is ordinary code that runs once, in place.** It isn't a callback, so it has no capture rules, and `try`, `mut` and `->` work as anywhere.
- **Fields that change together are a struct of their own, in one mutex:** `stats: std::Mutex<Stats>`, with `Stats`'s methods called inside `lock mut c.stats`. A field outside the mutex is read-only to the tasks that share the struct. What a Go comment says, "mu guards the following fields", is the type, and the compiler checks it.
- **Locking a mutex the task already holds panics**, shared or exclusive; a `lock` of the same place nested inside its own block doesn't compile. Tasks that wait on each other's mutexes panic as a deadlock under the simulated `Io`.
- **A waiting writer of a `std::ReadWriteMutex` holds new readers back**, and an unlocking writer lets in the readers that waited before the next writer, as Go's `RWMutex`: neither side starves. A reader-preferring lock (glibc's) made writers wait several times longer, growing with the readers.
- **A mutex can't be formatted**, nor can a value that holds one through the compiler's format: `"${m}"` doesn't compile, and the error names `lock`, inside which the same text formats the data. So a line moved past the `}` stops compiling instead of printing the lock. A type with its own `format` may lock inside it; where the compiler can't see the mutex (a `std::Format` or a type parameter) it is written as its type, `std::Mutex<u64>`, never its state or data.
- **A mutex has no `clone`, nor has a value that holds one:** a copy of a lock is never wanted, as Rust's `Mutex` isn't `Clone`. The fix clones the data inside a `lock`.
- **There is no poisoning.** A panic ends the process, so no task sees data a bug left half-changed. A body that leaves early leaves the data as it stood.
- **Why two types:** a reader-writer lock's exclusive path costs more, most under contention with a short section, the commonest lock (a counter, a queue): `std::ReadWriteMutex`'s costs 1.7× `std::Mutex`'s uncontended and 1.9× at 12 threads. Its shared path gains 1.9× at 90% reads and 8.4× at 99% with a ~1 µs section, and with a short one loses at 90%. Go, Rust, C++ and Zig keep two types for that reason.
- **Why no binding (`lock m as s`):** readers answered as well without one; the binding read as a copy (`as t`, then `t += 1`) and `as` as a cast; and the place narrowed shows the shared data at each use. The one objection, a name whose meaning changes at the brace, is the `?T` narrowing's, and the lines it could mislead on, a format or a moved line, don't compile.

```rust
struct App {
    router: Router,  // read by every task, with no lock
    sessions: std::Mutex<Map<u64, Session>>,  // changed by any task, under `lock mut`
}

fn (app: App).remember(id: u64, session: own Session) {
    lock mut app.sessions {
        app.sessions->put(id, own session)
    }
}

fn (app: App).is_known(id: u64) bool {
    lock app.sessions {
        return app.sessions.contains(id)
    }
}

struct Routes {
    table: std::ReadWriteMutex<Map<String, Route>>,  // read by every request, replaced by a reload
}

fn (r: Routes).find(path: String) ?Route {
    lock r.table {  // shared: requests look up at once
        let route = r.table.get(path)
        if route == null {
            return null
        }
        return route.clone()
    }
}

fn (r: Routes).reload(table: own Map<String, Route>) {
    lock mut r.table {  // exclusive: waits for the lookups in progress
        r.table.* = own table
    }
}
```

## Work split between tasks

- **A concurrent loop is a `for` loop that spawns.** There is no parallel-loop statement and no `std` module for it: the loop runs in place, on the task that wrote it, with `break`, `try` and its own locals, and each `spawn` line shows what runs elsewhere.
- **State the tasks only read is borrowed by each, with no clone.** The borrow rules already allow any number of readers. State they change sits in a `std::Mutex` inside the borrowed value.
- **A list is split between tasks by `for x in mut xs`, an item a task, or by `for part in mut xs.chunks(n)`, a run of `n` items a task**, the last shorter. `chunks` is a form the compiler knows after `in` ([Control flow and forms](control-flow.md)). Each pass's task borrows a different part with `mut`, so each part has exactly one writer.
- **Results of one kind go to a list, `xs->push(spawn f(x))`, or to a reduction, `total += spawn f(x)`,** in spawn order either way.
- **`limit: n` bounds fan-out:** `taskgroup (io, limit: 8) { for url in urls { pages->push(try spawn fetch(url, client, io)) } }` runs at most eight at once. A loop that needs producer backpressure, as an accept loop that must stop accepting when saturated, uses a bounded channel and workers that receive from it, because `send(x, io)` waits visibly.

```rust
fn blur_row(row: mut []u8, kernel: Kernel) { … }

fn (image: mut Image)->blur(kernel: Kernel, cpu: std::Cpu) {
    taskgroup (cpu) {
        for row in mut image.pixels.chunks(image.width) {
            spawn blur_row(mut row, kernel)  // each task its own row; every task reads the same kernel
        }
    }  // every row is blurred, and image.pixels is the caller's again
}

fn sum_parts(numbers: []u64, size: usize, cpu: std::Cpu) u64 {
    var total: u64 = 0
    taskgroup (cpu) {
        for part in numbers.chunks(size) {
            total += spawn sum(part)  // added at the `}`, in spawn order
        }
    }
    return total
}

fn save_all(docs: []Doc, io: std::Io) !SaveError {
    taskgroup (io) {
        for doc in docs {
            try spawn doc.save(io)  // a bare `spawn doc.save(io)` would lose the error: doesn't compile
        }
    }
}
```

## Tasks that arrive over time

- **A loop that accepts or receives, and spawns in each pass, runs a task for each item that arrives**, as a server does for its connections. Each task owns its item and borrows what the function shares.
- **A task starts when its item arrives and is gone when its function returns.** Nothing is created up front, so the number of tasks follows the items in progress.
- **The loop ends as any loop does**, and the `}` then waits for the tasks it started.
- **A handler is spawned without `try`, and gives nothing**, so one bad client cancels no other connection. A handler deals with its own failures.
- **A server counts its own connections.** Nothing holds back an accept loop that spawns.
- **A server that must stop while it waits in `accept` accepts through an `io` that stops**, `listener->accept(io.until(shutdown))` ([Signals](#signals)).

```rust
fn serve(listener: mut net::Listener, app: App, io: std::Io) {
    taskgroup (io) {
        for {
            let conn = listener->accept(io)
            if conn.error != null {
                break
            }
            spawn handle(own conn, app, io)  // moves the connection in; the task borrows app
        }
    }  // every handler has finished
}

// Owns its connection, and borrows app together with every other handler.
fn handle(conn: own net::Connection, app: App, io: std::Io) { … }
```

## Signals

- **A shutdown on a signal is a `std::Stop` that the signal requests:** `std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)` happens at the first of the signals listed. A wait ends at it as at any stop, through `io.until(shutdown)`, with `std::IoError.Cancelled`. There is no `Io` of its own kind and no `signal` module.
- **`std::Signal` is an enum of what the OS sends, and the call lists the ones it means**, as Go's `signal.NotifyContext(ctx, os.Interrupt, syscall.SIGTERM)` does. Readers given `on_signal(io)` all asked which signals, and a program that drains on terminate but dies at once on Ctrl-C writes `[std::Signal.Terminate]`.
- **`std::Signal`'s set is closed**, shared with [Processes](effects.md#processes), which sends signals and reads the one that ended a child: a variant added later would break every exhaustive `match`, so it names every signal a program sends or meets, and `Other{ number: u8 }` the rest: `Interrupt`, `Terminate`, `Hangup`, `Quit`, `Kill`, `Abort`, `Alarm`, `BrokenPipe`, `User1`, `User2`, `Pause` (`SIGSTOP`), `Suspend` (`SIGTSTP`), `Continue`, `WindowChange`, `SegmentationFault`, `BusError`, `Arithmetic` (`SIGFPE`), `IllegalInstruction`. It has `==`; `std` gives a named signal as its variant, never as `Other`, and an `Other` means the signal its number names, so `Other{ number: 2 }` holds `SIGINT`, though `==` and `match` see the variant written. `${s}` writes the C name, `SIGKILL`.
- **`Stop.on` refuses what it can't hold:** `Kill` and `Pause`, which no process can hold; the faults and `BrokenPipe`, which start-up owns; `Continue`; and `Other{ number: 0 }`. A literal list doesn't compile; one built at run time panics. `sim.signal` takes the same set.
- **A signal listed is held, and one not listed keeps its default.** While a stop made by `on` exists and hasn't happened, its signals don't end the process. The first requests the stop and gives their defaults back, so a second ends the process and a stuck shutdown stays stoppable. Dropping the stop gives them back too.
- **Only what goes through an `io` joined to the stop stops.** Calls through `io` still work, so a rollback at an exit runs and output is written; a signal cancels nothing else.
- **`on` can't fail, and any number of stops may exist at once.** A signal is held while any stop that lists it exists and hasn't happened; the first such signal requests every one. So `main` needs no wrapper for a `try`, and two tests or two libraries can each make their own.
- **A simulated world delivers a signal with `sim.signal(std::Signal.Terminate)`**, beside `sim.set_env`, so a test of a shutdown runs the same way every time. A signal no stop of the world holds does what the target's OS does by default: nothing for one it ignores (macOS ignores SIGIO and SIGINFO, which Linux doesn't), a panic for one that would end the process. A test of a function that takes a stop may pass a `std::Stop.new()` and request it.
- **Graceful shutdown is one function and one block.** The accept loop waits through `io.until(shutdown)` and ends at the signal. A session waits for its client through `io.until(shutdown)` too, so an idle one ends at once, and writes through an `io` not joined to it, so a reply in progress is finished. The sessions' `io` stops at `shutdown.after(d)`, stopping those still running. After its loop the body requests the stop itself, so the count starts when accepting ends, by the signal or not; Go's `signal.NotifyContext` hands back a `stop` to call as well.
- **The grace period is a stop made from the stop**, because it adds no grammar and no second way to stop: a task's `io` stops, as at any cancel, and a reader can trace why a write is cut. With the body's own request it is the one form that stops the sessions a fixed time after accepting ends for any reason.

```rust
fn main(io: std::Io) !std::IoError {
    var listener = …
    let app = …
    let shutdown = std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)
    serve(mut listener, app, shutdown, io)
}

fn serve(listener: mut net::Listener, app: App, shutdown: std::Stop, io: std::Io) {
    let cutoff = shutdown.after(10s)  // happens ten seconds after shutdown does
    let io_sessions = io.until(cutoff)
    taskgroup (io) {
        for {
            let conn = listener->accept(io.until(shutdown))  // fails once shutdown has happened
            if conn.error != null {
                break
            }
            spawn session(own conn, app, shutdown, io_sessions)
        }
        shutdown.request()  // accepting has ended, by the signal or not
    }  // every session has ended, or was stopped at the cutoff
}

fn session(conn: own net::Connection, app: App, shutdown: std::Stop, io: std::Io) {
    let halves = (own conn).split()
    var input = std::BufferedReader<net::ReadHalf>.new(own halves.reader)
    var output = own halves.writer
    for {
        // The next command: thirty seconds, or until shutdown.
        let line = input->read_line(4096, io.until(shutdown).within(30s))
        if line.error != null {
            return
        }
        if line == null {
            return  // the client closed its end
        }
        let reply = execute(line, app)
        // Not joined to shutdown: a reply in progress is finished.
        if output->write("${reply}\n", io.within(10s)).error != null {
            return
        }
    }
}
```

## Kept open

What is deferred stays reachable with no redesign of what is built, so long as these hold. A change that adds a wait or a kind of event checks itself against them.

- **Once or many.** What happens once is a `std::Stop`; what happens many times arrives on a channel: a signal on every hang-up, a change told to every task. So one way to wait on several channels (question 193) covers every wait on several things, and a reload on hang-up is a receiver of `std::Signal`, not a type with a wait of its own.
- **Publish under the lock, wake after unlocking.** A runtime notification links the waiter or marks its word ready before releasing the source. The thread sends its pending wakes after the outermost unlock, before parking. Otherwise a woken thread can run straight into the held lock and have to sleep again. A pending post keeps its wakeup open, even if a deadline or another source has already ended the wait.
- **Every wait that takes a capability does its one thing or has no effect**, and parks its caller on the one waiter that a stop, a time and any number of sources can wake. A channel's send and receive, a sleep, a socket's accept, connect, read and write, a read of standard input, `fs::Lock.open`, a signal's stop, `std::http`'s disconnect stop, a TLS connection's handshake, reads and writes, `process::Command.run`, `process::Child`'s `wait`, and a pipe's reads and writes are so ([Effects](effects.md)); a write a stop ends partway leaves the bytes before it sent, as no system call takes them back. In a page a `js::Stream`'s `next` and a [browser queue](javascript.md#events)'s `next` and `send` are so too; a call that waits for a `Promise` has begun its work by then, and what that did stays done ([JavaScript](javascript.md#calling-javascript)). It is what lets a wait on several things have exactly one of them happen, and an event loop replace a thread a task with no change to a program.
- **What ends a wait early rides on its `io`**: a time, a stop, a block's cancel. So a wait on several things needs no case for any of them.
- **A send that doesn't happen leaves its value with the program.** `send` alone drops a value it couldn't send ([Costs accepted](#costs-accepted)); a send offered beside other waits moves its value only if it is the one that happens.
- **A call through a stopped `io` fails at once, whatever is already there**: a `receive`, a buffered read and a wait on several channels alike, so a stopped `io` wins over an arm that is ready.

Where each deferred thing goes from here:

- Waiting for several things at once: a statement over channel operations, question 193's tentative form or another these rules carry as well.
- Something that happens again and again: a channel, by the first rule; for telling every task of a change, a kind of channel whose every receiver gets every value.
- One task's result before the `}`, or one task stopped alone: a channel of one value; a `std::Stop` of its own, which then needs a stop's `clone()`, as a channel's end has one.
- I/O at an exit after a block cancels, such as a rollback: the shield of Kotlin, Trio, Go and Zig. The caller grants the time, never the callee: a block first requests a stop its tasks watch, and stops their `io` a set time later, the Signals sample's shape with a failure where the signal is.
- Scale toward a million waiting tasks under the same waiter. A guarded mapping per stack limits this today.
- The time an `io` has left, a wait for a stop itself, one stop out of two as a value: a function of `std` each.
- A task that outlives its function: a stop supplies the way to end one.

## Costs accepted

- **A thread for each real I/O task on the threaded backend**: thousands of connections, not a million.
- **On epoll, a task that runs without waiting occupies one I/O place until it finishes.** Long computations go on `cpu` (a one-task `taskgroup (cpu)` offloads serial work in a handler), and a function that calls C that may wait is marked [`#c(blocks)`](c-abi.md#c-wrapper-marks). Development builds report `io-thread-held` after 100 ms of sampled worker CPU time and blocking system calls in one task turn, excluding private runtime lock sleeps. Without procfs sampling or a worker CPU clock the watchdog falls back to wall time, so scheduling delays can also trigger the note. Release builds have no watchdog.
- **The `cpu` bound isn't the program's to pick**, only to lower with `limit: n`.
- **A parked `cpu` task can still cost an OS thread.** Even one group can need a thread per task if they all wait in the OS; size worker loops from `cpu.parallelism()`. Even without a thread, each separate `io` or `cpu` stack needs address space and two Linux mappings, one for the guard. With a 65,530 mapping limit, fewer than 32,765 such stacks fit. Running out of mappings or threads is a panic.
- **Tasks that poll on every slot for what an unstarted task does wait for it longer the more they are**: a hundred of them on four CPUs, over a second. A wait on a channel has no such delay.
- **The simulated world can't see a placement mistake:** `taskgroup (io) { spawn crunch(x) }` passes every seed; only the development watchdog flags it.
- **`let cpu = io.cpu()` takes a line** above any compute block or call from I/O code, and a timed `cpu` comes from `io.within(d).cpu()`.
- **What a task borrows is held until its block's `}`**, so a line well below a `spawn` can be rejected for it. The error names the `spawn`; the line itself shows nothing.
- **In a loop of the block, a change anywhere in the loop to what a task spawned in it borrows doesn't compile**, even on a path that leaves the loop before the next pass. So does a read of the list whose items tasks borrow with `mut`.
- **Whether a bare argument of a `spawn` moves or is borrowed follows the signature**, as in any call. Only `own x` shows on the line.
- **The `io` a task gets is narrowed by its block**, which the line doesn't show.
- **A task's body is a declared function.** A two-line task takes a function of its own.
- **A block can't be passed to a helper or kept in a struct.** A type that needs a background task offers a function the program spawns visibly.
- **`taskgroup`, `spawn` and `lock` are syntax tied to `std`.** A package can't write a block, a scheduler, a function shaped like `spawn`, or a lock that uses `lock`.
- **`taskgroup (io) {` is the one block whose header takes parentheses**, and `limit: n` is a label where calls take positional arguments.
- **`limit: n` queues rather than applying backpressure.** It bounds running tasks, not queued records, and doesn't slow an endless accept loop.
- **The header is a form of its own**, where agents write `var tasks = std::TaskGroup<void>.new(io)`: the error has further to go.
- **`user = try spawn load_user(…)` reads as an assignment made now.** It is made at the `}`, and only if no task under `try` failed; nothing can read `user` before then.
- **A result is declared above its block, with its type:** one line a result.
- **A place a `spawn` writes is borrowed whole until the `}`.** A loop that pushes into `analysed` and writes `rows[i].attempts` beside it needs two lists, joined after the `}`.
- **The body isn't cancelled when a task under `try` fails.** A body blocked on a wait its tasks don't end, as an `accept` through an `io` no task stops, holds the `}` and the error up. A receive loop sees its channel close as the tasks end, and a server spawns without `try`; a body that must end with its tasks waits under a `std::Stop` they request, `accept(io.until(failed))`.
- **The error a `try spawn` returns is the first in time**, which the threads decide on a real `io`.
- **No `spawn` into an outer block from an inner one.** A pipeline that analyses on `cpu` what fetchers on `io` send moves the fetching into a function spawned in the `io` block, around a `cpu` block that holds the receive loop.
- **A method destination takes the spawned call alone:** `counts->put(key, spawn count(url, io))` doesn't compile; the task gives the pair to a list, put after the `}`.
- **A `try spawn` takes the function's error type.** A task with another error type keeps its `T!E` in its place, wrapped after the `}`, and cancels nothing; or a wrapper function wraps it.
- **Shared state lives no longer than the block whose tasks borrow it**, and every part tasks change is behind a mutex.
- **Two parts of one list split at an index can't go to two tasks with `mut`**: only the items of `for x in mut xs` and the runs of `chunks` are told apart (question 147).
- **A C handle goes to a task on its author's word alone**, `std::AnyThread`, which nothing checks ([C ABI](c-abi.md#costs-accepted)).
- **A locked place is the mutex outside its block and the data inside.** A diff hunk that cuts off the `lock` line shows `m->push(2)` with no sign that `m` is the data; the misleading lines, a format, don't compile.
- **On a `std::Mutex`, the `lock` line doesn't show that a read is exclusive**: only the type says.
- **The writer picks the mutex type**, and a `std::ReadWriteMutex` with short sections under contention is slower than a `std::Mutex`.
- **A long place repeats at each use** in a `lock` block; a method on the data's type keeps it short.
- **Data in a mutex, a channel and a `std::Stop` change through a read-only borrow**, so `let` and a read-only parameter don't promise unchanged.
- **Nothing stops I/O or a channel wait while a lock is held.**
- **A `lock` waits with no capability on its line**, and isn't interrupted. The word says it waits.
- **Tasks that lock two mutexes in opposite orders hang** on a real `io`; only the simulated `Io` panics.
- **A sender that another function or a struct still holds hangs a receive loop** on a real `io`, as a forgotten `close()` does. Only the simulated `Io` panics; within one function the `receive` doesn't compile.
- **A receive that waits for a value compiles while the function holds a clone of the sender**, and so does the first receive of a loop whose body releases the clone on every pass: if no value comes, it waits forever on a real `io`, and only the simulated `Io` panics. Telling it apart would take counting the values sent before it.
- **`receive` while holding a sender is rejected even where a function sends to itself between two receives**, or where the path that still holds it is kept away by anything but a later test of the `bool` `let` or parameter whose `if` closed it; and an end moved into a local of its own isn't followed. In a receive loop's body, a release counts only where every path to the next receive makes it: a close or move of the clone, or a `clear()` of the list that holds it with no write to the list after it; any other write to the list may add a sender, so a body that clears the list in two branches, as before a `continue` and at its end, or writes it after the clear, doesn't compile. Nor does a body that may put a sender where the check doesn't follow it, even where it puts none: it writes another local made before the loop that can hold one (a second list, an optional, a struct), or uses one that holds a channel carrying senders, or an interface value with a function that takes one.
- **A `receive` under a `within` limit compiles while the function holds a sender**, so a forgotten `close()` waits out the limit and reads as a timeout, where without the limit it doesn't compile.
- **A capability on every channel call.** A task that only computes passes `cpu` to receive.
- **No `select`.** A task can't wait to send and to receive at once, and merging channels it doesn't own costs a forwarding task for each.
- **A value that couldn't be sent is dropped**, not handed back.
- **`clone()` on a channel end is not a deep copy**, and `std` counts ends out of sight.
- **A block's `}` waits with no bound of its own.** A bound is the capability its tasks are given.
- **I/O at an exit doesn't run through a stopped capability.** A `rollback` through a cancelled `io` ([Cleanup](effects.md#cleanup)) fails with `Cancelled` too, and the connection closes without it.
- **A cancelled task that computes without polling `cpu.cancelled()` holds up its block** until it finishes; a deadline doesn't bound a computation that makes no `io` call.
- **A receive whose `io` has stopped looks like a closed channel.** Code that cares asks `io.cancelled()` or `io.timed_out()`.
- **Some calls can't be bounded on some platforms**, as a read of a regular file on Linux without `io_uring`: such a call sees the stop at the next one. A pipe read with a deadline on Linux needs a nonblocking transfer; if the kernel doesn't offer it on the original descriptor and a private reopen is unavailable, the read returns an I/O error rather than waiting unbounded.
- **With `io` and a narrowed local both in scope, passing the wrong one compiles**: a `spawn` handed `io` where `io_sessions` was meant escapes the grace period. A limit written in the call has no second name.
- **`io.within(d)` and `io.until(stop)` are functions on `io` that give a capability**, where every other value is made by a function on its type.
- **A function can't see what else stops the `io` it was handed.** From `session` alone no reader can tell its writes end ten seconds after the shutdown; `serve` says so.
- **A stop its caller picks is one more parameter**, or a field of what the tasks share, in each function that waits under it.
- **`stop.after(d)` can read as `d` from now, and `io.until(shutdown)` as waiting until the shutdown**; a plain `io` on a rollback beside limited calls can look like a slip, so a comment says it is meant.
- **A writer's `io.timeout(d)` costs a retry**: namers wrote `timeout`.
- **A narrowed `io` for a task takes a local above the block**, and a second line where its stop is made from another.
- **A function that needs two worlds is split in two.**
- **The signals are listed at every `std::Stop.on`**, where most programs mean interrupt and terminate.
- **The sessions stop a fixed time after accepting ends only where the body requests the stop after its loop.** A body that doesn't waits for the signal.
- **Every I/O error type carries `Cancelled`**, so an exhaustive `match` has that arm.
- **A signal that arrives before `std::Stop.on` still ends the process.**
- **A program can't react to a signal and carry on:** a `std::Stop` happens once, and a reload on every hang-up waits for a channel of `std::Signal` ([Kept open](#kept-open)).
- **A library called from C shouldn't call `std::Stop.on`**, as its host owns the signals. Nothing enforces it.

## Alternatives considered

| Idea | Why not |
|---|---|
| `async`/`await` | Splits every library in two |
| A mandatory runtime, as Go's | Baggage in every binary, and it breaks the C ABI |
| The program choosing its scheduler: an event loop or `ThreadPool.new(8, io)` it builds, as tokio's runtime builder | A function that takes `io` would work, hang or panic by what its caller built, and a pool's size would be a number in every program. Code is blocking style and every wait takes a capability, so the build chooses instead, with no change to any source |
| `cpu` merged into `io`, as Zig's `Io.Threaded` does both jobs | A call that only computes would show `io`, and ten thousand compute tasks would be ten thousand threads unless `io` hid a pool too. Merging later is a rename; splitting later a decision at every signature |
| A group as a value, as in Go's `errgroup` | Where a borrow ends would depend on the path taken to the wait; a local can be moved, returned or passed, and each needs a rule. Go's forgotten `g.Wait()` compiles and loses the error |
| A group kept in a struct field, or passed as a parameter, as Trio's nursery | A field hides background tasks in constructors and breaks "every wait takes a capability"; a nursery parameter is a second `spawn` model (no borrows, no `try spawn`, no result places), where `spawn service.run(io)` in the caller's block keeps every long-lived task on one screen |
| A closure as a task's body: `g.Go(func() error { … })`, Rust's `s.spawn(\|\| …)` | What a task borrows, changes and moves would show only inside the body; closures would capture `mut` and capabilities, and sharing would need a `Send`-like mark |
| The block and `spawn` as functions, as Zig's `g.async(io, f, .{args})` | Arguments run before a call; a block argument is a closure that changes locals and waits; a tuple of arguments is a pack, which holds no borrow ([Generics](generics.md#alternatives-considered)); no signature says "runs this once, then waits" |
| A typed handle per spawn, as Rust's `JoinHandle`, Kotlin's `Deferred`, Java's `Subtask`, Zig's `Future` | A list of handles is a stored value holding borrows; a borrow would end wherever `wait` is called, path by path; a failure isn't seen while waiting on another handle |
| Tasks that write into `mut` slots and return nothing, as Go's `errgroup`, Zig's `Io.Group`, Trio | Slots need zero values or nullable types and an unwrap after; writes to `out[i]` from many tasks can't be told apart; a wrapper function per result |
| A `parallel for` statement with an inline body, as OpenMP | Its body looks like a loop body that runs in place but runs on other tasks: no `break`, no change to a name outside it. A `for` that spawns does run in place |
| `go`, `async`, `fork`, `start`, `run` or `task` as the word | `go` is detached; `async` promises an `await`; `fork` suggests a copied process; `start` and `run` are common local names. `spawn` is Rust's and Zig's word |
| A cap at which `spawn` waits, as Go's `errgroup.SetLimit` | `spawn` would wait with no capability on its line, and a spawn loop sending into a bounded channel the body drains below would deadlock |
| A reference-counted read-only wrapper for sharing, as Rust's `Arc` | Hidden counting, and no answer for separate writable chunks; a task borrows instead |
| One task that owns shared state, reached through a channel (actors) | For state on a hot path every access waits in one queue, and each read needs a reply channel |
| A fixed pool of workers receiving from a channel, as the server's handlers | Every task exists up front and the count is fixed, where a server can't know its connection count |
| A cancel token passed to every I/O call, as Go's `context` | One more argument on every I/O signature and call. A `std::Stop` is joined to the `io` only where a wait needs it |
| Cancellation as hidden state of the current task, read by any `io` it calls through | State per task that no signature shows, and a second way to stop beside the visible deadline |
| Ending a cancelled task by unwinding | The language has no unwinding |
| Cancellation reported once and then cleared | A retry loop swallows it and the task carries on |
| A `cancel()` function on a group, as Swift's `cancelAll` | Leaving the block already does it |
| A timeout argument on each I/O function | With no default arguments every call passes it, and a function that makes several calls splits the budget by hand |
| A deadline set on the resource, as Go's `conn.SetDeadline` | Changes `conn.read(io)` at a distance, and there is nothing to set it on while connecting |
| A limit as a scope, `withTimeout(d) { … }`, as Kotlin, Trio and Python's `asyncio.timeout` | The bounded calls don't show it, and a hunk that cuts off the header shows a limited call as a plain one; inside, `io` is another `io` under one name, which no-shadowing forbids; `try` inside leaves the function, so a rollback after the block takes a helper |
| A timeout as a race between the operation and a sleep | A new group policy and an extra task for every timeout |
| One channel type for both ends, as Go's `chan T` | Nothing shows when the senders are gone, so every producer needs a manual `close()` |
| Unbounded channels, as Rust's `mpsc::channel` | Memory grows without anyone seeing it |
| A receive with a timeout of its own, as Rust's `recv_timeout` | A wait takes a capability, so `receive(io.within(d))` bounds it as it bounds any call |
| Refusing every `receive` while the function holds a sender, one with a time limit included | The limit already ends the wait, so the refusal would have no hang left to prevent, and a timed poll of a channel the function also sends on would need a helper function |
| A mutex and a condition variable in place of channels | Lost wake-ups and deadlocks |
| Racing tasks to wait on several things, the first cancelling the rest, as Swift's task group, Trio, Java's `anySuccessfulResultOrThrow` | Two tasks can each finish a receive before the cancel lands, so a value is taken twice or dropped; and a task is a thread here. It stays the way to race requests |
| A wait on several things whose cases are any waiting call, as tokio's `select!` | A losing read may have consumed bytes: only calls that happen whole or not at all can be cases |
| A guard value, `let g = m.lock()`, unlocking on drop, as Rust's `MutexGuard` | A borrow can't be stored, so the guard would hold a raw pointer; the section's extent is implicit; the guard could move to another task |
| A callback to reach a mutex's data, `m.with(f)` or `m.read(fn …)` and `m.write(fn …)` | The change shows no `mut` at the call; a closure captures nothing `own` or `mut` and no capability; `return` and `try` leave only the callback; every compound section becomes a named function |
| Fields marked with their lock, as Clang's `GUARDED_BY` and Java's `@GuardedBy` | The guarded group has no type, so no methods and no helper takes it whole. Named, it is `std::Mutex<Stats>` |
| Calls that lock, as Ada's protected objects | Each call is its own lock, so a check and an act on two lines compile and race |
| `std::RwLock` as the name | `Rw` would be `std`'s one abbreviation, and `Lock` beside `Mutex` reads as another family |
| Signals on a channel, as Go's `signal.Notify`, for a shutdown | The accept would wait on the listener and the channel at once. It stays the form for a program that reacts and carries on ([Kept open](#kept-open)) |
| A signal cancelling the main task, as Python's `KeyboardInterrupt` | Only a hard stop: once cancelled, I/O at an exit fails and buffered output is lost. A `std::Stop` stops only what goes through an `io` joined to it |
| A signal handler callback, as in C and Node | Runs at an arbitrary moment, and with no globals it has no state it can safely touch |
| A raw pointer on a `spawn` line with no word on its type | A C library may tie an object to the thread that made it. Rust's raw pointer is neither `Send` nor `Sync` ([C ABI](c-abi.md#alternatives-considered)) |
| A second word for a type many tasks may use at once, as Rust's `Sync` | A read-only handle reaches only what C declares `const`, so sharing one changes nothing; Rust needs the word because a shared reference can still change what it points to |
| `std::Mutex<T: std::AnyThread>`, as Rust's `Mutex` is `Sync` only for `T: Send` | Every generic type that wraps one would repeat the constraint, and a mutex one task keeps would be refused. Its contents reach another task only when the mutex crosses a `spawn` line, which checks them |
| A `spawn` in a generic function checked per instance, as C++ templates or Zig's `comptime` | A caller would learn from an error in another body that its value goes to other threads, and a library that adds a `spawn` would break callers with no change of signature |

### Not yet

- **Waiting for several things at once, `select`.** `io.until(stop)`, `io.within(d)` and a channel of an enum cover most of Go's uses; question 193 has the tentative form and its trigger.
- **`send_now`, `receive_now` and `len()`**, which never wait. A loop that polls is a second way to wait, and `len()` is stale once read. Not `try_send`: `try` already passes an error up.
- **A shield from cancellation for I/O at an exit**, as Kotlin's `NonCancellable` or Trio's shield. Closing a connection covers the common cases; where it comes, the caller grants the time ([Kept open](#kept-open)).
- **Interrupting a system call another thread is blocked in.** Needs signals; a real `io` waits on its stop beside the call instead.
- **`io_uring` for the disk calls that still take a helper**: a directory's listing, and creating, renaming or removing a name. When an I/O-heavy program's profile shows those handoffs; it is disabled in many sandboxes, so it can't be the only path.
- **Compiler-inserted yield checks for epoll tasks**, as Go's preemption. When a program needs them; long computation belongs on `cpu`.
- **A header clause naming the stop a block's tasks get, `cancel d after shutdown`.** When programs hand the wrong `io` to a `spawn`. It read best of the forms tried, but it is a second way for a block to cancel.
- **A signal that recurs, as a reload on hang-up.** It comes as a receiver of `std::Signal` ([Kept open](#kept-open)).

## Open questions

### Deferred until a program needs it

147. **Two parts of one list for two tasks.** A sort that halves its list and sorts each half on a task has the tasks borrow `mut xs[0..<p]` and `mut xs[p..]`, which the compiler can't tell apart from two borrows of one place. The candidate is a second form beside `chunks` that splits at an index. Two writable names into one list meet the same limit, `let a = mut nodes[i]` beside `let b = mut nodes[j]` ([Memory](memory.md#names-for-places)): `borrowed`, whose fix changes the items through their indices or swaps them.
308. **Atomics.** `std` has none: a counter several tasks add to is a `std::Mutex<u64>`, a lock around one add. Go has `sync/atomic` (`atomic.Int64`, `Add`, `Load`, `CompareAndSwap`), Rust `std::sync::atomic`, Zig `std.atomic.Value`; a kernel has no OS mutex, so its layer needs them ([Memory](memory.md#programs-with-no-os-kept-open)). Open in it: which orderings a program may name (Go gives one, sequentially consistent; Rust and C five), and how an atomic field fits the rule that a value shared between tasks is changed only under `lock`. Trigger: a program whose shared counter or flag measures the mutex as its cost, or the first program with no OS.
193. **Waiting for several things at once.** Trigger: a program that needs to send and receive at once with backpressure, or to merge channels it doesn't own without a forwarding task. What `receive(io.until(stop))` and `receive(io.within(d))` don't cover: two channels at once, and to send or to receive, whichever can happen, as a dispatcher that hands out jobs while it takes outcomes. Without it a session that serves its client and its room is two tasks, a mutex around the writer and a stop of its own that every exit must request. Three writers given the language with stops, and no form, each wrote the same one (tentative):

     ```rust
     var io_idle = io.until(shutdown).within(60s)
     select (io_idle) {
         typed.receive() as line =>
             …
         inbox.receive() as message =>
             …
         failed as error =>  // the io gave up: the shutdown, or sixty seconds
             …
     }
     ```

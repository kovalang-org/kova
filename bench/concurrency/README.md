# Concurrency

One [scoreboard](../README.md) program takes `pingpong`, `spawn`, `mapreduce` or `lock`. It prints a result checksum and elapsed kernel nanoseconds on one line. Map-reduce also prints the input tile digest before the result. The scoreboard checks the digests and measures whole-process user plus system CPU time separately.

- **`pingpong`** starts at zero and makes 1,000,000 round trips. The responder increments the counter, which the initiator sends back on the next trip. Both channels have capacity zero in every lane: the send must meet a receive. Buffered or unbounded channels would not measure that rendezvous. With the single-CPU mask, Go's two goroutines share one P (one scheduler slot). Kova's two fibers share one epoll worker. Rust's `sync_channel(0)` is the standard-library rendezvous channel; the two participants are OS threads, so their handoffs can involve the OS scheduler even on one CPU.
- **`spawn`** starts and joins 1,000,000 tasks. Task `i` returns `i + 1`; both lanes launch batches of 1,024 and sum the results after each batch. Rust's standard-library `spawn` creates OS threads. An ordinary Rust program would split such short work among a few scoped threads, as in `mapreduce`, or use a task runtime. The former doesn't measure a launch and join per job; the latter isn't a standard-library port. There is no Rust lane for this kernel.
- **`mapreduce`** prepares 96 MiB of bytes by repeating `0` through `255` and hashes the first 4 KiB tile (64-bit FNV-1a) before starting the clock. Each lane uses read-only slices of `ceil(input length / workers)` bytes, with a shorter final slice if needed. Each byte `x` is widened to 64 bits, mapped to `x*x + 3`, and accumulated directly into a 64-bit partial sum. The caller adds the partial sums after joining. There is no mapped array. On baseline x86-64, Rust's release compiler vectorizes the ordinary iterator reduction; the Go loop is scalar and the Kova loop is scalar and unrolled, with checked accumulation.
- **`lock`** splits exactly 1,000,000 increments among N workers, giving one extra increment to each of the first `1,000,000 % N` workers. Each acquisition protects one increment to the same 64-bit counter; each lane reads the final counter after joining.

| Lane | Ping-pong | Spawn and join | Map-reduce and lock |
|---|---|---|---|
| [Kova](kova/src/main.kova) | `std::Channel` on `io` fibers in the native Linux executable | `taskgroup (cpu)` tasks on reusable native worker threads | One `cpu` task per chunk or lock worker, with `std::Mutex<u64>` for the counter |
| [Go](go/main.go) | Built-in channels on two goroutines, including `main` | Goroutines, `sync.WaitGroup` and one result slot per task | Goroutines and `sync.Mutex` |
| [Rust](rust/src/main.rs) | `sync_channel`, the main thread and one scoped OS thread | — | Scoped OS threads and `std::sync::Mutex<u64>` |

No C lane: C has no standard lightweight tasks or channels, and a pthread per short job measures OS-thread creation, not lightweight task scheduling. There is no async runtime or third-party library in any lane. None of these rows is in the headline set.

Use CPU time for the single-CPU `pingpong`, `spawn` and uncontended `lock` comparisons. Use **elapsed kernel time** for `mapreduce` (even at one CPU) and for contended `lock`; report process CPU alongside it to show how much CPU that throughput costs. The process CPU figure includes setup, notably input allocation, generation and page faults for `mapreduce`. It is not a ratio of reduction speeds. Compute scaling against the same lane's one-CPU kernel time.

The scoreboard runs on one logical CPU. To measure scaling, run the same release binaries with affinity masks of 1, 2, 4 and all available logical CPUs (`taskset -c CPUS PROGRAM mapreduce` on Linux). Use the same mask for every lane at each count. Worker counts come from `cpu.parallelism()`, `runtime.NumCPU()` and `thread::available_parallelism()`; use a host without a tighter CPU quota and leave `GOMAXPROCS` unset. For `lock`, measure both the one-worker case and the widest mask for contention.

From the repository root:

```sh
python3 bench/bench.py bench/out/concurrency-check --kova "$(command -v kova)" --smoke --only concurrency
```

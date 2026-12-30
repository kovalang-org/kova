# Task semantics matrix

From the repository root on x86-64 Linux with Clang, GNU `timeout` and `nm` (see [shared host instructions](../README.md) if applicable):

```sh
kova=$(python3 tools/dev_compiler.py)
python3 tests/probes/run.py "$kova" --filter=tasks --jobs=1
```

The matrix is opt-in, not part of the default checks. Run it after changes to task scheduling, group cancellation or deadlines, or simulated task ordering. Filter a single row with e.g. `--filter=tasks-matrix-io-records` for a narrow change. The language cases and ownership matrix cover the common forms; this matrix couples nested schedulers and 100,000-job cases with both dispatchers, sanitizer runs and exact seeded traces. Failed lanes print their captured commands, statuses and output in the probe log. To keep logs for passing lanes too, run `gen.py` and `run.py` with a private scratch directory and an installed `kova` (`run.py --kova /absolute/path`) alongside `kova-threads`.

The scenario table is a set of targeted interactions, not a Cartesian product. Each row has its axes and expected verdict in `expect.json`. `--only SUBSTRING` selects rows; `run.py` can also select one backend or sanitizer. Run each matrix on its own scratch directory.

- Real I/O (native threads and epoll), the real CPU pool, and simulated I/O. The runner uses `kova-threads` for the threaded lane and the ordinary compiler for the epoll lane. Outside Linux the runtime has the thread backend alone, so the runner has one lane there, threaded, built by the ordinary compiler. The runner checks real-I/O executables for the selected dispatcher symbol. CPU and simulated workloads run in binaries built with both settings; those settings don't replace the CPU pool or seeded scheduler.
- Depths 1–3, no limit / 1 / 4 / more slots than jobs, 1 / 1,000 / 100,000 jobs plus small fault cases. The 100,000-job rows bound live jobs, not records; requiring 100,000 live native threads is not a portable stress test. Nested groups open from a spawned task, not only lexically on the opener. Dedicated rows mix I/O→CPU→I/O and pass a simulated world as `std::Cpu`.
- Bare statements, indexed assignment, `+=`, `->push`, `try spawn` (including statement forms used by the nesting), and storing a failure without `try`. Checks count, exact write values in spawn order, discarded owning results and unstarted owning arguments, failure propagation, an exact child panic, sticky stop/deadline errors, early exit, and rejection of reads/changes during a group borrow. Bounded channels cross groups; sender closure drains them, and losing the receiver of a full buffer rejects an owned send without dropping a waiter.
- ASan includes leak and UB checks; TSan is a separate build. Each build and executable has a wall limit. Panic cases must abort with the expected message and no sanitizer report before the abort (an abort itself cannot exercise exit-time leak checks). The simulated trace row repeats two seeds, requiring exact repetition within a seed, different traces between seeds, and the full set of expected events.

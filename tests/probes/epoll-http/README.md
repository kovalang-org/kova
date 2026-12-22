# Stock HTTP on one, two and four epoll workers

From the repository root, run `python3 tests/probes/run.py "$PWD/kova-out/compiler/bin/kova" --filter=epoll-http`. Requires x86-64 Linux, procfs, IPv4 loopback, Python 3 and Clang with ASan/LSan/UBSan and TSan. Each mode builds the same app with `kova build --release --out-dir=.` for 1, 2 and 4 internal workers. Temporary binaries and logs are isolated and removed; C objects come from the probe run's shared cache.

The app uses the unmodified `std::http::serve`. All ports are ephemeral. The driver checks:

- 64 exact replies in pipelined pairs on one keep-alive socket, a timed reply, exact `100 Continue`, and the status and bytes of the echoed body. The body read and disconnect watch must be registered simultaneously on the same socket in separate epolls, with `EPOLLIN` and `EPOLLRDHUP`, respectively.
- One injected `EMFILE` at the accept syscall boundary, then stock retry through its real 10 ms sleep and normal kernel accepts.
- A real downstream TCP read with both peers silent and the watcher armed. Another client gets a correct reply before FIN behind unread client input stops the handler. The downstream buffer is unchanged and the peer sees EOF.
- SIGTERM with idle and active clients: accept retires and the idle client sees EOF before either silent downstream peer is released. One exchange replies during grace; the other sees `Cancelled` at cutoff and closes both sockets, without application data from its downstream peer. The handler timestamps the cancelled read so delayed EOF observation cannot mask an early cutoff.
- One additional small keep-alive exchange per remote worker, with the connections held open until each mux has a parked socket. The only listener is armed on the root mux; each actual exchange reports its scheduler TID. Each accepted socket closes exactly once. The driver opens 6/7/9 connections total, at most 3/3/4 concurrently.
- Each connection uses one guarded stack, all unmapped before drain. No exchange creates another fiber or native thread. Procfs verifies the remote TIDs and private fds are gone after join; the one lazy watcher thread and its now empty, close-on-exec epoll persist alongside the baseline fds and threads. LeakSanitizer checks task records and heap cleanup on exit; TSan runs with fd I/O synchronization disabled.

This probe checks scheduling semantics, not throughput or capacity.

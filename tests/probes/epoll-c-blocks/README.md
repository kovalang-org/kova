# Whole-body C dispatch gate

Run `python3 tests/probes/run.py "$PWD/kova-out/compiler/bin/kova" --filter=epoll-c-blocks` on x86-64 Linux with Clang, its sanitizers and `/proc` access to the test child.

- In the real-I/O executable, a group owner reaches `#c(blocks)` through an ordinary Kova call. It must hop to a helper under epoll and stay inline in the threaded control. `EXPECT_EPOLL` controls the C assertions only; Kova selects the scheduler. The CPU task in the same executable and the separate simulated test both require inline calls.
- `gated<Token>` runs directly and as a function value. It keeps a mutable borrow across a blocked read, enters an `export fn` through its C ABI and invokes a Kova callback through a function parameter. The nested `#c(blocks)` call and cleanup stay on the same pthread with the invocation's TLS and `errno`. Success and error return owned strings; each token drops once.
- The fixture interposes the C symbol called by `std::crypto::sha256`. The driver sees all twelve C invocations blocked in `read(0, …)` for 400 ms, then completes a stock HTTP exchange on the only I/O worker. The handler calls a marked export through C and through a typed `export fn` pointer; both stay on the invoking fiber and touch a 256 KiB C frame. After SIGTERM and the early-exit join, the driver releases C. All jobs finish, worker fds drain, and stderr must be empty.
- On epoll, interposed `pthread_create` stalls the handler's first CPU worker launch for 300 ms. The CPU task checks that the stall ran. The watchdog must not emit `note[io-thread-held]`: the launch runs after the fiber yields, even if the native dispatcher takes time to start the thread.
- The gate covers release, threaded release, development, ASan/LSan/UBSan and TSan.

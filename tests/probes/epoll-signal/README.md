# A signal that comes while tasks switch

Run `python3 tests/probes/run.py "$PWD/kova-out/compiler/bin/kova" --filter=epoll-signal` from the repository root on x86-64 or arm64 Linux with Clang and its ThreadSanitizer.

The program holds SIGTERM with `std::Stop.on` and starts and ends a task over and over on the epoll workers until the stop happens, 200 times in a row. A C thread that takes no signal sends each SIGTERM a moment after the program asks, so many arrive while a worker is switching between task stacks or retiring one. Every one must request its stop: the program panics if a stop is still not requested 10 s after its signal went out.

ThreadSanitizer queues a signal that interrupts code outside a blocking call on the task stack running, and runs the handler only when that stack next returns from an intercepted call. A stack that parks or is retired first keeps it for ever, so the runtime blocks every signal across each switch and each retirement. The release row checks the program itself.

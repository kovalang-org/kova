# Live TCP accept

`run.py KOVA --filter=epoll-live` runs the loopback driver with a one-worker affinity. It checks threaded I/O, the ordinary epoll path, an error stop and the dev program panic trace.

# Idle socket wake

`run.py KOVA --filter=epoll-idle` runs the stock HTTP benchmark server on loopback with 10,000 idle connections. The driver checks batched priming, parked sockets, exact replies, one-at-a-time wakeups of the parked server and clean shutdown, all within one deadline that ends before the runner's watchdog; no single reply has a timeout of its own, since a loaded host can delay one by seconds. The reported CPU, pressure and memory numbers are observations, not pass thresholds.

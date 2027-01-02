"""Linux loopback latency, eight clients, one outstanding stream each.

Give the clients and server separate cores, then repeat with overlapping masks:
  taskset -c 3-5,9-11 python3 bench/llm_server/latency.py 0-2,6-8 ./old ./new
  taskset -c 0-11 python3 bench/llm_server/latency.py 0-11 ./old ./new
Use lscpu -e=cpu,core to keep both threads of a core on the same side.
Client wait is time runnable but not running, from Linux schedstat. It can
include time the server was working too: don't subtract it from latency.
"""

import argparse
import multiprocessing
import os
import random
import signal
import subprocess
import time
from http.client import HTTPConnection


CLIENTS = 8
BODY = b'{"model":"fake","stream":true,"messages":[{"role":"user","content":"hi"}]}'


def client(port):
    connection = HTTPConnection('127.0.0.1', port, timeout=30)
    samples = []
    with open('/proc/thread-self/schedstat', 'rb', buffering=0) as stats:
        def wait_ns():
            return int(os.pread(stats.fileno(), 128, 0).split()[1])

        cpu = time.process_time_ns()
        for _ in range(500):
            wait = wait_ns()
            start = time.monotonic_ns()
            connection.request('POST', '/v1/chat/completions', BODY, {'Content-Type': 'application/json'})
            response = connection.getresponse()
            if response.status != 200 or b'[DONE]' not in response.read():
                raise ValueError('incomplete stream')
            samples.append((time.monotonic_ns() - start, wait_ns() - wait))
        connection.close()
        return samples, time.process_time_ns() - cpu


def measure(pool, cpus, exe):
    cmd = ['taskset', '-c', cpus, exe, '--listen', '127.0.0.1:0']
    with subprocess.Popen(cmd, stdout=subprocess.PIPE) as server:
        try:
            line = server.stdout.readline().split()
            if line[:1] != [b'listening']:
                raise ValueError(f'{exe} did not start: {line}')
            results = pool.map(client, [int(line[1])] * CLIENTS)
        finally:
            server.terminate()
    if server.returncode not in (0, -signal.SIGTERM):
        raise RuntimeError(f'{exe} exited with {server.returncode}')
    times, waits = zip(*(pair for samples, _ in results for pair in samples))
    times = sorted(times)
    n = len(times)
    print(exe, *(round(times[n * p // 1000] / 1000) for p in (500, 900, 990, 999)),
          round(sorted(waits)[n * 99 // 100] / 1000), round(sum(cpu for _, cpu in results) / n / 1000, 1), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('server_cpus')
    parser.add_argument('servers', nargs='+')
    parser.add_argument('--rounds', type=int, default=1)
    args = parser.parse_args()
    clients = os.sched_getaffinity(0)
    print('client CPUs:', sorted(clients), 'server CPUs:', args.server_cpus)
    print('server p50_us p90_us p99_us p99.9_us client_wait_p99_us client_cpu_us_per_request')
    # Inherit this mask directly. A fork server can still have an earlier one.
    with multiprocessing.get_context('fork').Pool(CLIENTS) as pool:
        order = random.Random(1)
        for _ in range(args.rounds):
            order.shuffle(args.servers)
            for exe in args.servers:
                measure(pool, args.server_cpus, exe)


if __name__ == '__main__':
    main()

"""Exercise the actual TCP pool, including resets and a low per-process descriptor limit."""
import asyncio
from collections import Counter
import random
import resource
import socket
import struct
import sys


def limit_files():
    resource.setrlimit(resource.RLIMIT_NOFILE, (40, 40))


async def run(pressure):
    hits = Counter()
    rng = random.Random(37)
    choices = ['drop', 'reset', 'close', 'stall', 'extra', 'fin'] + ['ok'] * 6
    faults = [rng.choice(choices) for _ in range(80 * 16)]
    failures = []

    async def peer(reader, writer):
        port = writer.get_extra_info('sockname')[1]
        try:
            while True:
                head = await reader.readuntil(b'\r\n\r\n')
                method, path, _ = head.split(b' ', 2)
                number = int(path[1:])
                key = port, number
                hits[key] += 1
                assert hits[key] <= (1 if method == b'POST' else 2), key
                fault = 'ok' if pressure else faults[number]
                if fault == 'drop':
                    return
                if fault == 'reset':
                    writer.get_extra_info('socket').setsockopt(
                        socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                    return
                body = f'{port}/{number}'.encode()
                close = b'Connection: close\r\n' if fault == 'close' else b''
                reply = b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n%s\r\n' % (len(body), close) + body
                if fault == 'stall':
                    writer.write(reply[:-1])
                    # The client must time out and close rather than return this socket.
                    assert not await reader.read(1), key
                    return
                if fault == 'extra':
                    reply += b'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nwrong'
                writer.write(reply)
                await writer.drain()
                if fault in ('close', 'extra'):
                    assert not await reader.read(1), key
                    return
                if fault == 'fin':
                    return
        except (asyncio.IncompleteReadError, ConnectionError):
            pass
        except Exception as error:
            failures.append(error)
        finally:
            writer.close()

    servers = [await asyncio.start_server(peer, '127.0.0.1', 0) for _ in range(48 if pressure else 2)]
    ports = [str(s.sockets[0].getsockname()[1]) for s in servers]
    child = await asyncio.create_subprocess_exec(sys.argv[1], *ports, preexec_fn=limit_files if pressure else None)
    status = await child.wait()
    assert status == 0, status
    for server in servers:
        server.close()
        await server.wait_closed()
    assert not failures, failures
    assert len(hits) >= (48 if pressure else 1000), len(hits)


asyncio.run(run(True))
asyncio.run(run(False))

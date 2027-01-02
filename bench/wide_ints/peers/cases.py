"""Shared binary fixtures and an exact, arbitrary-precision oracle."""
import random

OPS = 'add sub mul shift less div64 div128 div256 muldiv mulmod checked_add checked_sub checked_mul'.split()
# Push a, b, d; binary ops pop the right operand first. MULMOD pops d last in source order.
CODE = bytes([0, 3, 1, 4, 2, 6, 0, 1, 7, 1, 8, 0, 3, 2, 5, 10, 9, 2, 3, 0, 4])


def rows():
    for bits in (128, 256):
        for op in OPS:
            if op == 'div256' and bits == 128:
                continue
            count = 1024 if op.startswith(('muldiv', 'mulmod')) else 4096 if op.startswith('div') else 32768
            for chains in (1, 4):
                yield op, bits, chains, count
        for op in ('decimal', 'hex'):
            yield op, bits, 1, 512
    yield 'ledger', 128, 1, 32768
    yield 'swap', 256, 1, 2048
    yield 'evm', 256, 1, 1024


def signed_rows():
    for bits in (128, 256):
        for op in ('sadd', 'ssub', 'smul', 'sshift', 'sless', 'sdiv', 'smuldiv'):
            count = {'sdiv': 4096, 'smuldiv': 1024}.get(op, 32768)
            yield op, bits, 1, count
    yield 'ledger', 128, 1, 32768


def signed(x, bits):
    return x - (1 << bits) if x >> (bits - 1) else x


def trunc_div(x, y):
    return abs(x) // abs(y) * (-1 if (x < 0) != (y < 0) else 1)


def records(op, bits):
    rng = random.Random(88172645463325252)
    for _ in range(256):
        a, b, d = (rng.getrandbits(bits) for _ in range(3))
        if op.startswith('div'):
            b %= 1 << int(op[3:])
        if op == 'muldiv':
            b, d = sorted((b, d))  # quotient fits
        if op == 'smuldiv' and abs(signed(b, bits)) > abs(signed(d, bits)):
            b, d = d, b  # Keep both signs and bound the quotient by |x|.
        if op.startswith('checked'):
            b >>= bits // 2 if op == 'checked_mul' else 1
        if op == 'ledger':
            a %= 1 << 64
            b %= 10**9
        if op == 'swap':
            a %= 10**21
        assert b and d
        yield a, b, d


def fixture(op, bits):
    return b''.join(x.to_bytes(bits // 8, 'little') for r in records(op, bits) for x in r) + CODE


def oracle(op, bits, chains, count):
    bank = list(records(op, bits))
    mask = (1 << bits) - 1
    state = [0] * chains
    traces = [0] * chains
    word = 2**64 - 1
    left, right = 10**27, 2 * 10**27
    for _ in range(count):
        total = units = 0
        for i, (a, b, d) in enumerate(bank):
            j = i % chains
            x = state[j] ^ a
            match op:
                case 'add' | 'sadd': y = x + b
                case 'sub' | 'ssub': y = x - b
                case 'mul' | 'smul': y = x * b
                case 'sshift': y = signed(x, bits) >> (b % bits)
                case 'sless': y = -(signed(x, bits) < signed(b, bits))
                case 'sdiv': y = trunc_div(signed(x, bits), signed(b, bits))
                case 'smuldiv': y = trunc_div(signed(x, bits) * signed(b, bits), signed(d, bits))
                case 'shift': y = x << (b % bits)
                case 'less': y = -(x < b)
                case 'div64' | 'div128' | 'div256': y = x // b
                case 'muldiv': y = x * b // d
                case 'mulmod': y = x * b % d
                case 'checked_add': y = (x >> 1) + b
                case 'checked_sub': y = (x | (1 << (bits - 1))) - b
                case 'checked_mul': y = (x >> (bits // 2)) * b
                case 'decimal' | 'hex':
                    text = str(x) if op == 'decimal' else format(x, 'x')
                    y = int(text, 10 if op == 'decimal' else 16) + len(text)
                case 'ledger':
                    price = (a if a < 2**63 else a - 2**64) * 10**6 + state[0] % 65536
                    total += price * b
                    units += b
                    continue
                case 'swap':
                    paid = a * 997
                    out = paid * right // (1000 * left + paid)
                    left, right = right - out, left + a
                    y = left ^ right
                case 'evm':
                    y = (((state[0] + a) * b & mask) % d) * a % b
                    y = (((y << (b % bits)) + a) & mask) // d
                    y = (int(y < 1) + d) * a
                case _: raise ValueError(op)
            y &= mask
            state[j] = y
            h = traces[j] * 33 + (y & word) + ((y >> 64) & word)
            if bits == 256:
                h += ((y >> 128) & word) + (y >> 192)
            traces[j] = h & word
        if op == 'ledger':
            avg = abs(total) // units * (-1 if total < 0 else 1)
            state[0] = (total ^ avg) & mask
            traces[0] = (traces[0] * 33 + (state[0] & word) + (state[0] >> 64)) & word
    return checksum([x ^ h for x, h in zip(state, traces)], bits)


def checksum(state, bits):
    h = 14695981039346656037
    for x in state:
        for shift in range(0, bits, 64):
            h = ((h ^ ((x >> shift) % 2**64)) * 1099511628211) % 2**64
    return str(h)

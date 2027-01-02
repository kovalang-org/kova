"""Recompute the scoreboard answers with minimum edit costs and stored moves."""


def pairs(count, length):
    state = 7
    for _ in range(count):
        a, b = bytearray(), bytearray()
        for _ in range(length):
            state = (1664525 * state + 1013904223) % 2**32
            original = b'ACGT'[state >> 30]
            extra = b'ACGT'[(state >> 28) % 4]
            edit = (state >> 24) % 16
            a.append(original)
            if edit == 1:
                b.append(extra)
            if edit != 0:
                b.append(extra if edit in (2, 3) else original)
        yield a, b


def reference(count, length, trace):
    checksum = cells = 0
    for a, b in pairs(count, length):
        cells += len(a) * len(b)
        # Cost = total letters consumed minus alignment score. A gap costs 4,
        # a substitution costs 3. Save the first optimal move in tie order.
        moves = [bytearray([3]) * (len(b) + 1)]
        row = list(range(0, 4 * (len(b) + 1), 4))
        for x in a:
            diagonal = row[0]
            row[0] += 4
            path = bytearray([2])
            for j, y in enumerate(b, 1):
                replace = diagonal + (0 if x == y else 3)
                delete = row[j] + 4
                insert = row[j - 1] + 4
                diagonal, row[j] = row[j], min(replace, delete, insert)
                if trace:
                    path.append(1 if row[j] == replace else 2 if row[j] == delete else 3)
            if trace:
                moves.append(path)
        i, j = len(a), len(b)
        checksum = (31 * checksum + i + j - row[-1]) % 2**64
        while trace and (i or j):
            move = moves[i][j]
            checksum = (31 * checksum + move) % 2**64
            i -= move != 3
            j -= move != 2
    return checksum, cells


if __name__ == '__main__':
    print('trace', *reference(10, 4000, True), flush=True)
    print('score', *reference(1, 17000, False))

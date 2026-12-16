"""The deferred-body control: one body whose spine has one wrapping operator per source line, shared by the
`small`, `accept` and `reject` fixtures."""

HEAD = """import std
import std::stdout

const STEP: u64 = 7

struct Guard implements std::Cleanup {}

fn (_: mut Guard)->cleanup() {}

fn walk(a: u64, b: u64, c: u64, choose: bool) u64 {
    if choose {
        hold (Guard{}) {
            return (
                a
"""
TAIL = """            )
        }
    }
    return a
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${walk(37, 11, 7, true)}\\n", io)
}
"""
OPS = ('+% b', '-% b', '+% c', '-% c')


def source(depth, bad):
    rows = [OPS[(i ^ (i >> 3) ^ (i >> 7)) & 3] for i in range(depth)]
    # Keep the accepted body and rejected sibling at the same logical span.
    # The last operand is visited after checking the hold and all inner turns.
    rows.append('+% step' if bad else '+% STEP')
    return HEAD + ''.join(f'                {op}\n' for op in rows) + TAIL

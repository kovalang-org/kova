#!/usr/bin/env python3
"""Materialize the task semantics matrix, with a verdict next to each row."""

import argparse
from dataclasses import asdict, dataclass, replace
import json
from pathlib import Path
from textwrap import indent


@dataclass(frozen=True)
class Row:
    name: str
    scheduler: str = "io"
    depth: int = 1
    limit: str = "none"
    form: str = "push"
    outcome: str = "ok"
    args: str = "borrow"
    count: int = 1


# Curated interactions, not a Cartesian product. In particular a limit counts active
# tasks, not records/results, and the native-thread/sim schedulers need bounded live tasks.
SCENARIOS = (
    Row("statement", form="statement", args="own"),
    Row("assign", form="assign", depth=3, limit="larger", count=1000),
    Row("sum", form="sum", depth=2, limit="none", count=1000),
    Row("push", limit="n", count=1000, args="own"),
    Row("order", limit="n", outcome="order", count=2),
    Row("records", form="statement", limit="n", count=100000, args="own"),
    Row("writes", limit="1", count=100000),
    Row("try", form="try", limit="1", depth=3, count=1000, args="own"),
    Row("error", form="try", limit="1", depth=2, count=1000, outcome="error", args="own"),
    Row("error-unlimited", form="try", count=32, outcome="error", args="own"),
    Row("error-value", form="union", depth=3, limit="n", count=1000, outcome="error", args="own"),
    Row("early-leave", depth=3, limit="1", count=1000, outcome="leave", args="own"),
    Row("panic", depth=2, limit="larger", count=2, outcome="panic"),
    Row("deadline", form="try", depth=2, outcome="deadline"),
    Row("stop", form="try", depth=3, outcome="stop"),
    Row("bounded", form="channel", depth=3, limit="n", count=1000, args="own"),
    Row("close", form="channel", depth=2, limit="1", outcome="closed-early", count=1000, args="own"),
    Row("gone", form="channel", depth=2, outcome="receiver-gone", args="own"),
)


def matrix():
    for scheduler in ("io", "cpu", "sim"):
        for row in SCENARIOS:
            yield replace(row, scheduler=scheduler)
    yield Row("seeded-trace", "sim", 2, "n", "channel", "trace", "own", 8)
    yield Row("mixed-nesting", "mixed", 3, "1", "assign")
    yield Row("simulated-cpu", "sim", 2, "1", "assign", count=1000)
    yield Row("reading-destination", outcome="reject", form="assign")
    yield Row("changing-borrow", outcome="reject", form="statement")


def header(r, limit=None):
    cap = "cpu" if r.scheduler == "cpu" else "io"
    limit = limit or r.limit
    value = {"1": "1", "n": "4", "larger": str(r.count + 1)}.get(limit)
    return f"taskgroup ({cap}" + (f", limit: {value}" if value else "") + ")"


def nested(r):
    """Each child opens its own group, so a join can use an already occupied scheduler."""
    pure_cpu = r.scheduler == "cpu" and r.outcome not in ("deadline", "stop")
    cap = "cpu" if pure_cpu else "io"
    setup = "    let cpu = io.cpu()\n" if r.scheduler == "cpu" and not pure_cpu else ""
    call = f"exercise({cap})"
    params = "cpu: std::Cpu" if pure_cpu else "io: std::Io"
    out = ""
    for level in range(1, r.depth):
        out += f"""
fn nest_{level}({params}) !std::IoError {{
{setup}    {header(r, '1')} {{
        try spawn {call}
    }}
}}
"""
        call = f"nest_{level}({cap})"
    return out, call, params


def writes(r, params):
    # Owned payloads are allocated on the spawn line. A successful owning result moves
    # them again; an unstarted job must drop them; a discarded result is also an owner.
    arg = '"payload ${i}"' if r.args == "own" else "label"
    arg_type = "own String" if r.args == "own" and r.form != "statement" else "String"
    stmt, ty, out, verify = {
        "statement": ("spawn leaf(i, ARG, seen)", "void", "let seen = std::Mutex<usize>.new(0)",
                      f"lock seen {{\n    testing::expect_equal(seen, {r.count})\n}}"),
        "assign": ("results[i] = spawn leaf(i, ARG)", "usize",
                   f"var results = [{r.count}]usize.filled(0)",
                   "for i, value in results {\n    testing::expect_equal(value, i + 1)\n}"),
        "sum": ("total += spawn leaf(i, ARG)", "usize", "var total: usize = 0",
                f"testing::expect_equal(total, {r.count * (r.count + 1) // 2})"),
        "push": ("results->push(spawn leaf(i, ARG))", "String", "var results = List<String>.new()", ""),
        "try": ("results->push(try spawn leaf(i, ARG))", "String!std::IoError",
                "var results = List<String>.new()", ""),
        "union": ("results->push(spawn sibling(i))", "String!std::IoError",
                  "var results = List<String>.new()\nlet failed: String!std::IoError", ""),
    }[r.form]
    k = r.count // 2
    returns = {
        "void": "lock mut seen {\n    seen.* += 1\n}",
        "usize": "return i + 1",
        "String": 'return payload' if r.args == "own" else 'return "result ${i}: ${payload}"',
    }[ty.split("!")[0]]
    trigger = ""
    if r.outcome == "error":
        trigger = f"if i == {k} {{\n    return std::IoError.Other\n}}\n"
    if r.outcome == "panic":
        trigger = f'if i == {k} {{\n    panic("matrix task panic")\n}}\n'
    if r.form in ("push", "try", "union"):
        expected = '"payload ${i}"' if r.args == "own" else '"result ${i}: borrowed"'
        if r.form == "union":
            verify = "testing::expect_err(failed, std::IoError.Other)\n"
        verify += (f"testing::expect_equal(results.len(), {r.count})\nfor i, value in results {{\n"
                   f"    testing::expect_equal(value, {expected})\n}}")
    spawn = stmt.replace("ARG", arg)
    setup = ""
    if r.form == "statement" and r.args == "own":
        setup = f"let token = {arg}\n"
        spawn = spawn.replace(arg, "own token")
    leave = r.outcome == "leave"
    cancelled = r.outcome == "error" and r.form == "try"
    external = leave or cancelled
    call_args = "mut results, " + ("cpu" if r.scheduler == "cpu" else "io")
    cap_params = "cpu: std::Cpu" if r.scheduler == "cpu" else "io: std::Io"
    label = 'let label = "borrowed".clone()\n' if r.args == "borrow" else ""
    assertion = f'testing::expect_equal(payload, "payload ${{i}}")' if r.args == "own" else 'testing::expect_equal(payload, "borrowed")'
    args_tail = ", seen: std::Mutex<usize>" if r.form == "statement" else ""
    ret = f" {ty}" if ty != "void" else ""
    leaf = f"""
fn leaf(i: usize, payload: {arg_type}{args_tail}){ret} {{
    {assertion}
{indent(trigger + returns, '    ')}
}}
"""
    lines = f"for i in 0..<{r.count} {{\n" + indent(setup + spawn, "    ") + "\n}"
    if r.form == "union":
        lines = f'failed = spawn leaf({k}, "payload {k}".clone())\n' + lines
        leaf += '\nfn sibling(i: usize) String {\n    return "payload ${i}"\n}\n'
    if leave:
        lines += "\nreturn"
    group = header(r) + " {\n" + indent(lines, "    ") + "\n}"
    if external:
        check = (f"testing::expect_err(collect({call_args}), std::IoError.Other)" if cancelled
                 else f"collect({call_args})")
        out = (f'{out}\nresults->push("prior value")\n{check}\n'
               'testing::expect(results == ["prior value"])')
        leaf += (f"\nfn collect(results: mut List<String>, {cap_params}) "
                 + ("!std::IoError " if cancelled else "")
                 + "{\n" + indent(label + group, "    ") + "\n}\n")
        group, verify, label = "", "", ""
    body = "\n".join(x for x in (label.rstrip(), out, group, verify) if x)
    return f"fn exercise({params}) !std::IoError {{\n{indent(body, '    ')}\n}}\n" + leaf


def waits(r, params):
    stop = r.outcome == "stop"
    setup = ("let stop = std::Stop.new()\nlet io_wait = io.until(stop)" if stop
             else "let io_wait = io.within(1ms)")
    reason = "Cancelled" if stop else "TimedOut"
    spawn = "try spawn wait(io_wait)" + ("\nstop.request()" if stop else "")
    if r.scheduler == "cpu":
        setup += "\nlet cpu = io.cpu()"
    return f"""
fn exercise({params}) !std::IoError {{
    testing::expect_err(run_wait(io), std::IoError.{reason})
    try time::sleep(0ms, io)
}}

fn run_wait(io: std::Io) !std::IoError {{
{indent(setup, '    ')}
    {header(r)} {{
{indent(spawn, '        ')}
    }}
}}

fn wait(io: std::Io) !std::IoError {{
    let first = time::sleep(30s, io)
    testing::expect_err(first, std::IoError.{reason})
    try time::sleep(30s, io)
}}
"""


def ordered(r, params):
    cpu = "    let cpu = io.cpu()\n" if r.scheduler != "cpu" else ""
    return f"""
fn exercise({params}) !std::IoError {{
{cpu}    let gate = std::Channel<u8>.new(0)
    var results = List<String>.new()
    {header(r)} {{
        results->push(spawn first(gate.receiver, cpu))
        results->push(spawn second(own gate.sender))
    }}
    testing::expect(results == ["first", "second"])
}}

fn first(gate: std::Receiver<u8>, cpu: std::Cpu) String {{
    testing::expect(gate.receive(cpu) == null)
    return "first"
}}

fn second(gate: own std::Sender<u8>) String {{
    (own gate).close()
    return "second"
}}
"""


def channels(r, params):
    # Main pumps the channel while the spawned endpoint opens another group. Putting both
    # blocking endpoints on the CPU pool could exhaust it; that isn't a valid progress oracle.
    gone = r.outcome == "receiver-gone"
    trace = r.outcome == "trace"
    n = r.count if r.outcome != "closed-early" else r.count // 2
    cap = "cpu" if r.scheduler == "cpu" else "io"
    cap_type = "std::Cpu" if r.scheduler == "cpu" else "std::Io"
    worker_cap = "io" if trace else "cpu"
    worker_cap_type = "std::Io" if trace else "std::Cpu"
    cpu = "let cpu = io.cpu()\n" if r.scheduler != "cpu" and not trace else ""
    worker_setup = indent(cpu, "    ")
    report = f'\n        try stdout::print("sent ${{i}}\\n", {cap})' if trace else ""
    got = '\n            try stdout::print("received ${i}\\n", io)' if trace else ""
    if gone:
        body = """let starting = std::Channel<u8>.new(1)
let sent: !std::ChannelError
// Fill the channel so the second send can't complete before the receiver goes.
testing::expect(ch.sender.send("buffered", CAP).error == null)
GROUP {
    sent = spawn send_one(own ch.sender, own starting.sender, WORKER)
    testing::expect_equal(starting.receiver.receive(CAP), 1)
    (own ch.receiver).close()
}
testing::expect_err(sent, std::ChannelError.Closed)"""
    else:
        body = f"""GROUP {{
    try spawn produce(own ch.sender, CAP)
    for i in 0..<{n} {{
        testing::expect_equal(ch.receiver.receive(CAP), "item ${{i}}")
    }}
    testing::expect(ch.receiver.receive(CAP) == null)
}}"""
        if trace:
            body = body.replace('"item ${i}")', '"item ${i}")' + got)
    worker = f"""
fn send_one(
    out: own std::Sender<String>,
    starting: own std::Sender<u8>,
    {worker_cap}: {worker_cap_type},
) !std::ChannelError {{
    try starting.send(1, {worker_cap})
    (own starting).close()
    try out.send("unsent ${{u8(1)}}", {worker_cap})
    (own out).close()
}}
""" if gone else f"""
fn produce(out: own std::Sender<String>, {cap}: {cap_type}) !std::IoError {{
{worker_setup}    taskgroup ({cap}, limit: 1) {{
        try spawn send_all(own out, {worker_cap})
    }}
}}

fn send_all(out: own std::Sender<String>, {worker_cap}: {worker_cap_type}) !std::IoError {{
    for i in 0..<{n} {{
        testing::expect(out.send("item ${{i}}", {worker_cap}).error == null){report}
    }}
    (own out).close()
}}
"""
    code = (cpu if gone else "") + f"let ch = std::Channel<String>.new({1 if gone else 4})\n" + body
    return (f"fn exercise({params}) !std::IoError {{\n"
            + indent(code.replace("GROUP", header(r)).replace("CAP", cap).replace("WORKER", worker_cap), "    ")
            + "\n}\n" + worker)


def mixed_source(sim):
    # An I/O task opens a CPU group, whose task opens an I/O group below it.
    # The same CPU call receives a simulated scheduler in the other variant.
    main_body = """let result: usize
    taskgroup (io, limit: 1) {
        result = spawn to_cpu(io)
    }
    testing::expect_equal(result, 1)
    try stdout::print("matrix ok\\n", io)"""
    params = "io: std::Io"
    inner = """
fn to_cpu(io: std::Io) usize {
    let cpu = io.cpu()
    let got: usize
    taskgroup (cpu, limit: 1) {
        got = spawn to_io(io)
    }
    return got
}

fn to_io(io: std::Io) usize {
    let got: usize
    taskgroup (io, limit: 1) {
        got = spawn value()
    }
    return got
}

fn value() usize {
    return 1
}
"""
    if sim:
        params = "io: std::Io"
        main_body = """let sim = testing::World.new(7)
    let io_sim: std::Io = sim.io()
    let cpu = io_sim.cpu()
    testing::expect_equal(simulate(cpu), 1000)
    try stdout::print("matrix ok\\n", io)"""
        inner = """
fn simulate(cpu: std::Cpu) usize {
    let total: usize
    taskgroup (cpu, limit: 1) {
        total = spawn count(cpu)
    }
    return total
}

fn count(cpu: std::Cpu) usize {
    var result = [1000]usize.filled(0)
    taskgroup (cpu, limit: 1) {
        for i in 0..<1000 {
            result[i] = spawn value()
        }
    }
    var sum: usize = 0
    for item in result {
        sum += item
    }
    return sum
}

fn value() usize {
    return 1
}
"""
    return f"\nfn main({params}) !std::IoError {{\n    {main_body}\n}}\n" + inner


REJECT = {
    "reading-destination": ("borrowed-by-task", """var out: usize = 0
    taskgroup (io) {
        out = spawn value()
        testing::expect_equal(out, 0)
    }
    testing::expect_equal(out, 1)""", "fn value() usize { return 1 }"),
    "changing-borrow": ("borrowed-by-task", """var s = "outer"
    taskgroup (io) {
        spawn read(s)
        s = "changed"
    }
    testing::expect_equal(s, "changed")""", 'fn read(s: String) { testing::expect_equal(s, "outer") }'),
}


def source(r):
    includes = "import std\nimport std::stdout\nimport std::testing\n"
    expected = "pass"
    if r.name in ("mixed-nesting", "simulated-cpu"):
        return includes + mixed_source(r.scheduler == "sim"), expected
    if r.outcome == "reject":
        code, body, helper = REJECT[r.name]
        return (includes.replace("import std::stdout\n", "")
                + f"\nfn main(io: std::Io) {{\n    {body}\n}}\n\n{helper}\n", f"reject:{code}")
    if r.outcome == "panic":
        expected = "panic:matrix task panic"
    wraps = r if r.form != "channel" or r.outcome == "receiver-gone" else replace(r, depth=r.depth - 1)
    layers, call, params = nested(wraps)
    args = "args: []String, " if r.outcome == "trace" else ""
    main_params = "io: std::Io"
    setup = "    let cpu = io.cpu()\n" if params == "cpu: std::Cpu" else ""
    if r.scheduler == "sim":
        seed = '7' if r.outcome != "trace" else 'u64(args[1][0])'
        setup = f"    let sim = testing::World.new({seed})\n    let io_sim: std::Io = sim.io()\n"
        call = call.replace("(io)", "(io_sim)")
    print_io = "io"
    trace = '\n    try stdout::print(sim.stdout(), io)' if r.outcome == "trace" else ""
    main = f'\nfn main({args}{main_params}) !std::IoError {{\n{setup}    try {call}{trace}\n    try stdout::print("matrix ok\\n", {print_io})\n}}\n'
    if r.outcome in ("deadline", "stop"):
        body = waits(r, params)
        includes += "import std::time\n"
    elif r.outcome == "order":
        body = ordered(r, params)
    elif r.form == "channel":
        body = channels(r, params)
    else:
        body = writes(r, params)
    return includes + main + layers + "\n" + body, expected


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("out", type=Path)
    selection = ap.add_mutually_exclusive_group()
    selection.add_argument("--only", default="", help="row ID substring")
    selection.add_argument("--row", help="exact row ID")
    a = ap.parse_args()
    rows = 0
    for row in matrix():
        name = f"{row.scheduler}-{row.name}"
        if (a.row is not None and name != a.row) or a.only not in name:
            continue
        d = a.out / name
        d.mkdir(parents=True, exist_ok=True)
        text, expect = source(row)
        (d / "main.kova").write_text(text)
        (d / "expect.json").write_text(json.dumps({**asdict(row), "expect": expect}, indent=2) + "\n")
        rows += 1
    if not rows:
        ap.error("no rows selected")
    print(f"{rows} task rows generated")


if __name__ == "__main__":
    main()

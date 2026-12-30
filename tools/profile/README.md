# Counts for the compiler's release build

Before tagging a release, from a clean checkout on x86-64 Linux:

```sh
python3 tools/profile/record.py
```

Commit [layout.profile](../bootstrap/layout.profile). Recording takes minutes, uses the normal bootstrap and C tools, LLD and `taskset`, not hardware sampling. It needs the same permission to disable ASLR as the benchmark tools. A second recording by the same user must wait: the work directory `kova-counts-UID` under the system temporary directory is exclusive to keep compiler inputs at fixed paths. After an interrupted run remove that directory only if it belongs to you and no recording is running.

The checkout's compiler builds two meters and an ordinary compiler. Only the meters link [counters.c](counters.c), which maps the counters and pins the runtime's hash seed using its test initializer. They run each command once, from empty caches and on one CPU, on `hello`, `lox`, `llm_server` and the compiler ([workloads.py](workloads.py)). A recording measures real executions, including host-dependent work such as waits. The same inputs and counts always produce the same file, but new measurements need not be bit-identical. **A release never trains.** It builds the last two generations from the same committed bytes, verifies equal products and reports the number of final graphs still matching. Publication rejects unreadable or duplicate rows and requires at least 90% of distinct final rows and 80% of planned callers to match, with at least one site spliced. The caller check is separate because losing the plan can leave most final rows intact. For the final rows: in a replay after about 145 commits, 96% matched and nearly nine tenths of the instruction savings remained. At 85% after about 300 commits the development build had lost half the savings. This is a release check, not a gate on day-to-day work.

1. The first meter counts blocks after ordinary optimisation. The ordinary build records remaining direct calls (including those exposed by earlier splices), eligible bodies, inline spend and emitted sizes. Choose the most executions per byte first, allowing 150,000 estimated extra bytes in all. Then give each caller its most frequent other call, if it ran at least a million times and the callee has at most 256 blocks, 80 of them warm: these callees are too large for the ordinary limits. Replay takes callees before their callers, so a copy holds its callee's own splices; a caller reaching an active ancestor copies its original body and keeps its own original for all its callers. Replay shares instruction and slot limits with the ordinary pass. Only block growth that survives cleanup counts against the block limit.
2. The second meter applies that plan, then counts the blocks that reach selection. The header is `kova count profile 2`; version 1 indexed a different graph and is ignored. A line names a symbol, its final control-flow hash and runs of nonzero counts, optionally followed by its pre-replay hash and `instruction:callee` pairs. Plan-only lines use `-` for the final hash and runs. Omit specialisations named by build-local ordinals. Order by first command to run the function, then decreasing block visits per byte, breaking ties by symbol. Plan-only lines follow in symbol order.
3. Each platform checks [the hashes](../../design/compiler/build.md#run-paths) before using the hints. A missing graph retains static costs and placement; an unmatched site stays a call. The build reports both matching caller graphs and actual splices out of requested sites. The planner estimates instruction spend, not every safety and growth check. Only the compiler's own release build supplies the file.

## Judge it

[judge.py](judge.py) builds the compiler in four layouts, each without the profile and with it. It runs the cells of `JUDGE` (`--all`: the recorded ones too) with all eight, and compares user cycles, front-end stalls and peak memory within each layout. All of them must write the same programs, or it stops.

- Moving code moves cycles by 1-2% whatever the reason, and by up to 5% on a busy machine, hence the layouts. The number after ± is the standard error over them.
- A row is `SLOWER` or `faster` if the change is over 0.5% and over twice its standard error.
- Only the compiler's own main thread counts, which does nearly all its work. The C compiler and linker of a program with C, and the tests that `kova test` runs, take up to four fifths of such a command, and no profile changes them.
- `hello` is in the tables for its peak memory: the order of functions was first made to keep that small ([function_order.py](../bootstrap/function_order.py)).
- Each call adds rounds to those in the directory, so it can be done in short pieces; `--rounds 0` only reports. On a shared host: `tools/heavy.sh measure -- python3 tools/profile/judge.py DIR`.

# The compiler's layout profile

The release build of `kova` puts the code that runs together and moves the rest away, by [layout.profile](../bootstrap/layout.profile): the functions that ran in recorded work, in order, and the blocks of each that ran. A profile only places code. A wrong or an old one costs speed, never correctness; and each release build reads the same file, so builds stay repeatable.

## Renew it

On x86-64 Linux with a processor that records branches (Intel, or AMD from Zen 4) and `perf`, from a clean checkout:

```sh
python3 tools/profile/record.py
python3 tools/profile/judge.py DIR --rounds 2
```

The first writes the file. The second must end without a `SLOWER` row (its exit status says so); then commit the file. One recording serves every target, since functions are known by a hash of their blocks taken before a target is chosen.

`record.py` needs `/proc/sys/kernel/perf_event_paranoid` at 2 or less, no root. It says so when the machine can't record: most virtual machines can't, hosted CI runners among them. There is no fallback on purpose. Plain samples (`perf record` without `-j`) say where the cycles went but not what ran in between, so blocks that run fast look cold, and nothing says who called whom. Record on another machine instead.

**When:** when a release build notes that fewer than nine tenths of the listed functions still have their blocks, or a kind of work that [workloads.py](workloads.py) doesn't have becomes common. Not at each release.

## What is recorded

[workloads.py](workloads.py) lists the programs and the commands. A *cell* is one command on one program in one state: `first` (nothing kept from before), `again` (nothing changed), `edit` (a line more in one body).

- Every block that three programs run (`EXACT` in [record.py](record.py)) is noted, by breakpoints. A block that runs once gets no sample, but in the cold part it would cost a small command the pages around it: from samples alone, small commands took 4 MiB more memory than without a profile, now they take 1-4 MiB less.
- Code that wasn't recorded counts as cold, so all kinds of work must be there: `check`, development build, test and release build; small, middle and large programs; with C, with much of `std`, with many errors.
- Each command weighs the same, in it each state, in that each program. By raw samples the release build of the compiler would drown everything else.
- Each cell is run until it has some 3,000 samples, or 40 times.
- The programs in `JUDGE` are never recorded: they show what programs gain that the recording doesn't know. Keep it so when you add one.

[samples.py](samples.py) reads the samples, [layout.py](layout.py) turns them into blocks by the map that the compiler writes of itself, and orders the functions. A function goes with the first command that runs it: those of the traced programs, the smallest first, then the sampled ones. Within that each is behind the one that calls it most, in clusters of up to 64 KiB, the clusters with the most weight per byte first.

## Judge it

[judge.py](judge.py) builds the compiler in four layouts, each without the profile and with it. It runs the cells of `JUDGE` (`--all`: the recorded ones too) with all eight, and compares user cycles, front-end stalls and peak memory within each layout. All of them must write the same programs, or it stops.

- Moving code moves cycles by 1-2% whatever the reason, and by up to 5% on a busy machine, hence the layouts. The number after ± is the standard error over them.
- A row is `SLOWER` or `faster` if the change is over 0.5% and over twice its standard error.
- Only the compiler's own main thread counts, which does nearly all its work. The C compiler and linker of a program with C, and the tests that `kova test` runs, take up to four fifths of such a command, and no profile changes them.
- `hello` is in the tables for its peak memory: the order of functions was first made to keep that small ([function_order.py](../bootstrap/function_order.py)).
- Each call adds rounds to those in the directory, so it can be done in short pieces; `--rounds 0` only reports. On a shared host: `tools/heavy.sh measure -- python3 tools/profile/judge.py DIR`.

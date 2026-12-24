# Reused builds against fresh ones

The development compiler reuses the executable of an unchanged program, which `full`'s `build-pairs` lane checks with [program_pairs.py](program_pairs.py). A store of single functions is being added to it; [reuse.py](reuse.py) checks that.

Any `KOVA_INTERNAL_*` variable turns the reuse of an unchanged build off, so no lane that sets one sees it beside kept code. What concerns it belongs in the probe [kept-programs](../../tests/probes/kept-programs/kept-programs.py), which runs the plain commands as users do.

## Functions reused from a store against clean commands

`python3 tools/incremental/reuse.py KOVA MODE...` fills a store with a program's first build, in one directory, then edits the program in another and runs each command there clean and reusing. Exit code, output, diagnostics, rewritten sources and test verdicts must be the same, products byte for byte, and a test's image function by function, which no load on the machine can disturb. The project's size doesn't matter: the threshold is zero. It also counts: a command that starts over fails, and so does one that recompiles too much, since a store that never helps would otherwise look right. Two runs that agree but show nothing fail too: a clean run that crashed, timed out, or reused something, and a mode that chose no edit or compared no product or image.

| Mode | Compares | Runs in |
|---|---|---|
| `written` | Written edits, most of them of one program that has every kind of generated code ([reuse_programs.py](reuse_programs.py), [kit](kit)): interface methods moved, dropped and reordered, imports of same-named modules swapped, values and layouts behind other declarations, lines moved, C headers, a serialized field's key, errors found only in an instance. Then the small programs of [index_programs.py](index_programs.py), each with an edit whose effect on another body is hard to see, and of [far_programs.py](far_programs.py), where the edit is two steps away from the declaration that must hear of it, and edits after edits in two worktrees, with the store replaced or damaged between them | `fast`, and the arm64 Linux and macOS lanes |
| `programs=N` | N generated programs, four random changes each | the same with 4 programs from seed 1; `build-pairs` with 150 |
| `random=N` | N random edits of the Kova programs under `bench/` | `build-pairs` |
| `planted=N` | N edits of them that mostly make an error or a warning ([planted.py](planted.py)) | `fast` with 18; `build-pairs` with 180 |
| `aimed=N` | N edits of them that each make an error in a file that wasn't edited, as a clean check of every try says. Most random edits change nothing for others, so only these ask whether the right bodies are checked again. It says how many have such an error in a body that names nothing edited | the same |
| `commits=N` | The last N commits that changed the compiler, checked, built and its test image compared, all from the store of the commit before them | `build-pairs` |
| `deep=N` | N generated programs of types that hold each other two to four levels deep, with parameters, locks, clocks, channel ends, pointers and cleanups ([deep_programs.py](deep_programs.py)), and a few declarations that name only the outermost; eight edits each, some of several changes at once | `build-pairs` with 150 |
| `orders=N` | The edits of `written`'s small programs and of N of `deep`'s, each also with the files and their declarations in another order: a check by the index must do the same bodies again (only by the index) | on demand |
| `varied=N` | N of the test cases, each as it is and with every declaration in a file of its own: twelve small edits one after the other ([case_edits.py](case_edits.py)), each to one property of a declaration, as a field's type, a `pub`, a constraint, an `own`, a constant's value or an import. The cases have every feature, where the other programs have the common ones | `fast` with 8, about 110 edits, up to 6 seconds on a busy machine; `build-pairs` with all, 26,700 edits, up to 22 minutes there with four jobs for `check` alone |
| `pairs=N` | N generated programs of a type of one kind, one way to come by a value of it, and up to 150 ways to use the value, each in a file of its own that doesn't name the type ([feature_pairs.py](feature_pairs.py)). Only the type is edited, in 27 to 139 ways, each alone and then twenty in turn. A use that a check speaks of before any edit is left out. There are 6,790 such programs | `build-pairs` with 150 |
| `named=N` | Some forty written programs of the same form, where the edit makes a name mean another thing or takes away what kept a warning from a body ([named_pairs.py](named_pairs.py)): modules with the same names, constants behind constants, interfaces that extend others, a C header, new declarations with the names of locals, uses in test files. Each edit alone, 1,200 in all, then N in turn | `build-pairs` with 30 |
| `built=N` | N times up to four edits of a program of `pairs`, each with the uses that still build after it and a `main` that leads to them. In `pairs` itself most edits give an error somewhere, and then nothing is linked | `build-pairs` with 30 |
| `code=N` | N generated programs that run and print what they work out ([code_programs.py](code_programs.py)). The edits are aimed at what only code sees: a type's size and fields where others hold it, what is compiled for a type unseen, what is inlined, tables of interfaces, constants behind lengths, lines above a panic, C callbacks and exports. Each use stands in a file that names neither the type nor the edit. Six edits alone, then fourteen in turn, with errors that are mended and edits taken back, and fourteen more across `check`, `build`, `run` and `test`, on one program of several or all | `build-pairs` with 15; name `--commands=check,build,run,test` to run the programs too |
| `shared=N` | N generated programs in which a fifth to two thirds of the text holds one type ([shared_types.py](shared_types.py)), under the limits that users have. The type is edited, at times with an error or with C marks that are wrong after it, and a small edit follows. A build then looks first without the bodies that are there for their code alone, and has them in a further look once one has passed; the lane counts the edits whose looks read over half of the text, which is allowed only then | `build-pairs` with 15 |
| `cases` | Every test case, filled and then reused unchanged | `build-pairs` |
| `questions` | Questions, facts and passes that a later change of the checker may add and that no rule of a later check knows, planted in a copy of the compiler ([planted_questions.py](planted_questions.py)): each must not compile, or stop the check of a small program that asks for the proof. It checks and builds the compiler once, 7 seconds | `fast`, and the arm64 Linux and macOS lanes |
| `itself` | The same proof on the compiler's own sources, which have bodies that no case has. It takes up to half an hour on one core | `build-pairs` |
| `alone` | Every body of the test cases, and of the edited small programs, checked in a slice of its own: a body with a message in a clean check must have one alone too, except those that only the whole program can give (`OF_ALL` in [reuse.py](reuse.py), with what a slice does instead) | by hand |

Everything follows from the seed it prints (by default the checked-out commit's), and a failure prints the command that repeats it alone. `-v` shows what each edit reused.

`--ways` names what a later check rests on: `record`, what each body read, or `index`, an index of the program and a check of the part that an edit can touch. Each edit is checked clean once and once in each way.

A check by the index leaves out a body on the ground that an edit can reach it only by a name in its text, by a function it uses, or by what is stored of a type that such a name leads to. The clean checks of these lanes set `KOVA_INTERNAL_RECORD_TYPES`, with which the compiler supposes an edit for every question that a silent body asked and stops at a body that the rule wouldn't check again ([silent_questions.kova](../../src/checker/silent_questions.kova)). So a new question of the checker that the rule doesn't know fails here before an edit is found that shows it.

[replay_commits.py](replay_commits.py) measures how often that is enough for real edits: it replays the last commits of a repository, one or more at a time or file by file, and says how many checks were of a part, what each cost against a clean one, and what sent the others to a check of everything.

`fast`'s part, about 700 edits and the planted questions, takes 27 seconds and 65 CPU-seconds for `check` on a Mac with 8 jobs.

`check`, `build` and `test` reuse a store, and `run` that of `build`. Those in `USED_BY` in [reuse.py](reuse.py) have their lanes on. `run` isn't there, as it makes the image that `build` makes and `test` starts one the same way: `--commands=run` runs it. The comparer has a test of its own ([test_reuse_lanes.py](../test_reuse_lanes.py)), which plants each kind of difference in a stand-in for the compiler. That part of the file is all they know of the compiler: the commands, the variables that name a store, lift the threshold and ask for a report, and the report's form. The store must stay in use under `KOVA_INTERNAL_RESULT_HASHES`, or the lanes fail for lack of reuse. An edit that finds a new kind of fault belongs in `written`.

## What recording costs a first check

A check notes what each unit read and writes it out for the next one. The first check of a program only pays for that, so `python3 tools/incremental/record_cost.py KOVA` measures it: the instructions of a check into an empty store less those of one that records nothing, for `bench/ape` and the generated 100,000 lines of `bench/build_scale`. The same for a check that makes an index of its program (`KOVA_INTERNAL_INDEX_DIR`) and records nothing, whose aim is 1%. `fast` runs it after a change to the compiler (step `record-cost`, 3 seconds) and fails when either costs more than its limit in the script. It says when a limit can be lowered; lower it in the change that makes recording cheaper. **The aim is 3% of the check by a released compiler**, where it is 8.2% and 6.2% now. The limits are for the compiler `fast` builds: its runtime is the seed's, which hashes without the processor's SHA-256 instructions, so it spends more than twice as much. A machine with no instruction counter, such as a hosted runner, measures nothing and says so.

## Passes that `kova test` keeps

A kept pass must never stand for a test that would fail now. `python3 tools/incremental/test_passes.py KOVA` runs a program ([roads](roads)) whose tests each rest on something else: a constant, a default, an operator, a generic body, an interface, a cleanup, a dependency, C, a macro of its header, a file, the environment. Each edit changes one of those and must fail the tests named beside it, with the passes kept from before the edit and with none; and the tests it doesn't reach must keep theirs. What is said of the tests must be the same too: their names, order and count, also where an edit renames, moves or removes one. All of it runs again with each run linking the code that the one before left, for that program and for it without its C. `fast` runs it as `test-passes` when the compiler changes. A new road to a test's outcome gets a test there and an edit.

## Units made in another order

A stored function is linked when everything its code was made from is the same, so each unit of code must note all it read, whatever was made before it. `python3 tools/incremental/orders.py KOVA MODE...` builds each program three times: as usual, with its functions planned last to first (`KOVA_INTERNAL_PLAN_BACKWARDS`), and with its units made last to first (`KOVA_INTERNAL_UNITS_BACKWARDS`). The two are apart because the plan numbers the units: both at once make many of them in the usual order again. Each build writes out every unit's reads and definitions (`KOVA_INTERNAL_UNIT_READS=FILE`) under names that hold in every order. Products, output and every unit must be the same, and a unit may make only definitions named for it. So the lane fails on a read that only the first to ask notes, and on one noted for the wrong unit. It also fails where it would prove nothing: a program that builds with no image compared, one name for two things, or a kind of code whose units came in one order every time in a whole mode.

It can't see:

- **A read that no unit notes in any order.** A planted one passes, and so does one that the first to ask loses if only one unit of the program asks. The types of `src/cells` are what makes reading note, and the reuse lanes above find what an unnoted read breaks, once a command reuses.
- **A read that one phase notes and a later one shares.** Start-up is made first in every order, then the operators that others inline, then all else, and cleanups last; only the order within a phase changes.

One more build checks the function bodies last to first (`KOVA_INTERNAL_CHECK_BACKWARDS`) and must end like the first, though it may print its lines in another order. Types and bodies are numbered in the order of checking, so units aren't compared there. The `check` pass over the cases compares the messages of both orders.

| Mode | What it compares | Run by |
|---|---|---|
| `written` | The program with every kind of generated code, and it with C | `fast` (step `orders`) |
| `programs=N` | N generated programs | the same with 4 programs from seed 1; `build-pairs` with 150 |
| `packages` | The Kova programs under `bench/` | `build-pairs` |
| `cases` | Every test case | `build-pairs` |

`fast`'s part takes 3 to 5 seconds and 11 CPU-seconds on an idle machine; every case, 10 CPU-minutes, or 2.5 minutes on 14 cores. [test_order_lane.py](../test_order_lane.py) plants each kind of difference in a stand-in for the compiler.

## Cached against uncached commands

`python3 tools/incremental/cached_builds.py --kova /path/to/kova` compares what a user sees: exit code, both streams, the sources left behind and the executable, with a warm cache and with `KOVA_CACHE=0` and an empty one. It reads no key and no internal report, so it holds for any cache. It runs every fixed pair there and back from either side, callers that reach a changed operator through another operator, a generic or `std`, and seeded edits of a package (`--pkg`, `--n`, `--seed`) that share one cache.

A comparison that never fails proves nothing. `--break receipt --src DIR` leaves the sources' text out of the [whole build's receipt](../../design/compiler/build.md#machine-caches) in a scratch copy of the repository; a compiler built from it must fail the comparison, which `--expect-stale` turns into a pass. A control whose source has moved is an error.

## Exact build differential

On x86-64 Linux with the system GCC driver and the source-backed development install, run `python3 tools/incremental/program_pairs.py /path/to/kova` with the install's ordinary runtime and std settings. Run without internal reports or verification: these request real compiler work and therefore bypass executable receipts. The test copies the compiler and installed inputs before changing them and compares status, both streams and product bytes against cache-disabled builds. It also checks that an unchanged build leaves the receipt and executable untouched, that a missing, altered or non-executable output forces a rebuild, and that an obstructed output prevents publication. It retargets a selected subtree and races publishers in one and two checkouts. With an external development snapshot instead (the launcher’s runtime and snapshot settings, no live source override), the same command checks that invalidating the optional std PIE index falls back to source without publishing a receipt, then restores it. Only a private copy of that index is changed.

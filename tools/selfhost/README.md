# Compiler checks against reviewed recordings

These checks compare the compiler with results that were recorded once and reviewed. No other compiler runs. To build and install the compiler, see [Development compiler](../gate/README.md#development-compiler).

| Check | Compares with | Run |
| --- | --- | --- |
| [formatter_smoke.py](formatter_smoke.py) | fixed formatting examples, in their original and untidy form, plus an idempotence pass | `python3 tools/test.py fast --only selfhost` |
| [cases_runner.py](cases_runner.py) | the [reviewed `check` baseline](check_baseline/README.md) | `python3 tools/test.py fast --only command-ratchet` |
| [c_table_parity.py](c_table_parity.py) | [recorded C declaration tables](c_table/README.md) and include receipts | `python3 tools/test.py fast --only c-table-parity` |

To check a formatter already built, run `python3 -B tools/selfhost/formatter_smoke.py --formatter PATH_TO_KOVA_FORMAT`.

## Command ratchet

On x86-64 Linux, `cases_runner.py KOVA` runs the compiler's `check` over disposable copies of the cases, without installed std sidecars. Every action in [cases-ratchet.tsv](cases-ratchet.tsv) must equal its reviewed observation: exit, both streams, files left behind and [checked-body rows](../checked_bodies.md). Actions keep their fixture order, so a check sees the edits of those before it. The default test's reviewed exit decides which actions a fixture runs. A separate inventory runs every check action of every case, including cases outside the ratchet, and fails on a crash or a malformed refusal. Diagnostics and named refusals pass the inventory, but not an equality row. Only target exclusions from `needs.txt` count as skips.

`--output FILE.md` writes a report and a TSV beside it with each action's verdict and first difference. `--scratch DIR` places the disposable copies, `--jobs` limits the workers. The runner queues itself on a shared host. `fast --only command-ratchet` and [`main`'s compiler-package lane](../gate/README.md#compiler-package-on-x86-64-linux) run it on the development compiler. The runner sets up the cases' environment with fixed times, locale and Git dates and the caller's `CC`, `PATH` and SDK; it passes no internal compiler switches through.

Keep the rows in fixture order. A row whose diagnostics change on purpose is retired, with the reason in the [baseline's README](check_baseline/README.md); no command records a new one.

One warm check has two reviewed receipts: `memory/dev_array_init_stack`, `check`, `format check`, occurrence **2**. The compiler that made the recording [replayed a summary](dev_array_init_stack.zig.tsv). Kova's [checks the body again](dev_array_init_stack.kova.tsv): the filled array creates a type in the body, and `unchanged_job()` deliberately excludes such bodies from summary reuse because replay would not restore the new type. The output must match the full recorded rows, including the lane, body and resolution events. A missing dump, a refusal or even Kova starting to replay the summary fails. The candidate needs its verified runtime identity (`KOVA_SELFHOST_RUNTIME_ID`) for ordinary cache probes.

## Inventory of refusals

`python3 -B tools/selfhost/check_inventory.py KOVA --output check-inventory.md` counts the distinct reasons for which `check` refuses each case. Set `KOVA_SELFHOST_STD_SOURCE` and `KOVA_SELFHOST_STD_PREFIX` as for a [direct compiler build](../gate/README.md#direct-compiler-build). On a shared host, prefix the command with `tools/heavy.sh cases --`. `--filter` narrows the cases by path. `--cases-dir DIR`, with a new or empty directory, writes one `<slug>.txt` per reason with the cases it stops.

The pass continues at declaration and body boundaries where possible, so it does not stop at the first refusal. Unreached records count discarded body tails and other work the partial check could not do. The sole-blocker column excludes cases with unreached work.

To inspect individual records, set `KOVA_SELFHOST_INVENTORY` to a file when running a single `check`. It appends tab-separated `kova-inventory` rows: `gap` and `unreached` give the location and reason. The final `bodies` and `end` rows have empty locations and give the number of bodies attempted and exit status, respectively. Both fields after the row kind are base64-encoded. Leave the variable unset for ordinary checks.

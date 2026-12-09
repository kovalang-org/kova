#!/usr/bin/env bash
# needs: python3
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# A run that a signal `kova` forwards ends still writes its route report: `kova` ends by the
# program's signal only after the report is written.
set -eu
kova=$1
mkdir -p waits/src
printf 'name = "waits"\nversion = "0.1.0"\n' > waits/kova.toml
cat > waits/src/main.kova <<'KOVA'
import std
import std::stdout
import std::time

fn main(io: std::Io) !std::IoError {
    try stdout::print("ready\n", io)
    try time::sleep(1h, io)
}
KOVA
mkdir report
coproc run { cd waits && KOVA_INTERNAL_BACKEND_REPORT="$OLDPWD/report" exec "$kova" run --internal-checked-heap .; }
pid=$run_PID
line=
read -r line <&"${run[0]}" || true
[[ $line == ready ]] || { echo "no ready line" >&2; exit 1; }
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
[[ $rc == 143 ]] || { echo "kova exit $rc" >&2; exit 1; }
python3 - report <<'PYTHON'
import json
from pathlib import Path
import sys

rows = [json.loads(line) for path in Path(sys.argv[1]).glob('*.jsonl') for line in path.read_text().splitlines()]
assert len(rows) == 1, rows
row, = rows
assert (row['action'], row['built'], row['exit_status']) == ('run', True, 143), row
PYTHON

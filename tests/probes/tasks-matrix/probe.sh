#!/usr/bin/env bash
# needs: clang nm
# opt-in: tasks
# variants: cpu-assign cpu-bounded cpu-close cpu-deadline cpu-early-leave
# variants: cpu-error cpu-error-unlimited cpu-error-value cpu-gone cpu-order
# variants: cpu-panic cpu-push cpu-records cpu-statement cpu-stop
# variants: cpu-sum cpu-try cpu-writes io-assign io-bounded
# variants: io-changing-borrow io-close io-deadline io-early-leave io-error
# variants: io-error-unlimited io-error-value io-gone io-order io-panic
# variants: io-push io-reading-destination io-records io-statement io-stop
# variants: io-sum io-try io-writes mixed-mixed-nesting sim-assign
# variants: sim-bounded sim-close sim-deadline sim-early-leave sim-error
# variants: sim-error-unlimited sim-error-value sim-gone sim-order sim-panic
# variants: sim-push sim-records sim-seeded-trace sim-simulated-cpu sim-statement
# variants: sim-stop sim-sum sim-try sim-writes
set -euo pipefail
here=$(dirname "$(realpath "$0")")
python3 -B "$here/gen.py" "$3/matrix" --row "$4"
exec python3 -B "$here/run.py" "$3/matrix" --kova "$1" -j 1
